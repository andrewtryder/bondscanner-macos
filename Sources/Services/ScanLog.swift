import Foundation
import Synchronization

/// Log only operational telemetry. No OCR text, names, tax IDs, or serial numbers.
final class ScanLog: Sendable {
    static let shared = ScanLog()
    private struct Settings: Sendable {
        var enabled = true
        var destination: URL?
    }

    private let settings = Mutex(Settings())
    private let lock = NSLock()
    var isEnabled: Bool {
        get { settings.withLock { $0.enabled } }
        set { settings.withLock { $0.enabled = newValue } }
    }

    func setCustomLogURL(_ url: URL?) {
        settings.withLock { $0.destination = url }
    }

    func resetToDefaults() {
        setCustomLogURL(nil)
    }

    func write(_ event: String) {
        lock.lock()
        defer { lock.unlock() }
        let snapshot = settings.withLock { $0 }
        guard snapshot.enabled else { return }
        let targetURL = snapshot.destination ?? debugURL
        if isProductionStorageProtected(destination: targetURL) {
            // Guard: in test mode, never create or write to production scan-debug.log
            return
        }
        let dir = targetURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: targetURL.path) {
            _ = FileManager.default.createFile(atPath: targetURL.path, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: targetURL.path) else { return }
        defer { handle.closeFile() }
        handle.seekToEndOfFile()
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("[\(timestamp)] \(event)\n".utf8)
        handle.write(data)
    }
}
