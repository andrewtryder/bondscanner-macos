import AppKit
import AudioToolbox
import AVFoundation
import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import Vision

extension BondScannerApp {
    func handleRectangle(_ rect: CGRect?, frame: CGImage) {
        preview?.sourceSize = CGSize(width: CGFloat(frame.width), height: CGFloat(frame.height))
        preview?.showDetected(rect)
        let now = Date().timeIntervalSince1970
        // During an auto-fill retry, a removed or replaced bond must end the
        // retry immediately. "Still some paper in view" is not the same bond.
        if autoFillRecordId != nil, !lockedAfterCapture {
            if let rect = rect {
                autoFillGoneFrames = 0
                if let start = autoFillRect, rectangleChangedForScene(rect, start) {
                    endAutoFill(reason: "rectangle changed")
                    stableFrames = 0
                    priorRect = rect
                } else if autoFillRect == nil {
                    autoFillRect = rect
                }
            } else {
                autoFillGoneFrames += 1
                if autoFillGoneFrames >= 2 {
                    endAutoFill(reason: "bond removed")
                    stableFrames = 0
                    priorRect = nil
                }
            }
        }
        if lockedAfterCapture {
            // The bond is still in view if a paper outline is visible — do not re-arm.
            if rect != nil {
                emptyFrames = 0
                noBondChecks = 0
            } else {
                emptyFrames += 1
                if fastScanEnabled, emptyFrames >= emptyRearmFramesThreshold, !isProcessing {
                    lockedAfterCapture = false
                    emptyFrames = 0
                    noBondChecks = 0
                    huntHits = 0
                    priorRect = nil
                    autoFillRecordId = nil
                    autoFillAttempts = 0
                    autoFillRect = nil
                    autoFillGoneFrames = 0
                    status("Ready for next bond. Slide the next bond in…")
                    ScanLog.shared.write("re-armed after bond removed (fast outline clear)")
                    return
                }
            }
            scheduleTextHunt(frame, forRearm: true, rectangleVisible: rect != nil)
            return
        }
        guard automatic, !isProcessing, now >= nextAutoAllowedAt else { return }
        if let rect = rect {
            let gate = evaluateAutomaticCaptureStabilization(frame: frame, rect: rect, now: now)
            if gate.ready {
                stableFrames = 0
                stabilizationStartTime = 0
                huntHits = 0
                ScanLog.shared.write("auto capture: stable outline (sharpness=\(String(format: "%.3f", gate.quality.sharpnessScore)) timeoutReached=\(gate.timeoutReached)); OCR starts")
                performScan(frame, automaticScan: true)
                return
            }
        } else {
            if huntHits == 0 {
                stableFrames = 0
                stabilizationStartTime = 0
            }
            priorRect = nil
        }
        if now - lastDiagnosticAt > 4 {
            ScanLog.shared.write("hunting: rectangle=\(rect != nil) stable_frames=\(stableFrames) locked=\(lockedAfterCapture)")
            lastDiagnosticAt = now
        }
        scheduleTextHunt(frame, forRearm: false, region: rect)
    }

