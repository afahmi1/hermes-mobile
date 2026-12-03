#if targetEnvironment(simulator)
import UIKit

enum ReloadEvents {
    static var source = ""
    static var modified = 0.0
    static var error = ""

    static func begin(_ path: String) {
        source = path
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        error = "Reload failed during command lookup, linking or loading. Check the simulator console."
        write("compiling")
    }

    static func write(_ event: String, detail: String = "") {
        let row: [String: Any] = ["event": event, "file": source, "mtime": modified,
                                  "time": Date().timeIntervalSince1970, "detail": detail]
        DispatchQueue.main.async {
            guard let path = ProcessInfo.processInfo.environment["HM_RELOAD_LOG"],
                  let handle = FileHandle(forWritingAtPath: path),
                  let data = try? JSONSerialization.data(withJSONObject: row) else { return }
            defer { try? handle.close() }
            if event == "loaded" || event == "failed" {
                NotificationCenter.default.post(name: .init("HMReloadStatus"), object: row)
            }
            handle.seekToEndOfFile()
            handle.write(data + Data([10]))
        }
    }
}
#endif
