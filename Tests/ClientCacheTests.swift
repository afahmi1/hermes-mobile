import Foundation

@main struct ClientCacheTests {
    @MainActor static func main() async throws {
        let server = Process(), output = Pipe(), input = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", "-u", "-c", #"""
import json, sys, threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlsplit, parse_qs
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        path = urlsplit(self.path)
        tag = self.headers.get('If-None-Match')
        if '/media/' in path.path:
            if '/old/' in path.path or self.headers.get('X-Hermes-Preview') != 'tile-v1':
                return self.reply("original")
            if '/other/' in path.path and tag: return self.send_error(412)
            if '/denied/' in path.path: return self.send_error(403)
            if tag == '"tile"':
                self.server.hits += 1
                if self.server.hits == 1:
                    self.send_response(304)
                    self.end_headers()
                    return
                return self.reply("changed", '"new"')
            return self.reply("tile", '"tile"')
        if path.path.endswith('/fixture/messages'):
            offset = int(parse_qs(path.query)['offset'][0])
            if offset == 83:
                return self.reply(dict(data=[dict(id=1, role='user', content='earlier')], has_more=False))
            if offset: return self.send_error(400)
            self.server.reads += 1
            if self.server.reads == 2:
                if tag != '"first"': return self.send_error(412)
                self.send_response(304)
                self.end_headers()
                return
            more = self.server.reads == 1
            rows = [dict(id=i, role='user', content='item %d ' % i + 'example ' * 300) for i in range(2,14)]
            return self.reply(dict(data=rows, has_more=more, next_offset=83), '"first"' if more else '"second"')
        self.send_error(404)
    def reply(self, value, tag=None):
        data = json.dumps(value).encode()
        self.send_response(200)
        if tag: self.send_header('ETag', tag)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)
server = HTTPServer(('127.0.0.1',0), Handler)
server.reads = server.hits = 0
threading.Thread(target=server.serve_forever, daemon=True).start()
print(server.server_port)
sys.stdin.read()
"""#]
        server.standardOutput = output
        server.standardInput = input
        try server.run()
        defer {
            try? input.fileHandleForWriting.close()
            server.waitUntilExit()
            API.activate(nil)
        }
        let port = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        API.activate(GatewayLogin(server: URL(string: "http://127.0.0.1:\(port)")!, token: UUID().uuidString))
        func tile(_ chat: String) async throws -> String {
            let data = try await API.shared.chatThumbnail(profile: "default", session: chat, digest: "same")
            return try JSONDecoder().decode(String.self, from: data)
        }
        let initial = try await tile("fixture")
        precondition(initial == "tile", "A chat tile fetched the full original")
        let unchanged = try await tile("fixture")
        let replaced = try await tile("fixture")
        let other = try await tile("other")
        let legacyImage = try await tile("old")
        precondition(unchanged == "tile" && replaced == "changed" && other == "tile" && legacyImage == "original")
        do {
            _ = try await tile("denied")
            preconditionFailure("A refused image must not appear")
        } catch APIError.http(403, _) {}
        let original = try await API.shared.chatMedia(profile: "default", session: "fixture", digest: "same")
        precondition(String(decoding: original, as: UTF8.self) == #""original""#)
        let app = AppModel()
        let key = app.inboxKey(profile: "default", filter: "transcript/fixture")!
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HermesInbox/\(app.inboxAccount!)/transcripts")
        let first = ChatModel(profile: "default", sessionId: "fixture", app: app)
        await first.load(resumeLive: false)
        precondition(first.hasOlder && first.items.count == 12)
        for _ in 0..<100 {
            if await InboxDisk.shared.transcript(key) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let file = files.first!
        let bytes = try Data(contentsOf: file)
        let decoded = TranscriptSnapshot.unpack(bytes)!
        let plain = try JSONEncoder().encode(decoded)
        print("Transcript bytes before compression", plain.count, "on disk", bytes.count)
        let reopened = ChatModel(profile: "default", sessionId: "fixture", app: app)
        await reopened.load(resumeLive: false)
        precondition(reopened.error == nil && reopened.cachedAt == nil, "Reopen did not revalidate the saved page")
        precondition(reopened.hasOlder && reopened.items.count == 12)
        await reopened.loadOlder()
        precondition(reopened.items.first?.text == "earlier" && !reopened.hasOlder)
        let changed = ChatModel(profile: "default", sessionId: "fixture", app: app)
        await changed.load(resumeLive: false)
        precondition(!changed.hasOlder, "Equal visible rows can have a different raw continuation")
        precondition(bytes.count < 4096, "Large repetitive page was stored verbatim")
        try bytes.prefix(bytes.count / 2).write(to: file)
        let broken = await InboxDisk.shared.transcript(key)
        precondition(broken == nil)
        try Data(#"{"messages":[],"savedAt":0,"hasOlder":false}"#.utf8).write(to: file)
        let legacy = await InboxDisk.shared.transcript(key)
        precondition(legacy?.messages.isEmpty == true)
        let large = try JSONDecoder().decode(StoredMessage.self, from: JSONSerialization.data(withJSONObject:
            ["role": "user", "content": String(repeating: "x", count: 600_000)]))
        await InboxDisk.shared.saveTranscript([large, large], at: Date(), key: key, hasOlder: false, validator: "unsafe")
        let trimmed = await InboxDisk.shared.transcript(key)
        precondition(trimmed?.messages.count == 1 && trimmed?.validator == nil && trimmed?.nextOffset == 0)
        await InboxDisk.shared.forget(app.inboxAccount!)
        print("Reopened a protected snapshot with a 304 and continued at its raw history offset")
    }
}
