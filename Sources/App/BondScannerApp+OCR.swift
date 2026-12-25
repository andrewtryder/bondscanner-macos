import AppKit
import AudioToolbox
import AVFoundation
import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import Vision

extension BondScannerApp {
    func enqueueOCR(
        id: String,
        originalURL: URL,
        automatic: Bool,
        requestedAt: TimeInterval = Date().timeIntervalSince1970,
        associatedPhotos: [String]? = nil
    ) {
        let focus = shouldFocusIssueDate()
        let recent = recentScanIssueDates(before: ISO8601DateFormatter().string(from: Date()), among: records)
        var bracketed: [(biasEV: Float, url: URL, relativePath: String)] = []
        if let assoc = associatedPhotos {
            for rel in assoc where rel.hasSuffix("EV.jpg") {
                let url = outputRoot.appendingPathComponent(rel)
                if FileManager.default.fileExists(atPath: url.path) {
                    let parsedBias = Self.parseBiasEV(fromRelativePath: rel)
                    bracketed.append((biasEV: parsedBias, url: url, relativePath: rel))
                }
            }
        }
        let job = OCRJobContext(
            id: id,
            originalURL: originalURL,
            automatic: automatic,
            focusIssueDate: focus,
            recentIssueDates: recent,
            captureRequestedAt: requestedAt,
            enqueuedAt: Date().timeIntervalSince1970,
            bracketedExposures: bracketed
        )
        ocrPending.append(job)
        pumpOCR()
    }

    private static func parseBiasEV(fromRelativePath relativePath: String) -> Float {
        let name = URL(fileURLWithPath: relativePath).deletingPathExtension().lastPathComponent
        guard let lastUnderscore = name.lastIndex(of: "_") else { return 0.0 }
        let suffix = name[name.index(after: lastUnderscore)...].replacingOccurrences(of: "EV", with: "")
        return Float(suffix) ?? 0.0
    }

    func pumpOCR() {
        guard !ocrBusy, let job = ocrPending.first else { return }
        ocrPending.removeFirst()
        ocrBusy = true
        reviewWindowController?.coordinator.setAIBackgroundWorkDeferred(true)
        let remaining = ocrPending.count
        status("Reading the saved photograph with Apple Vision OCR…" + (remaining > 0 ? " (\(remaining) waiting)." : ""))
        activeOCRID = job.id
        ocrTask = Task { [weak self, ocrService] in
            let started = ProcessInfo.processInfo.systemUptime
            defer { self?.finishOCRJob() }
            do {
                let reading = try await ocrService.recognize(job)
                try Task.checkCancellation()
                guard let self, let row = records.first(where: { $0.id == job.id }) else { return }
                diagnostics.totalOCRCompleted += 1
                diagnostics.totalProcessingTimeMs += (ProcessInfo.processInfo.systemUptime - started) * 1000
                applyReading(reading, to: row, baselinePhoto: row.sourcePhoto, automatic: job.automatic, bracketed: !job.bracketedExposures.isEmpty)
            } catch is CancellationError {
                // Deleted rows stay deleted. PROCESSING rows resume at next launch.
            } catch {
                guard !Task.isCancelled else { return }
                self?.markOCRFailed(id: job.id, message: "Could not read the saved photograph for OCR. The original file is still in the output folder.")
            }
        }
    }

    func cancelOCR(for id: String) {
        ocrPending.removeAll { $0.id == id }
        if activeOCRID == id { ocrTask?.cancel() }
    }

    private func finishOCRJob() {
        activeOCRID = nil
        ocrTask = nil
        ocrBusy = false
        pumpOCR()
        reviewWindowController?.coordinator.setAIBackgroundWorkDeferred(ocrBusy || !ocrPending.isEmpty)
    }

