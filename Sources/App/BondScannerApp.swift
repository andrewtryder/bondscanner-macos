import AppKit
import AudioToolbox
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import QuartzCore
import UniformTypeIdentifiers
import Vision
#if canImport(FoundationModels)
    import FoundationModels
#endif

enum CollectionStartupCancelled: Error {
    case cancelled
}

@MainActor
final class BondScannerApp: NSObject, NSApplicationDelegate {
    /// Explicit hosted-test guard. This is evaluated before any production path,
    /// including database initialization, logging, exports, and camera setup.
    let isTestMode = ProcessInfo.processInfo.environment["BONDSCANNER_TEST_MODE"] == "1"
    var window: NSWindow?
    var preview: PreviewView?
    var statusLabel: NSTextField?
    var capturedChip: StatChipView?
    var verifiedChip: StatChipView?
    var reviewChip: StatChipView?
    var duplicateChip: StatChipView?
    var readingChip: StatChipView?
    var lastLabel: NSTextField?
    var autoButton: NSButton?
    var fastButton: NSButton?
    var bondsDrawer: BondsDrawerView?
    var drawerWidthConstraint: NSLayoutConstraint?
    var drawerVisible = true
    static let drawerWidth: CGFloat = 500
    var reviewWindowController: ReviewWindowController?
    var didStartCollection = false
    var collectionLockFD: Int32 = -1
    var settingsWindow: NSWindow?
    var settingsLocationLabel: NSTextField?
    var focusLabel: NSTextField?
    var focusInfo = "Focus: awaiting camera"
    var captureDevice: AVCaptureDevice?
    var currentExposureCapabilities: CameraHardwareExposureCapabilities = .inspect(device: nil)
    var webcamPreferences = WebcamPreferences()
    var smartExposurePreferences = SmartExposurePreferences()
    var captureTransactionCoordinator = CaptureTransactionCoordinator()
    var exposureBracketController = ExposureBracketController()
    var cameraSessionGeneration: UInt64 = 0
    var pendingReconnectionDeviceID: String?
    var stabilizationStartTime: TimeInterval = 0
    var priorFrameLuminance: Float = 0
    var isCameraSwitching = false
    var connectedDeviceDescriptors: [WebcamDescriptor] = []
    var cameraSubmenu: NSMenu?
    var settingsCameraPopUp: NSPopUpButton?
    var settingsSmartExposurePopUp: NSPopUpButton?
    var settingsCameraStatusLabel: NSTextField?
    var nextAutoAllowedAt: TimeInterval = 0
    var lastHuntAt: TimeInterval = 0
    var huntRunning = false
    var huntHits = 0
    var noBondChecks = 0
    var lastDiagnosticAt: TimeInterval = 0
    lazy var cameraController = CameraSessionController { [weak self] event in
        self?.handleCameraEvent(event)
    }

    var discoveryTask: Task<Void, Never>?
    var photoCaptureSupported = false
    var latestImage: CGImage?
    var records: [BondRecord] = []
    var isProcessing = false
    var automatic = true
    var fastScanEnabled = true
    var lockedAfterCapture = false
    var textHuntInterval: TimeInterval {
        fastScanEnabled ? 0.75 : 1.40
    }

    var requiredHuntHits: Int {
        fastScanEnabled ? 1 : 2
    }

    var emptyRearmFramesThreshold: Int {
        fastScanEnabled ? 3 : 6
    }

    var retryCooldownInterval: TimeInterval {
        fastScanEnabled ? 0.45 : 1.20
    }

    var rejectCooldownInterval: TimeInterval {
        fastScanEnabled ? 1.20 : 3.00
    }

