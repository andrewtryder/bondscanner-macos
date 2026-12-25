import Foundation

/// The launch lock is held across these calls. Only value snapshots cross
/// back to AppKit. No SQLite transaction spans a suspension point.
actor CollectionStore {
    func applyPending() throws {
        _ = try CollectionLocationPreferences().applyPending(backups: backupsRoot)
    }

    func validate(root: URL, existing: Bool) throws {
        if existing || FileManager.default.fileExists(atPath: root.appendingPathComponent("bonds.sqlite3").path) {
            _ = try CollectionValidator.validate(root: root, backups: backupsRoot)
        } else {
            try CollectionValidator.validateFirstLaunch(root: root)
        }
    }

    func open() throws -> [BondRecord] {
        let databaseAlreadyExists = FileManager.default.fileExists(atPath: databaseURL.path)
        if !databaseAlreadyExists {
            try CollectionValidator.validateFirstLaunch(root: outputRoot)
        }
        try FileManager.default.createDirectory(at: photosRoot, withIntermediateDirectories: true)
        let db = try DatabaseManager(url: databaseURL)
        var records: [BondRecord]
        if databaseAlreadyExists {
            records = try db.loadAllRecords()
            // An existing empty database and a populated legacy export are ambiguous.
            // Do not import or overwrite that file without a recovery decision.
            if records.isEmpty, FileManager.default.fileExists(atPath: recordsURL.path) {
                let data = try Data(contentsOf: recordsURL)
                let legacyRecords = try JSONDecoder().decode([BondRecord].self, from: data)
                guard legacyRecords.isEmpty else {
                    throw DatabaseError.restoreFailed("The database is empty but records.json contains records. Both files were preserved; resolve the mismatch before starting.")
                }
            }
        } else {
            records = try db.migrateFromJSONIfNeeded(jsonURL: recordsURL)
        }
        if !databaseAlreadyExists {
            for i in records.indices {
                applyRequiredStatus(&records[i])
            }
            try db.upsertRecords(records)
        }
        DatabaseManager.setSharedInstance(db)
        scheduleAutomaticExports(records: records)
        if !isTestModeActive, ProcessInfo.processInfo.environment["BONDSCANNER_OUTPUT_ROOT"] == nil {
            let preferences = CollectionLocationPreferences()
            var state = try preferences.load()
            if state.activePath == nil {
                state.activePath = outputRoot.standardizedFileURL.path
                try preferences.save(state)
            }
        }
        return records
    }
}
