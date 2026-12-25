import Foundation

@main struct SendRecoveryTests {
    /// He asks with the phone locked in his pocket. A file with complete protection can be neither written nor read then, and a
    /// message that cannot be saved does not go out. This Mac has the same protection classes as the phone. The simulator has
    /// not: it gives every file the class that works.
    static func savedWithThePhoneLocked(_ key: String) async throws {
        try await InboxDisk.shared.saveOutgoing([Outgoing(id: UUID(), mode: "steer", text: "in celsius", created: Date())], key: key)
        let outbox = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("HermesOutbox")
        let saved = (FileManager.default.enumerator(at: outbox, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }
        precondition(saved.count == 2, "the message on its way and the one for the running reply: \(saved)")
        for file in saved {
            let protection = try file.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
            precondition(protection == .completeUntilFirstUserAuthentication, "a locked phone can't save this: \(protection?.rawValue ?? "no class")")
        }
        try await InboxDisk.shared.saveOutgoing([], key: key)
    }

    @MainActor static func main() async throws {
        let account = UUID().uuidString
        let scope = "default|session/disconnected"
        let key = account + "|outbox/disconnected"
        let disk = ComposerDisk.shared
        defer { disk.deleteAll(account) }
        let submission = UUID(), draft = UUID()
        let file = SendAttachment(mime: "text/plain", filename: "words.txt", base64: "aGk=")
        let paste = PastedText(text: "saved paste")
        let send = PendingSend(id: submission, text: "first", choice: .botDefault, project: nil,
                               attachments: [file], composerText: "first", composerPastes: [paste], returningToComposer: true)
        try await InboxDisk.shared.stage(send, key: key)
        try await savedWithThePhoneLocked(key)
        try disk.write(Data("newer unsent message".utf8), part: .text, account: account, scope: scope, id: draft)
        let snapshot = try disk.restoreSend(send, account: account, scope: scope, id: draft)
        precondition(snapshot.text == "newer unsent message")
        precondition(snapshot.pastes.map(\.text) == ["first", "saved paste"] && snapshot.media == [file])
        // Simulate suspension between the transaction and acknowledging the outbox. Edits survive replay.
        try disk.write(Data("edited after return".utf8), part: .text, account: account, scope: scope, id: draft)
        let recovered = try await InboxDisk.shared.pending(key)!
        precondition(recovered.returningToComposer == true)
        let retry = try disk.restoreSend(recovered, account: account, scope: scope, id: draft)
        precondition(retry.text == "edited after return" && retry.pastes == snapshot.pastes && retry.media == [file])
        try await InboxDisk.shared.acknowledge(submission, key: key)
        let pending = try await InboxDisk.shared.pending(key)
        precondition(pending == nil)
        print("Recovered send, newer draft, pasted text and file survive an interrupted return exactly once")
    }
}
