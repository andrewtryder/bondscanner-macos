import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import QuartzCore

extension BondScannerApp {
    func requestCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: startCamera()
        case .notDetermined:
            Task { [weak self] in
                if await AVCaptureDevice.requestAccess(for: .video) {
                    self?.startCamera()
                } else {
                    self?.status("Camera permission denied. Use Import photos or enable access in System Settings.")
                }
            }
        default:
            status("Camera permission denied. Enable Bond Scanner in System Settings → Privacy & Security → Camera.")
        }
    }

    func cancelInFlightCaptures(reason: String) {
        if let cancelled = captureTransactionCoordinator.cancelActiveTransaction() {
            ScanLog.shared.write("cancelled active capture transaction=\(cancelled.id.uuidString.prefix(8)) reason=\(reason)")
        }
        let pending = photoRequests
        photoRequests.removeAll()
        for (_, req) in pending {
            req.completion?(.failure(ExposureBracketError.captureCancelled))
        }
        isProcessing = false
    }

    func startCamera() {
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            center.addObserver(self, selector: #selector(devicesChanged), name: name, object: nil)
        }
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            center.addObserver(self, selector: #selector(powerChanged), name: name, object: nil)
        }
        refreshDevices()
    }

    @objc nonisolated private func powerChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            cameraController.update(fast: fastScanEnabled)
        }
    }

    @objc nonisolated private func devicesChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refreshDevices() }
    }

    private func refreshDevices() {
        discoveryTask?.cancel()
        discoveryTask = Task { [weak self] in
            let descriptors = await discoverWebcams()
            guard let self, !Task.isCancelled else { return }
            connectedDeviceDescriptors = descriptors
            if let active = captureDevice, !descriptors.contains(where: { $0.id == active.uniqueID && $0.isConnected }) {
                cameraSessionGeneration &+= 1
                cancelInFlightCaptures(reason: "active camera disconnected")
                clearCamera()
            }
            let choice = WebcamResolver.resolveActiveCamera(selection: webcamPreferences.loadSelection(), available: descriptors)
            if let best = choice.selected {
                switchCamera(to: best)
            } else {
                cameraSessionGeneration &+= 1
                clearCamera()
                cameraController.stop()
                status("No camera available. Connect a camera or import photos.")
            }
            refreshCameraMenu()
            refreshSettingsCamera()
        }
    }

    private func clearCamera() {
        captureDevice = nil
        latestImage = nil
        latestQuality = nil
        huntTask?.cancel()
        activeHuntToken = nil
        pendingReconnectionDeviceID = nil
        photoCaptureSupported = false
        currentExposureCapabilities = .inspect(device: nil)
        isCameraSwitching = false
        focusInfo = "Focus: no camera available"
        focusLabel?.stringValue = focusInfo
    }

    func switchCamera(to descriptor: WebcamDescriptor, isExplicit: Bool = false) {
        if isExplicit {
            webcamPreferences.saveSelection(.explicit(uniqueID: descriptor.id))
        }

        if captureDevice?.uniqueID == descriptor.id, !isCameraSwitching {
            refreshCameraMenu()
            refreshSettingsCamera()
            return
        }

        // If a capture transaction is running, defer switch until capture transaction completes
        if captureTransactionCoordinator.isBusy || isProcessing {
            pendingReconnectionDeviceID = descriptor.id
            ScanLog.shared.write("camera switch to '\(descriptor.localizedName)' deferred: capture in progress")
            return
        }

        isCameraSwitching = true
        cameraSessionGeneration &+= 1
        let generation = cameraSessionGeneration
        cancelInFlightCaptures(reason: "switching to \(descriptor.localizedName)")

        latestImage = nil
        latestQuality = nil
        huntTask?.cancel()
        activeHuntToken = nil
        cameraController.start(descriptor, generation: generation)
    }

    func checkPendingCameraSwitchAfterCapture() {
        guard let id = pendingReconnectionDeviceID else { return }
        pendingReconnectionDeviceID = nil
        if let target = connectedDeviceDescriptors.first(where: { $0.id == id }) {
            switchCamera(to: target)
        }
    }

    func handleCameraEvent(_ event: CameraSessionController.Event) {
        switch event {
        case let .ready(generation, camera, capabilities, supportsPhoto, info):
            guard generation == cameraSessionGeneration else { return }
            captureDevice = camera
            currentExposureCapabilities = capabilities
            photoCaptureSupported = supportsPhoto
            focusInfo = info
            focusLabel?.stringValue = info
            isCameraSwitching = false
            status("Camera: \(camera.localizedName). Finding bond outline or printed text…")
            refreshCameraMenu()
            refreshSettingsCamera()
        case let .failed(generation, message):
            guard generation == cameraSessionGeneration else { return }
            clearCamera()
            cameraController.stop()
            status("Camera error: \(message)")
            refreshCameraMenu()
            refreshSettingsCamera()
        case let .focus(generation, message, locked):
            guard generation == cameraSessionGeneration else { return }
            if locked {
                focusInfo = message
                focusLabel?.stringValue = message
            } else {
                status(message)
            }
        case let .frame(generation, image, rect, contrast, quality):
            guard generation == cameraSessionGeneration, !isCameraSwitching else { return }
            latestImage = image
            latestQuality = rect == nil ? quality : nil
            if let contrast {
                preview?.reflectAutoContrast(contrast: contrast.contrast, brightness: contrast.brightness)
            }
            if automatic {
                handleRectangle(rect, frame: image, quality: quality)
            } else {
                preview?.sourceSize = CGSize(width: image.width, height: image.height)
                preview?.showDetected(rect)
            }
        case let .photo(id, size, data, image, error, quality):
            handlePhotoCaptureCallback(uniqueID: id, dimensions: size, jpegData: data, cgImage: image, error: error, quality: quality)
        }
    }

    /// Processes a photo output callback on the main thread, rejecting untracked, cancelled, or superseded requests.
    func handlePhotoCaptureCallback(
        uniqueID: Int64,
        dimensions: CMVideoDimensions,
        jpegData jpeg: Data?,
        cgImage cg: CGImage?,
        error failure: Error?,
        quality measured: ImageQualityReport? = nil
    ) {
        guard let requestInfo = photoRequests.removeValue(forKey: uniqueID) else {
            ScanLog.shared.write("ignoring untracked or stale photo callback id=\(uniqueID)")
            return
        }

        let generationMatches = requestInfo.sessionGeneration == cameraSessionGeneration
        let deviceMatches = requestInfo.deviceUniqueID == nil || requestInfo.deviceUniqueID == captureDevice?.uniqueID
        let transactionActive = captureTransactionCoordinator.isTransactionActive(id: requestInfo.transactionId)

        guard generationMatches, deviceMatches, transactionActive else {
            ScanLog.shared.write("ignoring stale photo callback for cancelled or superseded transaction=\(requestInfo.transactionId.uuidString.prefix(8))")
            requestInfo.completion?(.failure(ExposureBracketError.captureCancelled))
            return
        }

        let automatic = requestInfo.automatic
        let requestedAt = requestInfo.requestedAt
        let biasEV = requestInfo.biasEV

        if let completion = requestInfo.completion {
            if let failure = failure {
                completion(.failure(failure))
                return
            }
            guard let image = cg ?? jpeg.flatMap({ cgImageFromData($0) }) else {
                completion(.failure(NSError(domain: "Camera", code: 4, userInfo: [NSLocalizedDescriptionKey: "Photograph could not be decoded"])))
                return
            }
            let quality = measured ?? evaluateImageQuality(image)
            let exp = CapturedExposure(
                biasEV: biasEV,
                image: image,
                jpegBytes: jpeg,
                capturedAt: Date().timeIntervalSince1970,
                meanLuminance: quality.meanLuminance,
                sharpnessScore: quality.sharpnessScore,
                isBaseline: biasEV == 0.0
            )
            completion(.success(exp))
            return
        }

        captureTransactionCoordinator.finishTransaction(id: requestInfo.transactionId)

        if failure != nil {
            ScanLog.shared.write("photo output failed; falling back to video frame")
            if let frame = latestImage {
                finishCapture(image: frame, jpegBytes: nil, automatic: automatic, requestedAt: requestedAt)
                checkPendingCameraSwitchAfterCapture()
            } else {
                if automatic {
                    isProcessing = false
                } else {
                    status("Photograph capture failed and no video frame is available.")
                    preview?.captureFlash(color: .systemRed)
                    NSSound.beep()
                }
                checkPendingCameraSwitchAfterCapture()
            }
            return
        }
        ScanLog.shared.write("photo output captured \(dimensions.width)x\(dimensions.height)")
        let image = cg ?? jpeg.flatMap { cgImageFromData($0) }
        guard let image = image else {
            if let frame = latestImage {
                finishCapture(image: frame, jpegBytes: nil, automatic: automatic, requestedAt: requestedAt)
                checkPendingCameraSwitchAfterCapture()
            } else {
                if automatic {
                    isProcessing = false
                } else {
                    status("Photograph could not be decoded.")
                    preview?.captureFlash(color: .systemRed)
                }
                checkPendingCameraSwitchAfterCapture()
            }
            return
        }
        finishCapture(image: image, jpegBytes: jpeg, automatic: automatic, requestedAt: requestedAt, quality: measured)
        checkPendingCameraSwitchAfterCapture()
    }

    // MARK: - Camera Menu & Settings Controls

    func refreshCameraMenu() {
        guard let cameraMenu = cameraSubmenu else { return }
        cameraMenu.removeAllItems()

        // 1. Select Webcam submenu
        let selectItem = NSMenuItem(title: "Select Webcam…", action: nil, keyEquivalent: "")
        let selectMenu = NSMenu(title: "Select Webcam")

        let autoItem = NSMenuItem(
            title: "Automatic — Prefer USB Webcam (Recommended)",
            action: #selector(selectAutomaticWebcam),
            keyEquivalent: ""
        )
        autoItem.target = self
        let currentSelection = webcamPreferences.loadSelection()
        autoItem.state = (currentSelection == .automaticPreferUSB) ? .on : .off
        selectMenu.addItem(autoItem)
        selectMenu.addItem(NSMenuItem.separator())

        if connectedDeviceDescriptors.isEmpty {
            let noneItem = NSMenuItem(title: "No Cameras Connected", action: nil, keyEquivalent: "")
            noneItem.isEnabled = false
            selectMenu.addItem(noneItem)
        } else {
            for descriptor in connectedDeviceDescriptors {
                let item = NSMenuItem(
                    title: descriptor.displayNameWithCategory,
                    action: #selector(selectExplicitWebcam(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = descriptor
                let isCurrent = (captureDevice?.uniqueID == descriptor.id)
                item.state = isCurrent ? .on : .off
                selectMenu.addItem(item)
            }
        }
        selectItem.submenu = selectMenu
        cameraMenu.addItem(selectItem)

        // 2. Smart Exposure Capture submenu
        let exposureItem = NSMenuItem(title: "Smart Exposure Capture", action: nil, keyEquivalent: "")
        let exposureMenu = NSMenu(title: "Smart Exposure Capture")

        let currentMode = smartExposurePreferences.loadMode()
        let autoExpItem = NSMenuItem(
            title: "Automatic — Multi-Exposure when supported",
            action: #selector(selectSmartExposureModeAuto),
            keyEquivalent: ""
        )
        autoExpItem.target = self
        autoExpItem.state = (currentMode == .automatic) ? .on : .off
        exposureMenu.addItem(autoExpItem)

        let offExpItem = NSMenuItem(
            title: "Off — Single-Photo Capture",
            action: #selector(selectSmartExposureModeOff),
            keyEquivalent: ""
        )
        offExpItem.target = self
        offExpItem.state = (currentMode == .off) ? .on : .off
        exposureMenu.addItem(offExpItem)

        exposureMenu.addItem(NSMenuItem.separator())

        let infoItem = NSMenuItem(
            title: currentExposureCapabilities.statusDescription,
            action: nil,
            keyEquivalent: ""
        )
        infoItem.isEnabled = false
        exposureMenu.addItem(infoItem)

        exposureItem.submenu = exposureMenu
        cameraMenu.addItem(exposureItem)

        cameraMenu.addItem(NSMenuItem.separator())

        // 3. Request Refocus
        let refocus = NSMenuItem(title: "Request Refocus", action: #selector(refocusCamera), keyEquivalent: "r")
        refocus.target = self
        cameraMenu.addItem(refocus)

        // 4. Hardware Diagnostics
        let diagItem = NSMenuItem(title: "Hardware Diagnostics…", action: #selector(showHardwareDiagnostics), keyEquivalent: "d")
        diagItem.keyEquivalentModifierMask = [.command, .control]
        diagItem.target = self
        cameraMenu.addItem(diagItem)
    }

    @objc func selectAutomaticWebcam() {
        webcamPreferences.saveSelection(.automaticPreferUSB)
        let selection = webcamPreferences.loadSelection()
        let resolution = WebcamResolver.resolveActiveCamera(selection: selection, available: connectedDeviceDescriptors)
        if let best = resolution.selected {
            switchCamera(to: best, isExplicit: false)
        }
        refreshCameraMenu()
        refreshSettingsCamera()
    }

    @objc func selectExplicitWebcam(_ sender: NSMenuItem) {
        guard let descriptor = sender.representedObject as? WebcamDescriptor else { return }
        switchCamera(to: descriptor, isExplicit: true)
        refreshCameraMenu()
        refreshSettingsCamera()
    }

    @objc func selectSmartExposureModeAuto() {
        smartExposurePreferences.saveMode(.automatic)
        refreshCameraMenu()
        refreshSettingsCamera()
        status("Smart Exposure set to Automatic. Multi-exposure will be used when supported by hardware.")
    }

    @objc func selectSmartExposureModeOff() {
        smartExposurePreferences.saveMode(.off)
        refreshCameraMenu()
        refreshSettingsCamera()
        status("Smart Exposure turned Off. Standard single-photo capture will be used.")
    }

    @objc func showHardwareDiagnostics() {
        let activeName = captureDevice?.localizedName ?? "None"
        let activeCategory = captureDevice.map { WebcamResolver.categorize(device: $0).rawValue } ?? "None"
        let transportStr = captureDevice.map { d -> String in
            let t = d.transportType
            let bytes = [UInt8((t >> 24) & 0xFF), UInt8((t >> 16) & 0xFF), UInt8((t >> 8) & 0xFF), UInt8(t & 0xFF)]
            return String(bytes: bytes, encoding: .ascii) ?? String(t)
        } ?? "None"
        let modelStr = captureDevice?.modelID ?? "None"
        let dims = captureDevice.map { CMVideoFormatDescriptionGetDimensions($0.activeFormat.formatDescription) }
        let dimsStr = dims.map { "\($0.width)x\($0.height)" } ?? "None"
        let subStr = captureDevice.map { fourCharCodeString(CMFormatDescriptionGetMediaSubType($0.activeFormat.formatDescription)) } ?? "None"
        let maxPhotoStr = captureDevice.flatMap { largestSupportedPhotoDimensions(for: $0.activeFormat) }.map { "\($0.width)x\($0.height)" } ?? "N/A"

        var expModes: [String] = []
        if let camera = captureDevice {
            if camera.isExposureModeSupported(.continuousAutoExposure) {
                expModes.append("continuousAutoExposure")
            }
            if camera.isExposureModeSupported(.autoExpose) {
                expModes.append("autoExpose")
            }
            if camera.isExposureModeSupported(.locked) {
                expModes.append("locked")
            }
            if camera.isExposureModeSupported(.custom) {
                expModes.append("custom")
            }
        }

        var focusModes: [String] = []
        if let camera = captureDevice {
            if camera.isFocusModeSupported(.continuousAutoFocus) {
                focusModes.append("continuousAutoFocus")
            }
            if camera.isFocusModeSupported(.autoFocus) {
                focusModes.append("autoFocus")
            }
            if camera.isFocusModeSupported(.locked) {
                focusModes.append("locked")
            }
        }

        var wbModes: [String] = []
        if let camera = captureDevice {
            if camera.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                wbModes.append("continuousAutoWhiteBalance")
            }
            if camera.isWhiteBalanceModeSupported(.autoWhiteBalance) {
                wbModes.append("autoWhiteBalance")
            }
            if camera.isWhiteBalanceModeSupported(.locked) {
                wbModes.append("locked")
            }
        }

        let summary = connectedDeviceDescriptors.map { "\($0.displayNameWithCategory) (id: \($0.id.prefix(12))...)" }

        let report = HardwareDiagnosticReport(
            activeDeviceName: activeName,
            activeDeviceCategory: activeCategory,
            activeDeviceTransport: transportStr,
            activeDeviceModelID: modelStr,
            activeFormatDimensions: dimsStr,
            activeFormatSubtype: subStr,
            isPhotoOutputSupported: photoCaptureSupported,
            maxPhotoDimensions: maxPhotoStr,
            supportedExposureModes: expModes,
            supportedFocusModes: focusModes,
            supportedWhiteBalanceModes: wbModes,
            hardwareExposureAdjustmentSupported: currentExposureCapabilities.supportsHardwareAdjustment,
            minExposureBias: currentExposureCapabilities.minBias,
            maxExposureBias: currentExposureCapabilities.maxBias,
            smartExposureMode: smartExposurePreferences.loadMode().rawValue,
            totalConnectedCameras: connectedDeviceDescriptors.count,
            connectedCamerasSummary: summary,
            totalCaptures: diagnostics.totalCaptures,
            averageCaptureLatencyMs: diagnostics.averageCaptureLatencyMs,
            averageOCRLatencyMs: diagnostics.averageOCRLatencyMs
        )

        ScanLog.shared.write("Hardware diagnostics requested:\n\(report.formattedText)")

        let alert = NSAlert()
        alert.messageText = "Hardware Diagnostics"
        alert.informativeText = report.formattedText
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Copy Report")
        let response = alert.runModal()
        if response == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report.formattedText, forType: .string)
        }
    }
}
