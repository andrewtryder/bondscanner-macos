import AppKit
import AudioToolbox
import AVFoundation
import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import Vision

extension BondScannerApp {
    @objc func scanNow() {
        // Manual capture never waits on rectangle detection or an in-flight OCR job.
        requestPhotograph(automatic: false)
    }

    func performScan(_ image: CGImage, automaticScan: Bool) {
        if automaticScan {
            guard !isProcessing else { return }
            requestPhotograph(automatic: true, fallback: image)
            return
        }
        requestPhotograph(automatic: false, fallback: image)
    }

    func requestPhotograph(automatic: Bool, fallback: CGImage? = nil) {
        guard !isCameraSwitching else { return }
        let requestedAt = Date().timeIntervalSince1970
        let mode = smartExposurePreferences.loadMode()
        let targetBiases = currentExposureCapabilities.targetExposureBiases(requestedMode: mode)

        if targetBiases.count > 1, photoCaptureSupported, !isCameraSwitching, let camera = captureDevice {
            // Multi-exposure Smart Exposure capture via tested ExposureBracketController
            guard let transaction = captureTransactionCoordinator.startTransaction(
                automatic: automatic,
                targetBiases: targetBiases,
                deviceUniqueID: camera.uniqueID,
                sessionGeneration: cameraSessionGeneration
            ) else {
                return
            }
            if automatic {
                isProcessing = true
            } else {
                lockedAfterCapture = true
            }
            ScanLog.shared.write("smart exposure bracket started targets=\(targetBiases)")
            status("Smart Exposure: capturing multi-exposure sequence (\(targetBiases.count) exposures)…")

            executeMultiExposureCapture(transaction: transaction, camera: camera, requestedAt: requestedAt, fallback: fallback)
            return
        }

        // Single photo capture (standard path)
        if photoCaptureSupported, !isCameraSwitching {
            guard let transaction = captureTransactionCoordinator.startTransaction(
                automatic: automatic,
                targetBiases: [0.0],
                deviceUniqueID: captureDevice?.uniqueID,
                sessionGeneration: cameraSessionGeneration
            ) else {
                return
            }
            let settings = AVCapturePhotoSettings()
            photoRequests[settings.uniqueID] = PhotoRequestInfo(
                transactionId: transaction.id,
                sessionGeneration: transaction.sessionGeneration,
                deviceUniqueID: transaction.deviceUniqueID,
                automatic: automatic,
                requestedAt: requestedAt,
                biasEV: 0.0,
                completion: nil
            )
            if automatic {
                isProcessing = true
            } else {
                lockedAfterCapture = true
            }
            let waiting = ocrPending.count + (ocrBusy ? 1 : 0)
            ScanLog.shared.write("photograph requested mode=\(automatic ? "auto" : "manual") via=photoOutput ocr_queue=\(waiting)")
            cameraController.capture(settings, generation: cameraSessionGeneration)
            if !automatic {
                status(waiting > 0
                    ? "Capturing photograph… (\(waiting) still being read)."
                    : "Capturing full-resolution photograph…")
            }
            return
        }
        let image = fallback ?? latestImage
        guard let image = image else {
            if automatic {
                isProcessing = false
            } else {
                status("No image from camera yet.")
            }
            return
        }
        if automatic {
            isProcessing = true
        } else {
            lockedAfterCapture = true
        }
        ScanLog.shared.write("photograph requested mode=\(automatic ? "auto" : "manual") via=videoFrame frame=\(image.width)x\(image.height)")
        finishCapture(image: image, jpegBytes: nil, automatic: automatic, requestedAt: requestedAt)
    }

