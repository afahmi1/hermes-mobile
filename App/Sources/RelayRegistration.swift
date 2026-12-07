import CryptoKit
import Foundation

/// The shipped app pins its relay host. A paired gateway receives only its send credential.
@MainActor
final class RelayRegistration {
    static let shared = RelayRegistration(host: configuredHost)
    private enum RelayError: Error { case rejected }
    private let host: URL?
    private let session: URLSession
    private let read: (String) -> String?
    private let write: (String, String) -> Bool
    private let delete: (String) -> Bool
    private let loadKey: () throws -> Curve25519.KeyAgreement.PrivateKey
    private let registrationChanged: @MainActor () -> Void
    private var configuredAccount: String?
    private var supportedAccount: String?
    private var checkSupportAfter = Date.distantPast
    private var pending: (account: String, id: String, nonce: String, signer: P256.Signing.PrivateKey, expires: Date)?
    private var confirming: String?
    private var retryAfter = Date.distantPast
    private var revoking: Task<Void, Never>?
    private var unpersistedRevocations: [String: String] = [:]
    private static var configuredHost: URL? {
        guard let name = Bundle.main.object(forInfoDictionaryKey: "RelayHost") as? String,
              !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
        return URL(string: "https://" + name)
    }

    init(host: URL?, session: URLSession = .shared,
         read: @escaping (String) -> String? = Keychain.read,
         write: @escaping (String, String) -> Bool = Keychain.write,
         delete: @escaping (String) -> Bool = Keychain.delete,
         loadKey: @escaping () throws -> Curve25519.KeyAgreement.PrivateKey = { try RelayDeviceKey.load(create: true) },
         registrationChanged: @escaping @MainActor () -> Void = { PushRegistration.shared.sync(force: true) }) {
        self.host = host
        self.session = session
        self.read = read
        self.write = write
        self.delete = delete
        self.loadKey = loadKey
        self.registrationChanged = registrationChanged
    }