    /// Normalized serial of the most recently captured bond. Never logged.
    var lastCapturedSerial = ""
    /// True after a photograph is saved and before OCR has reported its serial.
    var awaitingSerialFromCapture = false
    var autoFillRecordId: String?
    var autoFillAttempts = 0
    let autoFillMaxAttempts = 4
    var autoFillRect: CGRect?
    var autoFillGoneFrames = 0
    var emptyFrames = 0
    var priorRect: CGRect?
    var stableFrames = 0
    var keyMonitor: Any?
    var ocrService: any PhotoRecognizing = PhotoRecognizer()
    var ocrTask: Task<Void, Never>?
    var activeOCRID: String?
    var huntTask: Task<Void, Never>?
    let saveQueue = DispatchQueue(label: "bondscanner.save", qos: .userInitiated)
    struct PhotoRequestInfo {
        let transactionId: UUID
        let sessionGeneration: UInt64
        let deviceUniqueID: String?
        let automatic: Bool
        let requestedAt: TimeInterval
        var biasEV: Float = 0.0
        var completion: ((Result<CapturedExposure, Error>) -> Void)?
    }

    var photoRequests: [Int64: PhotoRequestInfo] = [:]

    var ocrPending: [OCRJobContext] = []
    var ocrBusy = false

    struct PerformanceDiagnostics {
        var totalCaptures: Int = 0
        var totalOCRCompleted: Int = 0
        var totalCaptureTimeMs: Double = 0
        var totalProcessingTimeMs: Double = 0
        var highWaterQueueDepth: Int = 0
        var sessionStartTime: TimeInterval = Date().timeIntervalSince1970

        var averageCaptureLatencyMs: Double {
            totalCaptures > 0 ? totalCaptureTimeMs / Double(totalCaptures) : 0
        }

        var averageOCRLatencyMs: Double {
            totalOCRCompleted > 0 ? totalProcessingTimeMs / Double(totalOCRCompleted) : 0
        }

        var throughputBondsPerMinute: Double {
            let minutes = max(0.05, (Date().timeIntervalSince1970 - sessionStartTime) / 60.0)
            return Double(totalOCRCompleted) / minutes
        }
    }

    var diagnostics = PerformanceDiagnostics()