    func captureOnePhoto(
        transaction: CaptureTransaction,
        biasEV: Float,
        fallback: CGImage?,
        completion: @escaping (Result<CapturedExposure, Error>) -> Void
    ) {
        guard !transaction.isCancelled,
              transaction.sessionGeneration == cameraSessionGeneration
        else {
            completion(.failure(ExposureBracketError.captureCancelled))
            return
        }

        if photoCaptureSupported, !isCameraSwitching {
            let settings = AVCapturePhotoSettings()
            photoRequests[settings.uniqueID] = PhotoRequestInfo(
                transactionId: transaction.id,
                sessionGeneration: transaction.sessionGeneration,
                deviceUniqueID: transaction.deviceUniqueID,
                automatic: transaction.automatic,
                requestedAt: Date().timeIntervalSince1970,
                biasEV: biasEV,
                completion: completion
            )
            cameraController.capture(settings, generation: cameraSessionGeneration)
            return
        }

        if let image = fallback ?? latestImage {
            let quality = evaluateImageQuality(image)
            let exp = CapturedExposure(
                biasEV: biasEV,
                image: image,
                jpegBytes: nil,
                capturedAt: Date().timeIntervalSince1970,
                meanLuminance: quality.meanLuminance,
                sharpnessScore: quality.sharpnessScore,
                isBaseline: biasEV == 0.0
            )
            completion(.success(exp))
        } else {
            completion(.failure(NSError(domain: "Camera", code: 5, userInfo: [NSLocalizedDescriptionKey: "No video frame available"])))
        }
    }

