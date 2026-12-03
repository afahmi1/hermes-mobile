import CryptoKit
import Foundation

/// The shipped app pins its relay host. A paired gateway receives only its send credential.
@MainActor
final class RelayRegistration {
    static let shared = RelayRegistration()
    private enum RelayError: Error { case rejected }
    private var supportedAccount: String?
    private var pending: (account: String, id: String, nonce: String, signer: P256.Signing.PrivateKey, expires: Date)?
    private var retryAfter = Date.distantPast
    private var revoking = false
    private var host: URL? {
        guard let name = Bundle.main.object(forInfoDictionaryKey: "RelayHost") as? String,
              !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
        return URL(string: "https://" + name)
    }

    private func post(_ path: String, body: [String: String], credential: String? = nil) async throws -> [String: String] {
        guard let host else { throw URLError(.unsupportedURL) }
        var request = URLRequest(url: host.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let credential { request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request, delegate: RelayRedirectGuard())
        if (response as? HTTPURLResponse)?.statusCode == 403 { throw RelayError.rejected }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    func configure(_ account: String?, supported: Bool) {
        let next = supported ? account : nil
        if supportedAccount != next { pending = nil; retryAfter = .distantPast }
        supportedAccount = next
        drainRevocations()
        PushRegistration.shared.sync(force: true)
    }

    func needsRegistration(_ account: String) -> Bool { account == supportedAccount && host != nil }

    func registration(account: String, token: String, environment: String) async -> [String: String]? {
        guard account == supportedAccount, host != nil else { return nil }
        let id = SHA256.hash(data: Data((environment + "/" + token).utf8)).map { String(format: "%02x", $0) }.joined()
        if let old = saved(account), let previous = old["id"], previous != id, let revoke = old["revoke"] {
            enqueueRevocation(id: previous, token: revoke)
            _ = Keychain.delete("push.relay." + account)
        }
        if let stored = saved(account), stored["id"] == id, let send = stored["send"],
           let key = try? RelayDeviceKey.load(create: true) {
            do {
                _ = try await post("verify", body: ["id": id], credential: send)
                return ["id": id, "send": send, "publicKey": key.publicKey.rawRepresentation.base64EncodedString()]
            } catch RelayError.rejected {
                _ = Keychain.delete("push.relay." + account)
            } catch { return nil }

        }
        if pending?.id == id, let expires = pending?.expires, expires > Date() { return nil }
        guard retryAfter <= Date() else { return nil }
        let nonce = SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        let signer = P256.Signing.PrivateKey()
        pending = (account, id, nonce, signer, Date().addingTimeInterval(600))
        do {
            _ = try await post("register", body: ["token": token, "environment": environment, "scope": account, "nonce": nonce,
                "signingKey": signer.publicKey.x963Representation.base64EncodedString()])
        } catch {
            if pending?.nonce == nonce { pending = nil; retryAfter = Date().addingTimeInterval(120) }
        }
        return nil
    }

    func challenge(_ info: [AnyHashable: Any]) async -> Bool {
        guard let p = pending, p.expires > Date(), API.shared.accountID == p.account,
              info["relayNonce"] as? String == p.nonce, let proof = info["relayChallenge"] as? String else { return false }
        do {
            let signed = Data([p.id, p.nonce, proof].joined(separator: "/").utf8)
            let signature = try p.signer.signature(for: signed).rawRepresentation.base64EncodedString()
            var result = try await post("confirm", body: ["id": p.id, "nonce": p.nonce, "proof": proof, "signature": signature])
            guard let revoke = result["revoke"], result["send"] != nil else { return false }
            guard supportedAccount == p.account, API.shared.accountID == p.account, pending?.nonce == p.nonce else {
                enqueueRevocation(id: p.id, token: revoke)
                return false
            }
            result["id"] = p.id
            let encoded = try JSONEncoder().encode(result)
            guard Keychain.write("push.relay." + p.account, encoded.base64EncodedString()) else {
                enqueueRevocation(id: p.id, token: revoke)
                return false
            }
            pending = nil
            PushRegistration.shared.sync(force: true)
            return true
        } catch { return false }
    }

    private func saved(_ account: String) -> [String: String]? {
        guard let value = Keychain.read("push.relay." + account), let data = Data(base64Encoded: value) else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }

    func signOut(_ account: String) {
        if supportedAccount == account { supportedAccount = nil }
        if pending?.account == account { pending = nil }
        if let r = saved(account), let id = r["id"], let token = r["revoke"] {
            enqueueRevocation(id: id, token: token)
            _ = Keychain.delete("push.relay." + account)
        }
    }

    private let revocations = "push.relay.revocations"
    private func enqueueRevocation(id: String, token: String) {
        var items = revocationList()
        items[token] = id
        if let data = try? JSONEncoder().encode(items) { _ = Keychain.write(revocations, data.base64EncodedString()) }
        drainRevocations()
    }
    private func revocationList() -> [String: String] {
        guard let raw = Keychain.read(revocations), let data = Data(base64Encoded: raw) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
    func drainRevocations() {
        guard !revoking, !revocationList().isEmpty else { return }
        revoking = true
        Task {
            defer { revoking = false }
            for (token, id) in revocationList() {
                if (try? await post("revoke", body: ["id": id], credential: token)) != nil {
                    var remaining = revocationList()
                    remaining.removeValue(forKey: token)
                    if let encoded = try? JSONEncoder().encode(remaining) {
                        _ = Keychain.write(revocations, encoded.base64EncodedString())
                    }
                }
            }
        }
    }
}

private final class RelayRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