    private func post(_ path: String, body: [String: String], credential: String? = nil) async throws -> [String: String] {
        guard !DemoMode.isOn, let host else { throw URLError(.unsupportedURL) }
        var request = URLRequest(url: host.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let credential { request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request, delegate: RelayRedirectGuard())
        if (response as? HTTPURLResponse)?.statusCode == 403 { throw RelayError.rejected }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    func configure(_ account: String?, supported: Bool) {
        guard !DemoMode.isOn, account == API.shared.accountID else { return }
        setSupport(account, supported: supported)
        drainRevocations()
        registrationChanged()
    }

    private func setSupport(_ account: String?, supported: Bool) {
        let next = supported ? account : nil
        if supportedAccount != next { pending = nil; retryAfter = .distantPast }
        configuredAccount = account
        supportedAccount = next
    }

    /// A launch can happen while the Mac is offline. Retry capability discovery on the push heartbeat
    /// before sending a bare token that could clear an existing relay registration on the bridge.
    func checkSupport(for api: API, fetch: () async throws -> BridgeCapabilities) async -> Bool {
        guard !DemoMode.isOn, API.shared === api, let account = api.accountID else { return false }
        if configuredAccount == account { return true }
        guard checkSupportAfter <= Date() else { return false }
        checkSupportAfter = Date().addingTimeInterval(15)
        let supported: Bool
        do {
            supported = try await fetch().features.contains("push_relay_v1")
        } catch APIError.http(404, _) {
            supported = false
        } catch {
            return false
        }
        guard !DemoMode.isOn, API.shared === api else { return false }
        if configuredAccount == account { return true }
        setSupport(account, supported: supported)
        return true
    }

    func reset() {
        configuredAccount = nil
        supportedAccount = nil
        pending = nil
        retryAfter = .distantPast
        checkSupportAfter = .distantPast
    }

    func needsRegistration(_ account: String) -> Bool {
        !DemoMode.isOn && account == supportedAccount && account == API.shared.accountID && host != nil
    }

    func registration(account: String, token: String, environment: String) async -> [String: String]? {
        guard needsRegistration(account), let key = try? loadKey() else { return nil }
        let api = API.shared
        let id = SHA256.hash(data: Data((environment + "/" + token).utf8)).map { String(format: "%02x", $0) }.joined()
        if let old = saved(account), let previous = old["id"], previous != id, let revoke = old["revoke"] {
            enqueueRevocation(id: previous, token: revoke)
            _ = delete("push.relay." + account)
        }
        if let stored = saved(account), stored["id"] == id, let send = stored["send"] {
            let registration = ["id": id, "send": send, "publicKey": key.publicKey.rawRepresentation.base64EncodedString()]
            do {
                _ = try await post("verify", body: ["id": id], credential: send)
            } catch RelayError.rejected {
                guard API.shared === api, needsRegistration(account), saved(account) == stored else { return nil }
                _ = delete("push.relay." + account)
                await beginRegistration(account: account, id: id, token: token, environment: environment)
                return nil
            } catch {
                // A temporary relay outage does not invalidate the bridge's saved credentials.
            }
            return API.shared === api && needsRegistration(account) && saved(account) == stored ? registration : nil
        }
        await beginRegistration(account: account, id: id, token: token, environment: environment)
        return nil
    }

    private func beginRegistration(account: String, id: String, token: String, environment: String) async {
        if pending?.id == id, let expires = pending?.expires, expires > Date() { return }
        guard retryAfter <= Date() else { return }
        let nonce = SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        let signer = P256.Signing.PrivateKey()
        pending = (account, id, nonce, signer, Date().addingTimeInterval(600))
        do {
            _ = try await post("register", body: ["token": token, "environment": environment, "scope": account, "nonce": nonce,
                "signingKey": signer.publicKey.x963Representation.base64EncodedString()])
        } catch {
            if pending?.nonce == nonce { pending = nil; retryAfter = Date().addingTimeInterval(120) }
        }
    }

    func challenge(_ info: [AnyHashable: Any]) async -> Bool {
        guard let p = pending, p.expires > Date(), needsRegistration(p.account), confirming != p.nonce,
              info["relayNonce"] as? String == p.nonce, let proof = info["relayChallenge"] as? String else { return false }
        let api = API.shared
        confirming = p.nonce
        defer { if confirming == p.nonce { confirming = nil } }
        do {
            let signed = Data([p.id, p.nonce, proof].joined(separator: "/").utf8)
            let signature = try p.signer.signature(for: signed).rawRepresentation.base64EncodedString()
            var result = try await post("confirm", body: ["id": p.id, "nonce": p.nonce, "proof": proof, "signature": signature])
            guard let revoke = result["revoke"], result["send"] != nil else { return false }
            guard API.shared === api, needsRegistration(p.account), pending?.nonce == p.nonce else {
                enqueueRevocation(id: p.id, token: revoke)
                return false
            }
            result["id"] = p.id
            let encoded = try JSONEncoder().encode(result)
            guard write("push.relay." + p.account, encoded.base64EncodedString()) else {
                pending = nil
                retryAfter = Date().addingTimeInterval(120)
                enqueueRevocation(id: p.id, token: revoke)
                return false
            }
            pending = nil
            registrationChanged()
            return true
        } catch { return false }
    }

    private func saved(_ account: String) -> [String: String]? {
        guard let value = read("push.relay." + account), let data = Data(base64Encoded: value),
              let stored = try? JSONDecoder().decode([String: String].self, from: data),
              let token = stored["revoke"], revocationList()[token] == nil else { return nil }
        return stored
    }

    func signOut(_ account: String) {
        guard !DemoMode.isOn else { return }
        if configuredAccount == account { reset() }
        if pending?.account == account { pending = nil }
        if let r = saved(account), let id = r["id"], let token = r["revoke"] {
            enqueueRevocation(id: id, token: token)
            _ = delete("push.relay." + account)
        }
    }

    private let revocations = "push.relay.revocations"
    private func enqueueRevocation(id: String, token: String) {
        unpersistedRevocations[token] = id
        if saveRevocations(revocationList()) { unpersistedRevocations.removeAll() }
        drainRevocations()
    }

    private func saveRevocations(_ items: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(items) else { return false }
        return write(revocations, data.base64EncodedString())
    }

    private func revocationList() -> [String: String] {
        let raw = read(revocations).flatMap { Data(base64Encoded: $0) }
        let stored = raw.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        return stored.merging(unpersistedRevocations) { _, latest in latest }
    }

    @discardableResult
    func drainRevocations() -> Task<Void, Never>? {
        guard !DemoMode.isOn else { return nil }
        if let revoking { return revoking }
        guard !revocationList().isEmpty else { return nil }
        let task = Task {
            defer { revoking = nil }
            var attempted = Set<String>()
            while !DemoMode.isOn, let (token, id) = revocationList().first(where: { !attempted.contains($0.key) }) {
                attempted.insert(token)
                if (try? await post("revoke", body: ["id": id], credential: token)) != nil {
                    var remaining = revocationList()
                    remaining.removeValue(forKey: token)
                    unpersistedRevocations.removeValue(forKey: token)
                    if saveRevocations(remaining) { unpersistedRevocations.removeAll() }
                }
            }
        }
        revoking = task
        return task
    }
}

private final class RelayRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