    func markOCRFailed(id: String, message: String) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        var updated = records[index]
        updated.status = "REVIEW"
        updated.notes = message
        updated.revision = (updated.revision ?? 0) + 1
        let dest = outputRoot.appendingPathComponent(updated.photo)
        let src = outputRoot.appendingPathComponent(updated.sourcePhoto)
        if !FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.copyItem(at: src, to: dest)
        }
        var proposed = records
        proposed[index] = updated
        do {
            try saveRecordLive(updated, allRecords: proposed, sortOrder: index)
            records = proposed
        } catch {
            status("OCR failure state could not be saved: \(error.localizedDescription). Photo preserved.")
            ScanLog.shared.write("ocr failure state write failed; photo preserved")
            return
        }
        updateCount()
        preview?.captureFlash(color: .systemRed)
        status(message)
        awaitingSerialFromCapture = false
        ScanLog.shared.write("ocr failed; original photograph preserved")
    }

    func writeProcessedImage(_ data: Data?, to relative: String, fallbackSource: String) {
        guard !relative.isEmpty else { return }
        let dest = outputRoot.appendingPathComponent(relative)
        let original = outputRoot.appendingPathComponent(fallbackSource)
        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data {
                try data.write(to: dest, options: .atomic)
            } else if !fallbackSource.isEmpty, FileManager.default.fileExists(atPath: original.path) {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: original, to: dest)
            }
        } catch {
            ScanLog.shared.write("processed photograph write issue; original is preserved")
            if !FileManager.default.fileExists(atPath: dest.path),
               !fallbackSource.isEmpty,
               FileManager.default.fileExists(atPath: original.path)
            {
                try? FileManager.default.copyItem(at: original, to: dest)
            }
        }
    }

    func priorRecord(for incoming: BondRecord) -> BondRecord? {
        // Indexed SQLite normalized-serial lookup first.
        if let indexedMatches = try? DatabaseManager.shared.findRecordsByNormalizedSerial(incoming.serial, excludingId: incoming.id) {
            for candidate in indexedMatches {
                let match = records.first(where: { $0.id == candidate.id }) ?? candidate
                if canMergeCapture(incoming, into: match) {
                    return match
                }
            }
        }
        // Exact normalized serial in-memory fallback.
        if let match = recordMatchingSerial(incoming.serial, in: records, excluding: incoming.id),
           canMergeCapture(incoming, into: match)
        {
            return match
        }
        // Auto-fill / "still in view" is never a reason to merge on its own.
        return nil
    }

    func endAutoFill(reason: String) {
        guard autoFillRecordId != nil else { return }
        ScanLog.shared.write("auto fill ended: \(reason)")
        autoFillRecordId = nil
        autoFillAttempts = 0
        autoFillRect = nil
        autoFillGoneFrames = 0
    }

    func presentRecord(_ record: BondRecord, flash: NSColor, message: String, automatic: Bool, contributed: Bool, isNew: Bool) {
        var record = record
        let priorStatus = record.status
        let priorNotes = record.notes
        applySequenceFlag(&record)
        if record.status != priorStatus || record.notes != priorNotes,
           let idx = records.firstIndex(where: { $0.id == record.id })
        {
            let previous = records
            records[idx] = record
            do {
                try saveRecordLive(record, allRecords: records, sortOrder: idx)
            } catch {
                records = previous
                status("DATABASE SAVE FAILED: \(error.localizedDescription)")
                preview?.captureFlash(color: .systemRed)
                NSSound.beep()
                ScanLog.shared.write("presentRecord save failed; rolling back in-memory state")
                return
            }
        }
        updateCount()
        let serialDisplay = record.serial.isEmpty ? "unreadable serial" : record.serial
        lastLabel?.stringValue = "Last: \(record.series) \(serialDisplay) | \(record.issueMonth)/\(record.issueYear) | $\(record.denomination) | \(record.status)"
        let captured = normalizeSerial(record.serial)
        if !captured.isEmpty {
            lastCapturedSerial = captured
        }
        awaitingSerialFromCapture = false
        preview?.captureFlash(color: flash)
        status(message)
        emptyFrames = 0
        // AI is suggestion-only and queued after normal OCR/capture has completed.
        // It never runs on the capture or Vision queues.
        if contributed, record.status == "REVIEW" {
            reviewWindowController?.coordinator.automaticallyReviewIfEligible(record)
        }
        if automatic {
            if isNew {
                autoFillRecordId = record.id; autoFillAttempts = 1
            } else {
                autoFillAttempts += 1
            }
            autoFillRecordId = record.id
            if requiredFieldsComplete(record) {
                lockedAfterCapture = true
                autoFillAttempts = autoFillMaxAttempts
                autoFillRect = nil
                ScanLog.shared.write("auto fill complete required_fields=all attempts=\(autoFillAttempts)")
            } else if autoFillAttempts >= autoFillMaxAttempts {
                lockedAfterCapture = true
                autoFillRect = nil
                ScanLog.shared.write("auto fill exhausted attempts=\(autoFillAttempts) missing=\(requiredFieldsMissing(record).joined(separator: ","))")
            } else {
                lockedAfterCapture = false
                if autoFillRect == nil {
                    autoFillRect = priorRect
                }
                nextAutoAllowedAt = Date().timeIntervalSince1970 + retryCooldownInterval
                ScanLog.shared.write("auto fill retry attempts=\(autoFillAttempts)/\(autoFillMaxAttempts) missing=\(requiredFieldsMissing(record).joined(separator: ","))")
            }
        } else {
            lockedAfterCapture = true
        }
    }

    private func applyReading(_ result: PhotoReading, to row: BondRecord, baselinePhoto: String, automatic: Bool, bracketed: Bool) {
        let id = row.id
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            ScanLog.shared.write("ocr result ignored; record no longer present")
            return
        }
        var incoming = result.record
        if bracketed {
            incoming = MultiExposureOCREvaluator.evaluateReadings(
                baselineResult: result.record, baselinePhotoRel: baselinePhoto,
                bracketedResults: result.alternates, baseRecord: row
            ).reconciledRecord
        }
        incoming.id = row.id
        incoming.capturedAt = row.capturedAt
        incoming.sourcePhoto = row.sourcePhoto
        if row.photo.isEmpty {
            incoming.photo = row.sourcePhoto.replacingOccurrences(of: "photos/original_", with: "photos/")
        } else {
            incoming.photo = row.photo
        }
        if let rowAssoc = row.associatedPhotos, !rowAssoc.isEmpty {
            addAssociatedPhotos(to: &incoming, newPhotos: rowAssoc)
        }
        if !row.notes.isEmpty, row.notes != "Photograph saved; OCR pending", !incoming.notes.contains(row.notes) {
            incoming.notes = incoming.notes.isEmpty ? row.notes : "\(row.notes); \(incoming.notes)"
        }
        incoming.revision = (row.revision ?? 0) + 1
        applyRequiredStatus(&incoming)

        // Prevent stale OCR jobs from overwriting newer user changes
        if row.status != "PROCESSING" {
            var preserved = row
            _ = mergeBondRecord(from: incoming, into: &preserved,
                                contributingPhoto: incoming.photo,
                                contributingSource: incoming.sourcePhoto,
                                captureId: row.id)
            incoming = preserved
        }

        if let aid = autoFillRecordId, let target = records.first(where: { $0.id == aid }),
           aid != incoming.id, !canMergeCapture(incoming, into: target)
        {
            let reason = normalizeSerial(incoming.serial).isEmpty
                ? "serial unreadable on retry; saving as new record"
                : "serial does not match retry target; saving as new record"
            endAutoFill(reason: reason)
        }

        // Always persist the processed image so `incoming.photo` resolves on disk across all paths
        writeProcessedImage(result.processedJPEG, to: incoming.photo, fallbackSource: incoming.sourcePhoto)

        // DUPLICATE CONSOLIDATION: Exact, validated serial match with no conflicting fields
        // Prioritized before near-matches so valid captures are not misclassified as near-duplicates
        if let prior = priorRecord(for: incoming), let priorIndex = records.firstIndex(where: { $0.id == prior.id }) {
            var merged = records[priorIndex]
            let filled = mergeBondRecord(from: incoming, into: &merged,
                                         contributingPhoto: incoming.photo,
                                         contributingSource: incoming.sourcePhoto,
                                         captureId: incoming.id)
            let incomingFieldPhotos = Array((incoming.fieldPhoto ?? [:]).values)
            if filled.isEmpty {
                // Exact match with no new fields. Keep the original photograph on disk. Never trash it!
                let preserveNote = "Duplicate scan photo preserved at \(incoming.sourcePhoto)"
                merged.notes = merged.notes.isEmpty ? preserveNote : "\(merged.notes); \(preserveNote)"
                addAssociatedPhotos(
                    to: &merged,
                    newPhotos: [incoming.sourcePhoto, incoming.photo] + (incoming.associatedPhotos ?? []) + incomingFieldPhotos
                )
                let previous = records
                records.removeAll { $0.id == incoming.id }
                if let idx = records.firstIndex(where: { $0.id == prior.id }) {
                    records[idx] = merged
                }
                do {
                    try mergeRecordLive(deleteId: incoming.id, updatedRecord: merged, allRecords: records, sortOrder: priorIndex)
                    ScanLog.shared.write("duplicate consolidated atomically into prior id=\(prior.id.prefix(8)); photo preserved")
                    presentRecord(merged, flash: .systemOrange,
                                  message: "Same bond — no new required fields. Photograph preserved.",
                                  automatic: automatic, contributed: false, isNew: false)
                    checkPendingCameraSwitchAfterCapture()
                } catch {
                    records = previous
                    status("Atomic duplicate merge failed: \(error.localizedDescription). Photo preserved.")
                    preview?.captureFlash(color: .systemRed)
                    NSSound.beep()
                    ScanLog.shared.write("atomic duplicate merge failed; photo preserved")
                    checkPendingCameraSwitchAfterCapture()
                }
                return
            }
            addAssociatedPhotos(
                to: &merged,
                newPhotos: [incoming.sourcePhoto, incoming.photo] + (incoming.associatedPhotos ?? []) + incomingFieldPhotos
            )
            let previous = records
            records.removeAll { $0.id == incoming.id }
            let targetIndex: Int
            if let idx = records.firstIndex(where: { $0.id == prior.id }) {
                records[idx] = merged
                targetIndex = idx
            } else {
                records.append(merged)
                targetIndex = records.count - 1
            }
            do {
                try mergeRecordLive(deleteId: incoming.id, updatedRecord: merged, allRecords: records, sortOrder: targetIndex)
            } catch {
                records = previous
                status("OCR results could not be merged: \(error.localizedDescription). Photo preserved.")
                preview?.captureFlash(color: .systemRed)
                NSSound.beep()
                ScanLog.shared.write("atomic merge failed; photo preserved")
                checkPendingCameraSwitchAfterCapture()
                return
            }
            let fieldList = filled.joined(separator: ", ")
            ScanLog.shared.write("merged fields=\(fieldList) into existing record atomically; photograph kept (prior id=\(prior.id.prefix(8))) status=\(merged.status)")
            let flash: NSColor = requiredFieldsComplete(merged) ? .systemGreen : .systemYellow
            let message = requiredFieldsComplete(merged)
                ? "Updated the existing record with \(fieldList). Automatic validation passed. Remove the bond."
                : "Updated the existing record with \(fieldList). Still missing \(requiredFieldsMissing(merged).joined(separator: ", "))."
            presentRecord(merged, flash: flash, message: message, automatic: automatic, contributed: true, isNew: false)
            checkPendingCameraSwitchAfterCapture()
            return
        }

        // DUPLICATE SAFETY: OCR-confusable near-match handling (Priority 2)
        // Never automatically merge near-matches. Preserve as a separate record for user review with structured review reason.
        if let near = findNearMatchRecord(incoming, in: records, excluding: incoming.id) {
            annotateFieldSources(&incoming, photo: incoming.sourcePhoto, captureId: incoming.id)
            var reasons = Set(incoming.reviewReasons ?? [])
            reasons.insert("near_match: \(near.id)")
            incoming.reviewReasons = Array(reasons).sorted()
            incoming.status = "REVIEW"
            let nearNote = "Near-match with existing record (id: \(near.id.prefix(8))) — preserved as separate record for user review"
            if !incoming.notes.contains(nearNote) {
                incoming.notes = incoming.notes.isEmpty ? nearNote : "\(incoming.notes); \(nearNote)"
            }
            let previous = records
            records[index] = incoming
            do {
                try saveRecordLive(incoming, allRecords: records, sortOrder: index)
                ScanLog.shared.write("near match preserved as separate review record; photo preserved (near id=\(near.id.prefix(8)))")
                presentRecord(incoming, flash: .systemYellow,
                              message: "Near-match detected. Preserved as separate record for user review.",
                              automatic: automatic, contributed: true, isNew: true)
                checkPendingCameraSwitchAfterCapture()
                return
            } catch {
                records = previous
                status("Near-match record could not be saved: \(error.localizedDescription)")
                preview?.captureFlash(color: .systemRed)
                NSSound.beep()
                ScanLog.shared.write("near-match record write failed; photograph preserved")
                checkPendingCameraSwitchAfterCapture()
                return
            }
        }

        annotateFieldSources(&incoming, photo: incoming.sourcePhoto, captureId: incoming.id)
        applyRequiredStatus(&incoming)
        let previous = records
        records[index] = incoming
        do { try saveRecordLive(incoming, allRecords: records, sortOrder: index) }
        catch {
            records = previous
            status("OCR results could not be saved: \(error.localizedDescription)")
            preview?.captureFlash(color: .systemRed)
            NSSound.beep()
            ScanLog.shared.write("ocr record write failed; original photograph preserved")
            checkPendingCameraSwitchAfterCapture()
            return
        }
        ScanLog.shared.write("scan updated status=\(incoming.status) fields_nonempty=\([incoming.series, incoming.serial, incoming.issueMonth, incoming.issueYear, incoming.denomination].filter { !$0.isEmpty }.count) rectified=\(result.rectified) total=\(records.count)")
        let flash: NSColor = incoming.status == "OK" ? .systemGreen : .systemYellow
        let message = incoming.status == "OK"
            ? "OCR complete — automatic validation passed. Remove the bond, then show the next one."
            : "OCR complete — review needed (\(requiredFieldsMissing(incoming).joined(separator: ", "))). Remove the bond, then show the next one."
        let isNew = (incoming.userConfirmedFields ?? []).isEmpty
        presentRecord(incoming, flash: flash, message: message, automatic: automatic, contributed: true, isNew: isNew)
        checkPendingCameraSwitchAfterCapture()
    }

    func applyMultiExposureOCR(
        baselineResult: OCRResult,
        baselinePhotoRel: String,
        bracketedResults: [(biasEV: Float, result: OCRResult, photoRel: String)],
        to id: String,
        automatic: Bool = false
    ) {
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            ScanLog.shared.write("multi-exposure ocr result ignored; record no longer present")
            return
        }
        let reading = PhotoReading(
            record: baselineResult.record,
            rectified: baselineResult.rectified,
            processedJPEG: jpegData(baselineResult.image),
            alternates: bracketedResults.map { ExposureReading(biasEV: $0.biasEV, record: $0.result.record, photoRel: $0.photoRel) }
        )
        applyReading(reading, to: records[index], baselinePhoto: baselinePhotoRel, automatic: automatic, bracketed: true)
    }
}
