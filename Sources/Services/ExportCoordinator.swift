import Foundation
import Synchronization

func sanitizeCSV(_ value: String) -> String {
    // Prevent spreadsheet formula injection from untrusted OCR strings.
    var v = value
    if let first = v.first, "=+-@".contains(first) {
        v = "'" + v
    }
    return "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}

func formatCSV(for records: [BondRecord]) -> String {
    let cols = ["id", "captured_at", "series", "serial_number", "issue_month", "issue_year", "date_check",
                "face_value_usd", "registered_owner", "second_name", "second_role",
                "address", "tax_id", "issuing_agent", "dating_stamp", "status", "notes", "photo", "source_photo", "raw_ocr"]
    let rows: [[String]] = records.map { r in
        [r.id, r.capturedAt, r.series, r.serial, r.issueMonth, r.issueYear, dateCheck(for: r, among: records),
         r.denomination, r.owner, r.secondName, r.secondRole,
         r.address, r.taxID, r.issuingAgent, r.datingStamp,
         r.status, r.notes, r.photo, r.sourcePhoto, r.rawOCR]
    }
    return ([cols.map(sanitizeCSV).joined(separator: ",")] + rows.map {
        $0.map(sanitizeCSV).joined(separator: ",")
    }).joined(separator: "\r\n") + "\r\n"
}

func exportCSV(_ records: [BondRecord], to url: URL = csvURL) throws {
    guard !isProductionStorageProtected(destination: url) else {
        throw StorageError.productionAccessForbidden(url.path)
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let csv = formatCSV(for: records)
    try csv.write(to: url, atomically: true, encoding: .utf8)
}

func exportJSON(_ records: [BondRecord], to url: URL = recordsURL) throws {
    guard !isProductionStorageProtected(destination: url) else {
        throw StorageError.productionAccessForbidden(url.path)
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let jsonData = try encoder.encode(records)
    try jsonData.write(to: url, options: .atomic)
}

// MARK: - Automatic Mirror Exports (Debounced Live Sync & Serialized Flush)

final class ExportConfiguration: Sendable {
    static let shared = ExportConfiguration()
    private let custom = Mutex<(records: URL?, csv: URL?)>((nil, nil))

    var destinations: (records: URL, csv: URL) {
        let pair = custom.withLock { $0 }
        return (pair.records ?? recordsURLDefault, pair.csv ?? csvURLDefault)
    }

    var recordsURL: URL { destinations.records }
    var csvURL: URL { destinations.csv }

    func setCustomDestinations(records: URL?, csv: URL?) {
        custom.withLock { $0 = (records, csv) }
    }

    func resetToDefaults() {
        setCustomDestinations(records: nil, csv: nil)
    }
}

/// Serializes and coordinates mirror exports (JSON + CSV).
/// Enforces single-threaded disk writes, debounces rapid successive updates,
/// prevents stale snapshots from overwriting newer writes, and executes flushes synchronously.
final class ExportCoordinator: Sendable {
    static let shared = ExportCoordinator()

    private let syncQueue = DispatchQueue(label: "bondscanner.export-sync", qos: .utility)
    private struct Schedule: Sendable {
        var version: UInt64 = 0
        var pending: Task<Void, Never>?
    }

    private let scheduleState = Mutex(Schedule())

    /// Serialize user exports with mirror writes, including when the chosen
    /// destination is the collection's live CSV.
    func export(_ records: [BondRecord], to destination: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            syncQueue.async {
                continuation.resume(with: Result { try exportCSV(records, to: destination) })
            }
        }
    }

    func schedule(records: [BondRecord], delay: TimeInterval = 0.35) {
        let targets = ExportConfiguration.shared.destinations
        scheduleState.withLock { state in
            state.version &+= 1
            let version = state.version
            state.pending?.cancel()
            state.pending = Task(priority: .utility) { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, delay))) } catch { return }
                guard let self, !Task.isCancelled else { return }
                syncQueue.async {
                    guard self.scheduleState.withLock({ $0.version == version }) else { return }
                    self.performExport(snapshot: records, version: version, targets: targets, logPrefix: "automatic export")
                }
            }
        }
    }

    func flush(records: [BondRecord]) {
        let targets = ExportConfiguration.shared.destinations
        let version = scheduleState.withLock { state in
            state.version &+= 1
            state.pending?.cancel()
            state.pending = nil
            return state.version
        }
        syncQueue.sync {
            guard scheduleState.withLock({ $0.version == version }) else { return }
            performExport(snapshot: records, version: version, targets: targets, logPrefix: "flush export")
        }
    }

    private func performExport(snapshot: [BondRecord], version: UInt64, targets: (records: URL, csv: URL), logPrefix: String) {
        let (destRecordsURL, destCSVURL) = targets
        guard !isProductionStorageProtected(destination: destRecordsURL),
              !isProductionStorageProtected(destination: destCSVURL)
        else {
            ScanLog.shared.write("\(logPrefix) skipped: production destinations protected during test mode")
            return
        }
        do {
            try exportJSON(snapshot, to: destRecordsURL)
            try exportCSV(snapshot, to: destCSVURL)
            ScanLog.shared.write("\(logPrefix) synced count=\(snapshot.count) version=\(version)")
        } catch {
            ScanLog.shared.write("\(logPrefix) failed: \(error.localizedDescription)")
        }
    }
}