    func executeMultiExposureCapture(
        transaction: CaptureTransaction,
        camera: AVCaptureDevice,
        requestedAt: TimeInterval,
        fallback: CGImage?
    ) {
        let adapter = AVCaptureExposureAdapter(
            device: camera,
            capabilities: currentExposureCapabilities,
            settlingTimeout: exposureBracketController.timeoutSeconds,
            workQueue: cameraController.cameraQueue
        ) { [weak self] bias, done in
            DispatchQueue.main.async {
                guard let self = self else {
                    done(.failure(ExposureBracketError.captureCancelled))
                    return
                }
                self.captureOnePhoto(transaction: transaction, biasEV: bias, fallback: fallback, completion: done)
            }
        }

        exposureBracketController.executeBracket(transaction: transaction, camera: adapter) { [weak self] bracketResult in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.handleBracketCompletion(transaction: transaction, result: bracketResult)
            }
        }
    }

    private func isCurrentCaptureTransaction(_ transaction: CaptureTransaction) -> Bool {
        !transaction.isCancelled
            && transaction.sessionGeneration == cameraSessionGeneration
            && captureTransactionCoordinator.isTransactionActive(id: transaction.id)
    }

    func handleBracketCompletion(transaction: CaptureTransaction, result: Result<[CapturedExposure], Error>) {
        guard isCurrentCaptureTransaction(transaction) else {
            captureTransactionCoordinator.finishTransaction(id: transaction.id)
            ScanLog.shared.write("ignoring obsolete bracket completion id=\(transaction.id.uuidString.prefix(8)) gen=\(transaction.sessionGeneration) currentGen=\(cameraSessionGeneration)")
            return
        }

        switch result {
        case let .failure(error):
            captureTransactionCoordinator.finishTransaction(id: transaction.id)
            isProcessing = false
            if (error as? ExposureBracketError) == .captureCancelled || transaction.isCancelled {
                ScanLog.shared.write("smart exposure bracket cancelled id=\(transaction.id.uuidString.prefix(8))")
                checkPendingCameraSwitchAfterCapture()
                return
            }
            status("Smart Exposure failed: \(error.localizedDescription)")
            preview?.captureFlash(color: .systemRed)
            checkPendingCameraSwitchAfterCapture()
        case let .success(exposures):
            transaction.replaceExposures(exposures)
            finishMultiExposureCapture(transaction: transaction)
        }
    }

    func finishMultiExposureCapture(transaction: CaptureTransaction) {
        guard isCurrentCaptureTransaction(transaction) else {
            captureTransactionCoordinator.finishTransaction(id: transaction.id)
            ScanLog.shared.write("ignoring obsolete finishMultiExposureCapture id=\(transaction.id.uuidString.prefix(8)) gen=\(transaction.sessionGeneration) currentGen=\(cameraSessionGeneration)")
            return
        }
        guard let baseline = transaction.baselineExposure else {
            captureTransactionCoordinator.finishTransaction(id: transaction.id)
            isProcessing = false
            status("Capture failed: No exposures captured.")
            checkPendingCameraSwitchAfterCapture()
            return
        }

        if transaction.capturedExposures.count <= 1 {
            captureTransactionCoordinator.finishTransaction(id: transaction.id)
            finishCapture(image: baseline.image, jpegBytes: baseline.jpegBytes, automatic: transaction.automatic, requestedAt: transaction.requestedAt)
            checkPendingCameraSwitchAfterCapture()
            return
        }

        let id = transaction.id.uuidString
        let capturedAt = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: transaction.requestedAt))
        let baseFilename = "\(capturedAt.replacingOccurrences(of: ":", with: "-"))_\(id.prefix(8)).jpg"
        let primaryOriginalRel = "photos/original_" + baseFilename
        let primaryProcessedRel = "photos/" + baseFilename
        let primaryOriginalURL = outputRoot.appendingPathComponent(primaryOriginalRel)
        let primaryProcessedURL = outputRoot.appendingPathComponent(primaryProcessedRel)

        saveQueue.async { [weak self] in
            guard let self = self else { return }
            var qualityNotes: [String] = []

            let quality = evaluateImageQuality(baseline.image)
            if quality.isBlurry {
                qualityNotes.append("blurry (\(String(format: "%.3f", quality.sharpnessScore)))")
            }
            if quality.isUnderExposed {
                qualityNotes.append("underexposed")
            }
            if quality.isOverExposed {
                qualityNotes.append("overexposed")
            }

            var savedBracketed: [(biasEV: Float, url: URL, relativePath: String)] = []
            do {
                try FileManager.default.createDirectory(at: photosRoot, withIntermediateDirectories: true)

                guard let baseData = baseline.jpegBytes ?? jpegData(baseline.image) else {
                    throw NSError(domain: "Save", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode baseline photo"])
                }
                try baseData.write(to: primaryOriginalURL, options: .atomic)
                // Ensure the primary processed path also exists immediately so the record
                // never references a missing file before or during OCR.
                try baseData.write(to: primaryProcessedURL, options: .atomic)

                for exp in transaction.capturedExposures where !exp.isBaseline {
                    let biasStr = String(format: "%+.1fEV", exp.biasEV)
                    let bracketFilename = "original_\(capturedAt.replacingOccurrences(of: ":", with: "-"))_\(id.prefix(8))_\(biasStr).jpg"
                    let bracketRel = "photos/" + bracketFilename
                    let bracketURL = outputRoot.appendingPathComponent(bracketRel)
                    if let expData = exp.jpegBytes ?? jpegData(exp.image) {
                        try expData.write(to: bracketURL, options: .atomic)
                        savedBracketed.append((biasEV: exp.biasEV, url: bracketURL, relativePath: bracketRel))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    let isCurrent = self.isCurrentCaptureTransaction(transaction)
                    self.captureTransactionCoordinator.finishTransaction(id: transaction.id)
                    guard isCurrent else {
                        ScanLog.shared.write("ignoring obsolete multi-exposure save failure id=\(transaction.id.uuidString.prefix(8))")
                        return
                    }
                    self.isProcessing = false
                    self.status("SAVE FAILED: \(error.localizedDescription)")
                    self.preview?.captureFlash(color: .systemRed)
                    NSSound.beep()
                    self.checkPendingCameraSwitchAfterCapture()
                }
                return
            }

            DispatchQueue.main.async { [savedBracketed, qualityNotes] in
                let isCurrent = self.isCurrentCaptureTransaction(transaction)
                self.captureTransactionCoordinator.finishTransaction(id: transaction.id)
                guard isCurrent else {
                    ScanLog.shared.write("ignoring obsolete multi-exposure save completion id=\(transaction.id.uuidString.prefix(8)) gen=\(transaction.sessionGeneration) currentGen=\(self.cameraSessionGeneration)")
                    return
                }

                let captureLatencyMs = (Date().timeIntervalSince1970 - transaction.requestedAt) * 1000.0
                self.diagnostics.totalCaptures += 1
                self.diagnostics.totalCaptureTimeMs += captureLatencyMs

                var record = emptyBondRecord(id: id, capturedAt: capturedAt)
                record.photo = primaryProcessedRel
                record.sourcePhoto = primaryOriginalRel
                let bracketedPaths = savedBracketed.map(\.relativePath)
                record.associatedPhotos = bracketedPaths.isEmpty ? nil : bracketedPaths
                if !qualityNotes.isEmpty {
                    record.notes = "Quality: \(qualityNotes.joined(separator: ", "))"
                }
                let countStr = "Multi-Exposure (\(transaction.capturedExposures.count) captures)"
                record.notes = record.notes.isEmpty ? countStr : "\(record.notes) • \(countStr)"

                let previous = self.records
                self.records.append(record)
                do {
                    try saveRecordLive(record, allRecords: self.records, sortOrder: self.records.count - 1)
                } catch {
                    self.isProcessing = false
                    self.records = previous
                    self.status("DATABASE SAVE FAILED: \(error.localizedDescription). Photos preserved.")
                    self.preview?.captureFlash(color: .systemRed)
                    NSSound.beep()
                    self.checkPendingCameraSwitchAfterCapture()
                    return
                }

                self.updateCount()
                self.preview?.captureFlash(color: .systemBlue)
                NSSound(named: NSSound.Name("Glass"))?.play()
                self.isProcessing = false
                self.lockedAfterCapture = true
                self.awaitingSerialFromCapture = true
                self.emptyFrames = 0

                let waiting = self.ocrPending.count + (self.ocrBusy ? 1 : 0)
                self.diagnostics.highWaterQueueDepth = max(self.diagnostics.highWaterQueueDepth, waiting + 1)
                self.status("Smart Exposure captured (\(transaction.capturedExposures.count) photos)! Reading in background…")
                self.lastLabel?.stringValue = "Last: multi-exposure saved, OCR pending…"

                let focus = self.shouldFocusIssueDate()
                let recent = recentScanIssueDates(before: ISO8601DateFormatter().string(from: Date()), among: self.records)
                let job = OCRJobContext(
                    id: id,
                    originalURL: primaryOriginalURL,
                    automatic: transaction.automatic,
                    focusIssueDate: focus,
                    recentIssueDates: recent,
                    captureRequestedAt: transaction.requestedAt,
                    enqueuedAt: Date().timeIntervalSince1970,
                    bracketedExposures: savedBracketed
                )
                self.ocrPending.append(job)
                self.pumpOCR()
                self.checkPendingCameraSwitchAfterCapture()
            }
        }
    }

    func shouldFocusIssueDate() -> Bool {
        // When the bond still in view is only missing a confident issue date,
        // auto-retry zooms the date box (more crops, higher upscale, more variants).
        if let aid = autoFillRecordId, let existing = records.first(where: { $0.id == aid }) {
            return requiredFieldsMissing(existing).contains("issue date")
        }
        return false
    }

    func applySequenceFlag(_ record: inout BondRecord) {
        // Sequence disagreement is surfaced as date_check=uncertain in the CSV.
        // It must not force REVIEW now that a valid serial and face value are enough for green.
        applyRequiredStatus(&record)
    }

    func finishCapture(image: CGImage, jpegBytes: Data?, automatic: Bool, requestedAt: TimeInterval, quality: ImageQualityReport? = nil) {
        commitOriginalAndEnqueue(image: image, jpegBytes: jpegBytes, automatic: automatic, requestedAt: requestedAt, quality: quality)
    }

    func commitOriginalAndEnqueue(image: CGImage, jpegBytes: Data?, automatic: Bool = false, requestedAt: TimeInterval = Date().timeIntervalSince1970, quality measured: ImageQualityReport? = nil) {
        let id = UUID().uuidString
        let capturedAt = ISO8601DateFormatter().string(from: Date())
        let filename = "\(capturedAt.replacingOccurrences(of: ":", with: "-"))_\(id.prefix(8)).jpg"
        let originalRel = "photos/original_" + filename
        let processedRel = "photos/" + filename
        let originalURL = outputRoot.appendingPathComponent(originalRel)
        let processedURL = outputRoot.appendingPathComponent(processedRel)
        let width = image.width
        let height = image.height
        saveQueue.async { [weak self] in
            guard let self = self else { return }

            let quality = measured ?? evaluateImageQuality(image)
            var qualityNotes: [String] = []
            if quality.isBlurry {
                qualityNotes.append("blurry (sharpness: \(String(format: "%.3f", quality.sharpnessScore)))")
            }
            if quality.isUnderExposed {
                qualityNotes.append("underexposed (mean: \(String(format: "%.2f", quality.meanLuminance)))")
            }
            if quality.isOverExposed {
                qualityNotes.append("overexposed (mean: \(String(format: "%.2f", quality.meanLuminance)))")
            }

            guard let data = jpegBytes ?? jpegData(image) else {
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.status("SAVE FAILED: could not encode the photograph.")
                    self.preview?.captureFlash(color: .systemRed)
                    NSSound.beep()
                    ScanLog.shared.write("original photograph encode failed")
                }
                return
            }
            do {
                try FileManager.default.createDirectory(at: photosRoot, withIntermediateDirectories: true)
                try data.write(to: originalURL, options: .atomic)
                try data.write(to: processedURL, options: .atomic)
            } catch {
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.status("SAVE FAILED: \(error.localizedDescription)")
                    self.preview?.captureFlash(color: .systemRed)
                    NSSound.beep()
                    ScanLog.shared.write("original photograph save failed")
                }
                return
            }
            DispatchQueue.main.async { [qualityNotes] in
                let captureLatencyMs = (Date().timeIntervalSince1970 - requestedAt) * 1000.0
                self.diagnostics.totalCaptures += 1
                self.diagnostics.totalCaptureTimeMs += captureLatencyMs

                var record = emptyBondRecord(id: id, capturedAt: capturedAt)
                record.photo = processedRel
                record.sourcePhoto = originalRel
                if !qualityNotes.isEmpty {
                    record.notes = "Quality: \(qualityNotes.joined(separator: ", "))"
                }
                let previous = self.records
                self.records.append(record)
                do { try saveRecordLive(record, allRecords: self.records, sortOrder: self.records.count - 1) }
                catch {
                    self.isProcessing = false
                    self.records = previous
                    self.status("DATABASE SAVE FAILED: \(error.localizedDescription). Photo preserved on disk.")
                    self.preview?.captureFlash(color: .systemRed)
                    NSSound.beep()
                    ScanLog.shared.write("original photograph record write failed; photo file preserved on disk")
                    return
                }
                self.updateCount()
                self.preview?.captureFlash(color: .systemBlue)
                NSSound(named: NSSound.Name("Glass"))?.play()
                self.isProcessing = false
                self.lockedAfterCapture = true
                self.awaitingSerialFromCapture = true
                self.emptyFrames = 0
                let waiting = self.ocrPending.count + (self.ocrBusy ? 1 : 0)
                self.diagnostics.highWaterQueueDepth = max(self.diagnostics.highWaterQueueDepth, waiting + 1)
                if waiting == 0 {
                    self.status("Captured (\(width)×\(height))! Slide next bond in — reading in background…")
                } else {
                    self.status("Captured (\(width)×\(height))! Slide next bond in (\(waiting) in OCR queue).")
                }
                self.lastLabel?.stringValue = "Last: photograph saved, OCR pending…"
                ScanLog.shared.write("original saved status=PROCESSING frame=\(width)x\(height) bytes=\(data.count) total=\(self.records.count) capture_latency_ms=\(String(format: "%.1f", captureLatencyMs)) ocr_queue=\(waiting + 1) hwm=\(self.diagnostics.highWaterQueueDepth) sharpness=\(String(format: "%.3f", quality.sharpnessScore)) lum=\(String(format: "%.2f", quality.meanLuminance))")
                self.enqueueOCR(id: id, originalURL: originalURL, automatic: automatic, requestedAt: requestedAt)
            }
        }
    }
}