    var activeHuntToken: UUID?
    var activeHuntTimestamp: TimeInterval = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        if isTestMode || NSClassFromString("XCTestCase") != nil {
            return
        }
        if let bundleID = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier })
        {
            showStartupError("Another Bond Scanner instance is already running. Quit it before opening or switching collections.")
            return
        }
        do {
            try prepareCollectionLocation()
        } catch is CollectionStartupCancelled {
            NSApp.terminate(nil)
            return
        } catch {
            showStartupError("The collection location could not be opened. No other collection was selected.\n\n\(error.localizedDescription)")
            return
        }
        do {
            let databaseAlreadyExists = FileManager.default.fileExists(atPath: databaseURL.path)
            if !databaseAlreadyExists {
                try CollectionValidator.validateFirstLaunch(root: outputRoot)
            }
            try FileManager.default.createDirectory(at: photosRoot, withIntermediateDirectories: true)
            let db = try DatabaseManager.initializeShared(url: databaseURL)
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
            }
            if let latest = records.max(by: { $0.capturedAt < $1.capturedAt }) {
                let serial = normalizeSerial(latest.serial)
                if !serial.isEmpty {
                    lastCapturedSerial = serial
                }
            }
            try writeRecords(records)
            if ProcessInfo.processInfo.environment["BONDSCANNER_OUTPUT_ROOT"] == nil {
                let preferences = CollectionLocationPreferences()
                var state = try preferences.load()
                if state.activePath == nil {
                    state.activePath = outputRoot.standardizedFileURL.path
                    try preferences.save(state)
                }
            }
            didStartCollection = true
        } catch let err as DatabaseError {
            switch err {
            case let .databaseCorrupted(detail):
                showCorruptionErrorWithRecoveryOption(detail: detail)
                return
            case let .databaseLocked(detail):
                showStartupError("Database is locked by another process: \(detail).\nPlease close any other running instances.")
                return
            case let .permissionDenied(detail):
                showStartupError("Cannot access database due to permissions: \(detail).\nPlease check permissions for \(outputRoot.path).")
                return
            default:
                showStartupError("Database error: \(err.localizedDescription)")
                return
            }
        } catch {
            showStartupError("Could not open \(outputRoot.path): \(error.localizedDescription)")
            return
        }
        setupMenu()
        makeWindow()
        ScanLog.shared.write("app launch: version=2.1 records=\(records.count) no OCR text or identifiers logged")
        updateCount()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 49, let window = self?.window, event.window === window,
               !(window.firstResponder is NSTextView), !(window.firstResponder is NSButton) {
                self?.scanNow(); return nil
            } // Space
            return event
        }
        // A development-only override permits UI validation with synthetic data
        // without starting a camera or capturing real photographs.
        if ProcessInfo.processInfo.environment["BONDSCANNER_DISABLE_CAMERA"] != "1" {
            requestCameraAccess()
        }
        for record in records where record.status == "PROCESSING" {
            let url = outputRoot.appendingPathComponent(record.sourcePhoto)
            if FileManager.default.fileExists(atPath: url.path) {
                ScanLog.shared.write("resuming OCR for a photograph saved before the last quit")
                enqueueOCR(id: record.id, originalURL: url, automatic: false, associatedPhotos: record.associatedPhotos)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        defer {
            if collectionLockFD >= 0 {
                close(collectionLockFD)
                collectionLockFD = -1
            }
        }
        if isTestMode || NSClassFromString("XCTestCase") != nil || !didStartCollection {
            return
        }
        ScanLog.shared.write("app quit")
        flushAutomaticExports(records: records)
        huntTask?.cancel()
        ocrPending.removeAll()
        ocrTask?.cancel()
        discoveryTask?.cancel()
        cameraController.stop()
        if let keyMonitor = keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    @objc func refocusCamera() {
        guard let camera = captureDevice else { status("No webcam available to refocus."); return }
        let supportsSingle = camera.isFocusModeSupported(.autoFocus)
        let supportsContinuous = camera.isFocusModeSupported(.continuousAutoFocus)
        guard supportsSingle || supportsContinuous else {
            ScanLog.shared.write("refocus requested but webcam exposes no software-controlled focus")
            status("Webcam provides no macOS focus control. Adjust distance or use vendor controls.")
            return
        }
        do {
            try camera.lockForConfiguration()
            if camera.isFocusPointOfInterestSupported {
                camera.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
            }
            if supportsSingle {
                if camera.isFocusModeSupported(.locked) {
                    camera.focusMode = .locked
                }
                camera.focusMode = .autoFocus
            } else {
                camera.focusMode = .continuousAutoFocus
            }
            camera.unlockForConfiguration()
            ScanLog.shared.write("manual refocus request sent to webcam")
            status("Requested camera refocus at center. Hold the bond still.")
        } catch {
            ScanLog.shared.write("refocus camera configuration failed")
            status("Could not request focus from the webcam.")
        }
    }

    func setAutoContrast(enabled: Bool) {
        EnhancementController.shared.update { $0.autoContrastEnabled = enabled }
        ScanLog.shared.write("auto contrast toggled to \(enabled)")
        if enabled {
            if let frame = latestImage {
                let autoParams = computeAutoContrastParameters(frame, region: priorRect)
                preview?.reflectAutoContrast(contrast: autoParams.contrast, brightness: autoParams.brightness)
            }
            status("Auto-Contrast enabled.")
        } else {
            status("Manual brightness/contrast override active.")
        }
    }

    func applyManualContrastBrightness(contrast: Float, brightness: Float) {
        EnhancementController.shared.update {
            $0.autoContrastEnabled = false
            $0.manualContrast = contrast
            $0.manualBrightness = brightness
        }
    }

    func applyManualFocusPosition(_ position: Float) {
        EnhancementController.shared.update { $0.manualSharpness = position }
        if let camera = captureDevice {
            var lockedHardware = false
            bondScanTry("lock camera focus") {
                if camera.isFocusModeSupported(.locked) {
                    do {
                        try camera.lockForConfiguration()
                        camera.focusMode = .locked
                        camera.unlockForConfiguration()
                        lockedHardware = true
                    } catch {
                        lockedHardware = false
                    }
                }
            }
            if lockedHardware {
                focusInfo = "Focus: locked for fixed stand (edge assist \(String(format: "%.2f", position)))"
                focusLabel?.stringValue = focusInfo
            }
        }
    }
}