    func evaluateAutomaticCaptureStabilization(
        frame: CGImage,
        rect: CGRect?,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> (ready: Bool, quality: ImageQualityReport, timeoutReached: Bool) {
        let maxShift: CGFloat = fastScanEnabled ? 0.025 : 0.05
        let maxScale: CGFloat = fastScanEnabled ? 0.04 : 0.075
        let quality = evaluateImageQuality(frame, region: rect)
        let minSharpness: Float = fastScanEnabled
            ? ImageQualityReport.fastScanSharpnessThreshold
            : ImageQualityReport.standardSharpnessThreshold
        let isSharp = quality.isSharp || quality.sharpnessScore >= minSharpness
        let motionDelta = abs(quality.meanLuminance - priorFrameLuminance)
        let isMotionLow = motionDelta < 0.12
        priorFrameLuminance = quality.meanLuminance
        let isAutofocusSettled = (captureDevice?.isAdjustingFocus != true)

        let isPositionStable: Bool
        if let rect = rect {
            if let prior = priorRect,
               abs(rect.midX - prior.midX) < maxShift,
               abs(rect.midY - prior.midY) < maxShift,
               abs(rect.width - prior.width) < maxScale,
               abs(rect.height - prior.height) < maxScale
            {
                isPositionStable = true
            } else {
                isPositionStable = false
            }
            priorRect = rect
        } else {
            priorRect = nil
            isPositionStable = true
        }

        if stabilizationStartTime == 0 {
            stabilizationStartTime = now
        }

        if isPositionStable, isMotionLow, isAutofocusSettled {
            stableFrames += 1
        } else {
            stableFrames = 1
        }

        let elapsedStabilizing = now - stabilizationStartTime
        let boundedTimeoutReached = elapsedStabilizing >= (fastScanEnabled ? 0.8 : 1.2) && isSharp
        let ready = (stableFrames >= 2 && isSharp) || boundedTimeoutReached
        return (ready, quality, boundedTimeoutReached)
    }

    func scheduleTextHunt(_ frame: CGImage, forRearm: Bool, rectangleVisible: Bool = false, region: CGRect? = nil) {
        let now = Date().timeIntervalSince1970
        guard !huntRunning, !isProcessing, now - lastHuntAt > textHuntInterval else { return }
        lastHuntAt = now
        huntRunning = true
        let huntToken = UUID()
        activeHuntToken = huntToken
        activeHuntTimestamp = now
        if !forRearm {
            status("Hunting for the bond: checking text and all four rotations…")
        }
        huntTask = Task { [weak self] in
            let probe = await liveProbe(frame, region: region)
            guard let self = self else { return }
            self.huntRunning = false
            guard !Task.isCancelled, self.activeHuntToken == huntToken else {
                ScanLog.shared.write("ocr hunt: superseded by newer request")
                return
            }
            let elapsed = Date().timeIntervalSince1970 - now
            if elapsed > 1.8 {
                ScanLog.shared.write("ocr hunt: rejected stale probe results elapsed=\(String(format: "%.2f", elapsed))s")
                return
            }
            let hasBond = probe.found && probe.score >= 52 && probe.lines >= 4
            // For re-arm, treat any bond signal, moderate score, or visible outline as "still present".
            // The stricter hasBond threshold previously re-armed while a Series E was still in view.
            let stillPresent = probe.found || probe.score >= 20 || rectangleVisible
            ScanLog.shared.write("ocr hunt: score=\(probe.score) lines=\(probe.lines) bond_signal=\(probe.found) accepted=\(hasBond) still_present=\(stillPresent) rearm_check=\(forRearm)")
            if forRearm {
                guard self.lockedAfterCapture else { return }
                let viewedSerial = probe.serial
                let lastSerial = self.lastCapturedSerial
                let sameAsLast = !viewedSerial.isEmpty && !lastSerial.isEmpty
                    && (serialsMatchForMerge(viewedSerial, lastSerial).exact
                        || serialsMatchForMerge(viewedSerial, lastSerial).near)
                let newBondSerial = !viewedSerial.isEmpty && !sameAsLast
                if newBondSerial, !self.awaitingSerialFromCapture, !self.isProcessing {
                    self.lockedAfterCapture = false
                    self.noBondChecks = 0
                    self.huntHits = 0
                    self.priorRect = nil
                    self.autoFillRecordId = nil
                    self.autoFillAttempts = 0
                    self.autoFillRect = nil
                    self.autoFillGoneFrames = 0
                    self.status("New bond detected — holding for focus…")
                    ScanLog.shared.write("re-armed: serial in view is not the last captured bond")
                    return
                }
                if stillPresent {
                    self.noBondChecks = 0
                } else {
                    self.noBondChecks += 1
                }
                if self.noBondChecks >= 2 {
                    self.lockedAfterCapture = false
                    self.noBondChecks = 0
                    self.huntHits = 0
                    self.priorRect = nil
                    self.autoFillRecordId = nil
                    self.autoFillAttempts = 0
                    self.autoFillRect = nil
                    self.autoFillGoneFrames = 0
                    self.status("Ready for next bond. Hunting for edges or text…")
                    ScanLog.shared.write("re-armed after two empty OCR checks")
                } else if stillPresent {
                    if newBondSerial, self.awaitingSerialFromCapture {
                        ScanLog.shared.write("re-arm deferred: waiting for captured serial")
                    } else if sameAsLast {
                        ScanLog.shared.write("re-arm deferred: same serial still in view")
                    } else {
                        ScanLog.shared.write("re-arm deferred: bond still in view")
                    }
                }
                return
            }
            self.handleAutomaticTextDetection(hasBond: hasBond, frame: frame)
        }
    }

    func handleAutomaticTextDetection(hasBond: Bool, frame: CGImage) {
        let now = Date().timeIntervalSince1970
        guard !lockedAfterCapture, !isProcessing, automatic, now >= nextAutoAllowedAt else { return }
        if hasBond {
            huntHits += 1
            if huntHits >= requiredHuntHits {
                let captureFrame = latestImage ?? frame
                let gate = evaluateAutomaticCaptureStabilization(frame: captureFrame, rect: nil, now: now)
                if gate.ready {
                    stableFrames = 0
                    stabilizationStartTime = 0
                    huntHits = 0
                    ScanLog.shared.write("auto capture: fallback OCR stabilized (sharpness=\(String(format: "%.3f", gate.quality.sharpnessScore)) timeoutReached=\(gate.timeoutReached))")
                    performScan(captureFrame, automaticScan: true)
                } else {
                    status("Bond text found — stabilizing before capture…")
                }
            } else {
                status("Bond text found (\(huntHits)/\(requiredHuntHits)). Hold steady…")
            }
        } else {
            huntHits = 0
            if priorRect == nil {
                stableFrames = 0
                stabilizationStartTime = 0
            }
            status("No readable bond yet — adjust distance/light or press Space to capture for review.")
        }
    }

    @objc func exportCSVAction() {
        let panel = NSSavePanel()
        panel.title = "Export Bonds to CSV"
        panel.nameFieldStringValue = "bonds.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self = self, response == .OK, let url = panel.url else { return }
            do {
                try exportCSV(self.records, to: url)
                ScanLog.shared.write("user exported csv count=\(self.records.count)")
                self.status("Exported \(self.records.count) bond records to \(url.lastPathComponent).")
            } catch {
                ScanLog.shared.write("csv export failed")
                self.status("CSV export failed: \(error.localizedDescription)")
            }
        }
        if let window = window {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    @objc func rearm() {
        lockedAfterCapture = false
        stableFrames = 0
        priorRect = nil
        emptyFrames = 0
        huntHits = 0
        noBondChecks = 0
        autoFillRecordId = nil
        autoFillAttempts = 0
        autoFillRect = nil
        autoFillGoneFrames = 0
        awaitingSerialFromCapture = false
        ScanLog.shared.write("manual re-arm")
        status("Ready for next bond. Hold steady inside the guide.")
    }

    @objc func undoLast() {
        guard let last = records.last else { return }
        let alert = NSAlert()
        alert.messageText = "Undo the last bond?"
        alert.informativeText = "Removes the last spreadsheet row and moves its photograph to the Trash."
        alert.addButton(withTitle: "Undo")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let remaining = records.dropLast()
        do {
            try deleteRecordLive(id: last.id, allRecords: Array(remaining))
            cancelOCR(for: last.id)
            records.removeLast()
            _ = try? safelyTrashPhotographs(for: last, existingRecords: records, database: DatabaseManager.shared, root: outputRoot)
            updateCount()
            lockedAfterCapture = false
            awaitingSerialFromCapture = false
            if let previous = records.max(by: { $0.capturedAt < $1.capturedAt }) {
                lastCapturedSerial = normalizeSerial(previous.serial)
            } else {
                lastCapturedSerial = ""
            }
            status("Undid last scan. Ready.")
        } catch {
            status("Cannot undo: \(error.localizedDescription)")
        }
    }

    @objc func importPhotos() {
        let picker = NSOpenPanel()
        picker.title = "Import test bond photos"
        picker.allowedContentTypes = [.jpeg, .png, .heic, .tiff]
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = false
        picker.begin { [weak self] response in
            guard response == .OK else { return }
            self?.importFiles(picker.urls)
        }
    }

    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        status("Importing \(urls.count) photos…")
        // Save each original immediately, then let the shared OCR queue process them.
        func next(_ index: Int) {
            guard index < urls.count else {
                self.status("Import finished. Photographs are saved; OCR continues in the background.")
                return
            }
            let url = urls[index]
            self.saveQueue.async { [weak self] in
                guard let self = self else { return }
                guard let image = cgImageFromFile(url) else {
                    DispatchQueue.main.async { next(index + 1) }
                    return
                }
                DispatchQueue.main.async {
                    self.commitOriginalAndEnqueue(image: image, jpegBytes: nil)
                    next(index + 1)
                }
            }
        }
        next(0)
    }
}
