import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

/// AVFoundation requires a serial sample-buffer queue. All mutable fields are
/// confined to cameraQueue. The preview binds the immutable session reference
/// once before startup. No sample buffer escapes the delegate call.
final class CameraSessionController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    enum Event {
        case ready(UInt64, AVCaptureDevice, CameraHardwareExposureCapabilities, Bool, String)
        case failed(UInt64, String)
        case focus(UInt64, String, locked: Bool)
        case frame(UInt64, CGImage, CGRect?, (contrast: Float, brightness: Float)?, ImageQualityReport?)
        case photo(Int64, CMVideoDimensions, Data?, CGImage?, Error?, ImageQualityReport?)
    }

    let session = AVCaptureSession()
    let cameraQueue = DispatchQueue(label: "bondscanner.camera", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let deliver: @MainActor @Sendable (Event) -> Void
    private var activeGeneration: UInt64?
    private var currentDeviceInput: AVCaptureDeviceInput?
    private var captureDevice: AVCaptureDevice?
    private var photoCaptureSupported = false
    private var policy = CapturePolicy.current
    private var fastScan = true
    private var lastAnalyzeAt: TimeInterval = 0
    private var lastVideoLogAt: TimeInterval = 0
    private var framePending = false
    private var chosenFormatWidth = 0
    private var chosenFormatHeight = 0
    private var chosenFormatSubtype = ""
    private var chosenDeviceFormat: AVCaptureDevice.Format?
    private var videoDataOutput: AVCaptureVideoDataOutput?
    private var deliveredFrameLogged = false
    private var resolutionSettled = false
    private var didReassertFormat = false
    private var didTryHigherFormat = false

    init(deliver: @escaping @MainActor @Sendable (Event) -> Void) {
        self.deliver = deliver
        super.init()
    }

    func stop() {
        cameraQueue.async {
            self.activeGeneration = nil
            self.session.stopRunning()
        }
    }

    func update(fast: Bool) {
        cameraQueue.async {
            self.fastScan = fast
            let next = CapturePolicy.current
            guard self.policy != next else { return }
            self.policy = next
            guard let camera = self.captureDevice, self.activeGeneration != nil else { return }
            do {
                try camera.lockForConfiguration()
                defer { camera.unlockForConfiguration() }
                bondScanTry("adjust frame rate") { self.applyCadence(on: camera) }
            } catch {
                ScanLog.shared.write("Power change could not adjust frame rate")
            }
        }
    }

    private func applyCadence(on camera: AVCaptureDevice) {
        let format = camera.activeFormat
        let size = formatDimensions(format)
        let target = policy.fps(width: size.width, height: size.height)
        guard let frame = preferredFrameDuration(for: format, desiredFPS: target) else { return }
        // Widen the allowed duration range first when slowing the device.
        if CMTimeCompare(frame.duration, camera.activeVideoMaxFrameDuration) > 0 {
            camera.activeVideoMaxFrameDuration = frame.duration
        }
        camera.activeVideoMinFrameDuration = frame.duration
        camera.activeVideoMaxFrameDuration = frame.duration
    }

    func focus(generation: UInt64, lockAt position: Float? = nil) {
        cameraQueue.async {
            guard self.activeGeneration == generation, let camera = self.captureDevice else { return }
            let single = camera.isFocusModeSupported(.autoFocus)
            let supported = position == nil ? single || camera.isFocusModeSupported(.continuousAutoFocus) : camera.isFocusModeSupported(.locked)
            guard supported else {
                if position == nil {
                    self.emit(.focus(generation, "Webcam provides no macOS focus control. Adjust distance or use vendor controls.", locked: false))
                }
                return
            }
            do {
                try camera.lockForConfiguration()
                defer { camera.unlockForConfiguration() }
                let applied = bondScanTry("adjust camera focus") {
                    if position != nil {
                        camera.focusMode = .locked
                    } else {
                        if camera.isFocusPointOfInterestSupported {
                            camera.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                        }
                        if single, camera.isFocusModeSupported(.locked) { camera.focusMode = .locked }
                        camera.focusMode = single ? .autoFocus : .continuousAutoFocus
                    }
                }
                if applied, let position {
                    self.emit(.focus(generation, "Focus: locked for fixed stand (edge assist \(String(format: "%.2f", position)))", locked: true))
                } else {
                    self.emit(.focus(generation, applied ? "Requested camera refocus at center. Hold the bond still." : "Could not adjust focus.", locked: false))
                }
            } catch {
                self.emit(.focus(generation, "Could not adjust focus.", locked: false))
            }
        }
    }

    func start(_ descriptor: WebcamDescriptor, generation: UInt64) {
        cameraQueue.async {
            self.activeGeneration = nil
            guard let camera = videoCaptureDevices().first(where: { $0.uniqueID == descriptor.id }) else {
                self.emit(.failed(generation, "Selected camera is unavailable."))
                return
            }
            self.configure(camera, descriptor: descriptor, generation: generation)
        }
    }

    private func configure(_ camera: AVCaptureDevice, descriptor: WebcamDescriptor, generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(cameraQueue))
        do {
            logAllCameraFormats(camera)
            let input = try AVCaptureDeviceInput(device: camera)
            session.beginConfiguration()
            let old = currentDeviceInput
            if let old {
                session.removeInput(old)
            }
            guard session.canAddInput(input) else {
                currentDeviceInput = nil
                if let old, session.canAddInput(old) {
                    currentDeviceInput = old
                    session.addInput(old)
                }
                session.commitConfiguration()
                throw NSError(domain: "Camera", code: 1, userInfo: [NSLocalizedDescriptionKey: "Camera input unavailable"])
            }
            session.addInput(input)
            currentDeviceInput = input

            if videoDataOutput == nil {
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: cameraQueue)
                guard session.canAddOutput(output) else {
                    session.commitConfiguration()
                    throw NSError(domain: "Camera", code: 2, userInfo: [NSLocalizedDescriptionKey: "Video output unavailable"])
                }
                session.addOutput(output)
                videoDataOutput = output
            }

            photoCaptureSupported = false
            if !session.outputs.contains(where: { $0 === photoOutput }) {
                if session.canAddOutput(photoOutput) {
                    session.addOutput(photoOutput)
                    photoCaptureSupported = true
                    let codecs = photoOutput.availablePhotoCodecTypes.map { $0.rawValue }.joined(separator: ",")
                    ScanLog.shared.write("photo output attached codecs=[\(codecs)]")
                } else {
                    ScanLog.shared.write("photo output not supported; stills will use the latest video frame")
                }
            } else {
                photoCaptureSupported = true
            }

            captureDevice = camera
            chosenDeviceFormat = nil
            chosenFormatWidth = 0
            chosenFormatHeight = 0
            chosenFormatSubtype = ""
            bondScanTry("reset video settings") { self.videoDataOutput?.videoSettings = [:] }
            policy = .current
            if let best = policy.preferredFormat(camera.formats) {
                let d = formatDimensions(best)
                let sub = fourCharCodeString(CMFormatDescriptionGetMediaSubType(best.formatDescription))
                ScanLog.shared.write("selecting format \(d.width)x\(d.height) subtype=\(sub) mjpeg=\(formatIsMJPEG(best))")
                if !applyDeviceFormat(best, on: camera, reason: "chosen") {
                    ScanLog.shared.write("requested camera format unavailable; falling back to 1920x1080")
                    if !apply1080Fallback(on: camera, reason: "chosen-fallback") {
                        ScanLog.shared.write("1080p fallback also failed; leaving the device default")
                    }
                }
            }

            let continuous = camera.isFocusModeSupported(.continuousAutoFocus)
            let autoFocus = camera.isFocusModeSupported(.autoFocus)
            let pointSupported = camera.isFocusPointOfInterestSupported
            let continuousExp = camera.isExposureModeSupported(.continuousAutoExposure)
            let continuousWB = camera.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance)
            do {
                try camera.lockForConfiguration()
                if pointSupported {
                    camera.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if continuous {
                    camera.focusMode = .continuousAutoFocus
                } else if autoFocus {
                    camera.focusMode = .autoFocus
                }
                if camera.isExposurePointOfInterestSupported {
                    camera.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if continuousExp {
                    camera.exposureMode = .continuousAutoExposure
                }
                if continuousWB {
                    camera.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                camera.unlockForConfiguration()
            } catch {
                ScanLog.shared.write("could not configure autofocus or exposure (camera may manage them internally)")
            }
            logCameraControls(camera)
            let nextFocusInfo = continuous ? "Focus: continuous autofocus requested" :
                (autoFocus ? "Focus: one-shot autofocus requested" : "Focus: webcam controls unavailable / hardware-managed")

            session.commitConfiguration()
            let inspectedCapabilities = CameraHardwareExposureCapabilities.inspect(device: camera)
            logActiveFormatState(camera, at: "after_commit")
            ScanLog.shared.write("camera=\(camera.localizedName) category=\(descriptor.category.rawValue) continuous_focus=\(continuous) one_shot_focus=\(autoFocus) focus_point=\(pointSupported) hardware_exposure=\(inspectedCapabilities.supportsHardwareAdjustment)")

            deliveredFrameLogged = false
            resolutionSettled = false
            didReassertFormat = false
            didTryHigherFormat = false

            if !session.isRunning {
                session.startRunning()
            }
            guard session.isRunning else {
                emit(.failed(generation, "The camera session could not start."))
                return
            }
            reassertChosenFormatIfNeeded(afterStart: true)

            activeGeneration = generation
            emit(.ready(generation, camera, inspectedCapabilities, photoCaptureSupported, nextFocusInfo))
        } catch {
            emit(.failed(generation, error.localizedDescription))
        }
    }

    func capture(_ settings: AVCapturePhotoSettings, generation: UInt64) {
        cameraQueue.async {
            guard self.activeGeneration == generation, self.session.isRunning, self.photoCaptureSupported else {
                self.emit(.photo(settings.uniqueID, CMVideoDimensions(width: 0, height: 0), nil, nil, ExposureBracketError.captureCancelled, nil))
                return
            }
            let max = self.photoOutput.maxPhotoDimensions
            let supported = self.captureDevice?.activeFormat.supportedMaxPhotoDimensions ?? []
            let accepted = bondScanTry("capture still") {
                if max.width > 0, max.height > 0, photoDimension(max, isIn: supported) {
                    settings.maxPhotoDimensions = max
                }
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
            if !accepted {
                self.emit(.photo(settings.uniqueID, max, nil, nil, ExposureBracketError.captureCancelled, nil))
            }
        }
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { self.deliver(event) }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        autoreleasepool {
            let jpeg = error == nil ? photo.fileDataRepresentation() : nil
            let image = error == nil ? photo.cgImageRepresentation() ?? jpeg.flatMap(cgImageFromData) : nil
            let quality = image.map { evaluateImageQuality($0) }
            emit(.photo(photo.resolvedSettings.uniqueID, photo.resolvedSettings.photoDimensions, jpeg, image, error, quality))
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        // Some devices fail before delivering didFinishProcessingPhoto.
        // The main-actor request table consumes each unique ID at most once.
        if let error {
            emit(.photo(settings.uniqueID, settings.photoDimensions, nil, nil, error, nil))
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        dispatchPrecondition(condition: .onQueue(cameraQueue))
        guard let generation = activeGeneration, !framePending else { return }
        guard let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastAnalyzeAt > policy.analysisInterval(fast: fastScan) else { return }
        lastAnalyzeAt = now
        let image = CIImage(cvPixelBuffer: pixel)
        guard let cg = ciContext.createCGImage(image, from: image.extent) else { return }
        if !deliveredFrameLogged {
            deliveredFrameLogged = true
            if let camera = captureDevice {
                logActiveFormatState(camera, at: "first_frame")
            }
            ScanLog.shared.write("delivered video frame=\(cg.width)x\(cg.height) chosen_format=\(chosenFormatWidth)x\(chosenFormatHeight) subtype=\(chosenFormatSubtype) photo_output=\(photoCaptureSupported)")
            if !resolutionSettled, cg.width != chosenFormatWidth || cg.height != chosenFormatHeight {
                let width = cg.width, height = cg.height
                cameraQueue.async { [weak self] in
                    guard self?.activeGeneration == generation else { return }
                    self?.handleDeliveredResolutionMismatch(deliveredWidth: width, deliveredHeight: height)
                }
            } else if !resolutionSettled {
                resolutionSettled = true
                ScanLog.shared.write("delivered video frame matches chosen \(cg.width)x\(cg.height); resolution settled")
            }
        }
        if now - lastVideoLogAt > 15.0 {
            ScanLog.shared.write("receiving video frames=\(cg.width)x\(cg.height)")
            lastVideoLogAt = now
        }
        let rect = detectBond(cg)
        let autoContrastParams: (contrast: Float, brightness: Float)? = EnhancementController.shared.settings.autoContrastEnabled
            ? computeAutoContrastParameters(cg, region: rect)
            : nil
        let quality = evaluateImageQuality(cg, region: rect)
        framePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.deliver(.frame(generation, cg, rect, autoContrastParams, quality))
            self.cameraQueue.async { self.framePending = false }
        }
    }
}

private extension CameraSessionController {
    /// Apply a device format inside the caller's beginConfiguration/commitConfiguration.
    /// Reads back the actual activeFormat afterward. Never sets photo dimensions
    /// that are not in the CURRENT activeFormat.supportedMaxPhotoDimensions.
    /// Objective-C exceptions are caught so the process cannot abort.
    @discardableResult
    func applyDeviceFormat(_ format: AVCaptureDevice.Format, on camera: AVCaptureDevice, reason: String) -> Bool {
        let dims = formatDimensions(format)
        do {
            try camera.lockForConfiguration()
        } catch {
            ScanLog.shared.write("\(reason) lockForConfiguration failed")
            return false
        }
        // Keep unlock outside the Objective-C exception boundary.
        let ok = bondScanTry("\(reason) set activeFormat \(dims.width)x\(dims.height)") {
            camera.activeFormat = format
            self.applyCadence(on: camera)
        }
        camera.unlockForConfiguration()
        guard ok else { return false }
        // Trust the format the device actually kept, not the one we requested.
        let actual = camera.activeFormat
        let actualDims = formatDimensions(actual)
        let actualSub = fourCharCodeString(CMFormatDescriptionGetMediaSubType(actual.formatDescription))
        chosenDeviceFormat = actual
        chosenFormatWidth = Int(actualDims.width)
        chosenFormatHeight = Int(actualDims.height)
        chosenFormatSubtype = actualSub
        if Int(actualDims.width) != Int(dims.width) || Int(actualDims.height) != Int(dims.height) {
            ScanLog.shared.write("\(reason) requested \(dims.width)x\(dims.height) but activeFormat is \(actualDims.width)x\(actualDims.height) subtype=\(actualSub)")
        }
        bondScanTry("\(reason) video output settings") {
            self.applyVideoOutputSettings(width: Int(actualDims.width), height: Int(actualDims.height), subtype: actualSub)
        }
        applyPhotoOutputDimensions()
        return true
    }

    func applyVideoOutputSettings(width: Int, height: Int, subtype: String) {
        guard let output = videoDataOutput else { return }
        let pixelFormat: OSType
        let lower = subtype.lowercased()
        if lower == "420v" {
            pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        } else if lower == "420f" {
            pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        } else if lower == "yuvs" {
            pixelFormat = kCVPixelFormatType_422YpCbCr8_yuvs
        } else if lower == "jpeg" || lower == "mjpa" || lower == "mjpb" || lower == "mjpg" {
            pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        } else {
            pixelFormat = kCVPixelFormatType_32BGRA
        }
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        guard output.availableVideoPixelFormatTypes.contains(pixelFormat) else {
            output.videoSettings = [:]
            return
        }
        output.videoSettings = settings
        ScanLog.shared.write("video output settings \(width)x\(height) pixel_format=\(subtype)")
    }

    /// Set maxPhotoDimensions only to a value listed on the CURRENT
    /// activeFormat.supportedMaxPhotoDimensions. Must be called inside
    /// beginConfiguration/commitConfiguration on the session queue when
    /// the session is already running.
    func applyPhotoOutputDimensions() {
        guard photoCaptureSupported else { return }
        guard let camera = captureDevice else { return }
        let format = camera.activeFormat
        let supported = format.supportedMaxPhotoDimensions
        let listed = supported.map { "\($0.width)x\($0.height)" }.joined(separator: ",")
        let current = photoOutput.maxPhotoDimensions
        guard let best = largestSupportedPhotoDimensions(for: format),
              photoDimension(best, isIn: supported),
              best.width > 0, best.height > 0
        else {
            ScanLog.shared.write("photo output supportedMaxPhotoDimensions is empty or unusable for activeFormat \(formatDimensions(format).width)x\(formatDimensions(format).height); stills may match the video frame (current max_photo=\(current.width)x\(current.height))")
            return
        }
        if current.width == best.width, current.height == best.height {
            ScanLog.shared.write("photo output max_photo already \(best.width)x\(best.height) from supported=[\(listed)]")
            return
        }
        // If a leftover value from a previous format is not in the new
        // list, do not leave it set — but only replace it with a value
        // that IS in the current list, and only inside an ObjC try/catch.
        let applied = bondScanTry("set maxPhotoDimensions \(best.width)x\(best.height)") {
            self.photoOutput.maxPhotoDimensions = best
        }
        if applied {
            let now = self.photoOutput.maxPhotoDimensions
            ScanLog.shared.write("photo output max_photo=\(now.width)x\(now.height) from supported=[\(listed)]")
        } else {
            ScanLog.shared.write("left maxPhotoDimensions unchanged after rejection; current=\(current.width)x\(current.height) supported=[\(listed)]")
        }
    }

    func logActiveFormatState(_ camera: AVCaptureDevice, at moment: String) {
        let dims = CMVideoFormatDescriptionGetDimensions(camera.activeFormat.formatDescription)
        let sub = fourCharCodeString(CMFormatDescriptionGetMediaSubType(camera.activeFormat.formatDescription))
        ScanLog.shared.write("\(moment) active_format=\(dims.width)x\(dims.height) subtype=\(sub) session_preset=\(session.sessionPreset.rawValue) photo_output=\(photoCaptureSupported)")
    }

    /// One-shot re-assert after startRunning, only if the active format
    /// dimensions actually drifted from what we chose. Do not treat a High
    /// preset name as a reason to fight the device again.
    func reassertChosenFormatIfNeeded(afterStart: Bool) {
        guard !resolutionSettled, let camera = captureDevice, let format = chosenDeviceFormat, !didReassertFormat else { return }
        let dims = formatDimensions(camera.activeFormat)
        if Int(dims.width) == chosenFormatWidth, Int(dims.height) == chosenFormatHeight {
            return
        }
        didReassertFormat = true
        didTryHigherFormat = true
        ScanLog.shared.write("re-asserting format after \(afterStart ? "startRunning" : "setup"); was \(dims.width)x\(dims.height) preset=\(session.sessionPreset.rawValue)")
        session.beginConfiguration()
        let ok = applyDeviceFormat(format, on: camera, reason: "re-assert")
        if !ok {
            apply1080Fallback(on: camera, reason: "re-assert-fallback")
        }
        session.commitConfiguration()
        logActiveFormatState(camera, at: afterStart ? "after_reassert" : "after_setup_reassert")
    }

    @discardableResult
    func apply1080Fallback(on camera: AVCaptureDevice, reason: String) -> Bool {
        guard let format = select1080FallbackFormat(from: camera.formats) else {
            ScanLog.shared.write("\(reason): no 1920x1080 format is available")
            return false
        }
        return applyDeviceFormat(format, on: camera, reason: reason)
    }

    /// After at most one attempt at a higher format, accept the size the
    /// device is actually delivering (typically 1920x1080 for uncompressed 420v).
    func handleDeliveredResolutionMismatch(deliveredWidth: Int, deliveredHeight: Int) {
        if resolutionSettled {
            return
        }
        guard let camera = captureDevice else {
            resolutionSettled = true
            return
        }
        let raw = estimatedMegabitsPerSecond(width: chosenFormatWidth, height: chosenFormatHeight, fps: desiredFPSForFormatDimensions(Int32(chosenFormatWidth), Int32(chosenFormatHeight)))
        // A single optional retry was already used at startRunning if the
        // format drifted. Do not try 2560/2048 uncompressed — they need even
        // more bandwidth and previously crashed when photo dimensions were
        // set from a format the session did not keep.
        if !didTryHigherFormat, let hoped = chosenDeviceFormat,
           chosenFormatWidth != deliveredWidth || chosenFormatHeight != deliveredHeight,
           formatIsMJPEG(hoped)
        {
            didTryHigherFormat = true
            ScanLog.shared.write("delivered \(deliveredWidth)x\(deliveredHeight) is smaller than chosen \(chosenFormatWidth)x\(chosenFormatHeight); re-asserting MJPEG format once (est raw \(String(format: "%.0f", raw)) Mbps)")
            session.beginConfiguration()
            let ok = applyDeviceFormat(hoped, on: camera, reason: "mismatch-reassert")
            if !ok {
                apply1080Fallback(on: camera, reason: "mismatch-fallback")
                resolutionSettled = true
            }
            session.commitConfiguration()
            deliveredFrameLogged = false
            return
        }
        acceptDeliveredResolution(deliveredWidth: deliveredWidth, deliveredHeight: deliveredHeight)
    }

    func acceptDeliveredResolution(deliveredWidth: Int, deliveredHeight: Int) {
        resolutionSettled = true
        didTryHigherFormat = true
        guard let camera = captureDevice else { return }
        let actual = camera.activeFormat
        let d = formatDimensions(actual)
        let sub = fourCharCodeString(CMFormatDescriptionGetMediaSubType(actual.formatDescription))
        chosenDeviceFormat = actual
        chosenFormatWidth = Int(d.width)
        chosenFormatHeight = Int(d.height)
        chosenFormatSubtype = sub
        session.beginConfiguration()
        bondScanTry("accepted-resolution video settings") {
            self.applyVideoOutputSettings(width: Int(d.width), height: Int(d.height), subtype: sub)
        }
        applyPhotoOutputDimensions()
        session.commitConfiguration()
        logActiveFormatState(camera, at: "accepted_delivered")
        let hoped = "\(deliveredWidth)x\(deliveredHeight)"
        ScanLog.shared.write("hardware/USB could not deliver a 2K uncompressed video frame (got \(hoped); activeFormat is \(d.width)x\(d.height) subtype=\(sub)). Uncompressed 420v above 1080p exceeds this camera's USB 2.0 ceiling (~480 Mbps). Accepting \(d.width)x\(d.height). Preview and stills will use this size; OCR relies on crop, upscale, and multi-frame reads.")
    }
}
