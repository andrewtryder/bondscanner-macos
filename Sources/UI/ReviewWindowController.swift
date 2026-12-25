import AppKit

/// Custom window subclass ensuring command key equivalents (⌘S, ⌘⏎, ⌘[, ⌘], ⌘K, etc.)
/// route reliably through `ReviewWindowController` even when a field editor (`NSTextField`)
/// or popup button currently holds first-responder focus.
final class ReviewWindow: NSWindow {
    weak var reviewController: ReviewWindowController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let controller = reviewController, controller.handleKeyEquivalent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Dedicated side-by-side Review & Correction Window Controller.
/// Combines full interactive photograph inspection on the left with rich
/// field correction, duplicate resolution, and keyboard shortcuts on the right.
final class ReviewWindowController: NSWindowController, NSWindowDelegate, ReviewCoordinatorDelegate, ReviewEditorViewDelegate {
    let coordinator: ReviewCoordinator
    private let imageLoader = ReviewImageLoader()
    private var photoTask: Task<Void, Never>?
    private var reprocessTask: Task<Void, Never>?
    private var analysisTask: Task<Void, Never>?
    private let splitView = NSSplitView()
    let photoView = ReviewPhotoView()
    let editorView = ReviewEditorView()

    var onRecordsChanged: (([BondRecord]) -> Void)?
    var unsavedChangesPromptHandler: (() -> NSApplication.ModalResponse)?
    var deletePromptHandler: (() -> NSApplication.ModalResponse)?
    var suppressModalAlerts: Bool = false
    private(set) var lastErrorAlertMessage: String?

    /// Logic tests exercise the controller and key-routing methods directly. Keeping
    /// its NSWindow ordered out prevents XCTest from leaving review windows on the
    /// desktop while preserving the same view/controller behavior under test.
    private var isRunningUnitTests: Bool {
        NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    init(coordinator: ReviewCoordinator) {
        self.coordinator = coordinator

        let window = ReviewWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1180, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Bond Review & Correction"
        window.minSize = NSSize(width: 950, height: 600)
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.reviewController = self
        window.delegate = self

        coordinator.delegate = self
        editorView.delegate = self

        if !isRunningUnitTests {
            window.setFrameAutosaveName("BondScannerReview")
        }
        setupLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayout() {
        guard let win = window else { return }

        let content = NSView(frame: win.contentLayoutRect)
        content.autoresizingMask = [.width, .height]
        win.contentView = content

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.translatesAutoresizingMaskIntoConstraints = false

        splitView.addSubview(photoView)
        splitView.addSubview(editorView)

        content.addSubview(splitView)

        NSLayoutConstraint.activate([
            splitView.topAnchor.constraint(equalTo: content.topAnchor),
            splitView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        // Initial split position ~55% photo, 45% editor
        splitView.setPosition(650, ofDividerAt: 0)

        // Initial record load if available
        if let rec = coordinator.currentRecord {
            loadRecordIntoViews(rec)
        } else if let first = coordinator.queuedRecords.first {
            coordinator.selectRecord(id: first.id)
        }
    }

    func showReviewWindow(selectingRecordId: String? = nil, filter: ReviewFilterCategory? = nil) {
        if let f = filter {
            coordinator.activeFilter = f
        }
        if let selId = selectingRecordId {
            coordinator.selectRecord(id: selId)
        } else if coordinator.currentRecordId == nil {
            if let firstUnresolved = coordinator.nextUnresolvedRecord(excludingCurrent: false) {
                coordinator.selectRecord(id: firstUnresolved.id)
            } else if let first = coordinator.queuedRecords.first {
                coordinator.selectRecord(id: first.id)
            }
        }
        guard !isRunningUnitTests else {
            window?.orderOut(nil)
            return
        }
        showWindow(nil)
        if let current = coordinator.currentRecord { displayPhotos(for: current) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func loadRecordIntoViews(_ record: BondRecord) {
        displayPhotos(for: record)

        let candidate = coordinator.findDuplicateCandidate(for: record)
        editorView.setRecord(record, candidate: candidate, progress: coordinator.progress)
    }

    private func displayPhotos(for record: BondRecord) {
        photoTask?.cancel()
        photoView.setImages(original: nil, processed: nil)
        guard window?.isVisible == true else { return }
        let root = coordinator.customOutputRoot ?? outputRoot
        let originalPath = record.sourcePhoto.isEmpty ? record.photo : record.sourcePhoto
        let originalURL = originalPath.isEmpty ? nil : root.appendingPathComponent(originalPath)
        let processedURL = record.photo.isEmpty ? nil : root.appendingPathComponent(record.photo)
        photoTask = Task { [weak self, imageLoader] in
            let original = await imageLoader.load(originalURL)
            let processed = await imageLoader.load(processedURL)
            guard !Task.isCancelled else { return }
            self?.photoView.setImages(original: original?.image, processed: processed?.image)
            guard original?.needsDetail == true || processed?.needsDetail == true else { return }
            // Skip expensive decoding while the user is stepping through the queue.
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            let full = original?.needsDetail == true ? await imageLoader.load(originalURL, detail: true) : nil
            let adjusted = processed?.needsDetail == true ? await imageLoader.load(processedURL, detail: true) : nil
            guard !Task.isCancelled else { return }
            self?.photoView.refineImages(original: full?.image, processed: adjusted?.image)
        }
    }

    // MARK: - ReviewCoordinatorDelegate

    func reviewCoordinator(_ coordinator: ReviewCoordinator, didUpdateRecords records: [BondRecord]) {
        onRecordsChanged?(records)
        editorView.updateAIProgress(coordinator.aiProgressText)
    }

    func reviewCoordinator(_ coordinator: ReviewCoordinator, didSelectRecord record: BondRecord?) {
        reprocessTask?.cancel()
        analysisTask?.cancel()
        photoTask?.cancel()
        guard let rec = record else {
            editorView.setRecord(nil, progress: coordinator.progress)
            photoView.setImages(original: nil, processed: nil)
            return
        }
        loadRecordIntoViews(rec)
    }

    func reviewCoordinator(_ coordinator: ReviewCoordinator, didUpdateSelectedRecord record: BondRecord) {
        let candidate = coordinator.findDuplicateCandidate(for: record)
        editorView.updateExternalRecord(record, candidate: candidate, progress: coordinator.progress)
    }

    func reviewCoordinator(_ coordinator: ReviewCoordinator, didChangeProgress progress: ReviewProgress) {
        editorView.updateProgress(progress)
        editorView.updateAIProgress(coordinator.aiProgressText)
    }

    // MARK: - ReviewEditorViewDelegate

    @discardableResult
    func reviewEditorDidRequestSave(_ editor: ReviewEditorView, andNext: Bool) -> Bool {
        guard let current = coordinator.currentRecord else { return false }

        do {
            if andNext {
                let next = try coordinator.saveAndNext(
                    record: current,
                    userEdits: editor.pendingEdits,
                    confirmedFields: editor.pendingConfirmedFields,
                    resolvedReasons: editor.pendingResolvedReasons,
                    acknowledgedWarnings: editor.pendingAcknowledgedWarnings
                )
                if next == nil {
                    editor.showQueueCompleted(message: "All items in this review queue have been reviewed.")
                }
            } else {
                _ = try coordinator.saveRecord(
                    record: current,
                    userEdits: editor.pendingEdits,
                    confirmedFields: editor.pendingConfirmedFields,
                    resolvedReasons: editor.pendingResolvedReasons,
                    acknowledgedWarnings: editor.pendingAcknowledgedWarnings
                )
            }
            return true
        } catch {
            showErrorAlert(title: "Save Failed", message: error.localizedDescription)
            return false
        }
    }

    func reviewEditorDidRequestPrevious(_ editor: ReviewEditorView) {
        guard confirmDiscardUnsavedChangesIfNeeded() else { return }
        _ = coordinator.previousRecord()
    }

    func reviewEditorDidRequestNext(_ editor: ReviewEditorView) {
        guard confirmDiscardUnsavedChangesIfNeeded() else { return }
        _ = coordinator.nextRecord()
    }

    func reviewEditorDidRequestRevert(_ editor: ReviewEditorView) {
        guard let current = coordinator.currentRecord else { return }
        editor.discardDraft()
        loadRecordIntoViews(current)
    }

    func reviewEditorDidRequestDelete(_ editor: ReviewEditorView) {
        guard let current = coordinator.currentRecord else { return }

        if let customHandler = deletePromptHandler {
            guard customHandler() == .alertFirstButtonReturn else { return }
        } else if !suppressModalAlerts {
            let alert = NSAlert()
            alert.messageText = "Delete Bond Record?"
            let idPrefix = String(current.id.prefix(8))
            let serialInfo = current.serial.isEmpty ? "Record #\(idPrefix)" : "Bond #\(idPrefix) (\(current.serial))"
            alert.informativeText = "Are you sure you want to delete \(serialInfo)? The record will be permanently removed from your collection and its photograph will be moved to the Trash."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            let resp = alert.runModal()
            guard resp == .alertFirstButtonReturn else { return }
        }

        do {
            editor.discardDraft()
            try coordinator.deleteRecord(record: current)
            if coordinator.currentRecord == nil {
                editor.showQueueCompleted(message: "All items in this review queue have been reviewed.")
            }
        } catch {
            showErrorAlert(title: "Delete Failed", message: error.localizedDescription)
        }
    }

    func reviewEditorDidRequestReprocess(_ editor: ReviewEditorView) {
        guard let current = coordinator.currentRecord else { return }
        editor.setReprocessing(true)
        let activeEdits = editor.pendingEdits

        reprocessTask = Task { @MainActor in
            defer { editor.setReprocessing(false) }
            do {
                let result = try await coordinator.reprocessPhoto(for: current, userActiveEdits: activeEdits)
                if !result.suggestions.isEmpty {
                    editor.showSuggestionsBanner(suggestions: result.suggestions)
                    let fields = result.suggestions.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
                    showInfoAlert(title: "Reprocess Completed", message: "Newly detected fields preserved as suggestions for your review: \(fields)")
                }
            } catch is CancellationError {
                return
            } catch {
                showErrorAlert(title: "Reprocessing Error", message: error.localizedDescription)
            }
        }
    }

    func reviewEditorDidRequestAIAnalysis(_ editor: ReviewEditorView) {
        guard let current = coordinator.currentRecord else { return }
        editor.setAIAnalyzing(true)

        analysisTask = Task { @MainActor in
            defer { editor.setAIAnalyzing(false) }
            do {
                let analysis = try await coordinator.analyzeRecordWithAI(record: current)
                editor.showAIAnalysis(analysis, for: current)
                if !analysis.suggestions.isEmpty {
                    let fields = analysis.suggestions.compactMap { sug -> String? in
                        guard let val = sug.proposedValue else { return nil }
                        return "\(sug.field): \(val)"
                    }.joined(separator: ", ")
                    showInfoAlert(title: "AI Analysis Complete", message: "Found \(analysis.suggestions.count) suggestion(s): \(fields)")
                } else if analysis.status == .unavailable {
                    showInfoAlert(
                        title: "AI Analysis Unavailable",
                        message: "On-device AI analysis is unavailable on this Mac (requires Apple Intelligence). Manual field review and OCR reprocessing remain available."
                    )
                } else if analysis.status == .abstained {
                    showInfoAlert(
                        title: "AI Analysis Complete",
                        message: "The on-device model reviewed the bond photograph but did not find higher-confidence corrections than the current OCR readings."
                    )
                } else {
                    let msg = analysis.summary.isEmpty ? "No conflicting or missing field suggestions detected." : analysis.summary
                    showInfoAlert(title: "AI Analysis Complete", message: msg)
                }
            } catch is CancellationError {
                return
            } catch {
                showErrorAlert(title: "AI Analysis Failed", message: error.localizedDescription)
            }
        }
    }

    func reviewEditorDidRequestAnalyzeExistingAI(_ editor: ReviewEditorView) {
        coordinator.analyzeExistingReviews()
    }

    func reviewEditor(_ editor: ReviewEditorView, didResolveReason reason: String) {
        guard let current = coordinator.currentRecord else { return }
        var resolved = Set(current.resolvedReviewReasons ?? [])
        resolved.insert(reason)
        _ = try? coordinator.saveRecord(
            record: current,
            userEdits: editor.pendingEdits,
            confirmedFields: editor.pendingConfirmedFields,
            resolvedReasons: resolved,
            acknowledgedWarnings: editor.pendingAcknowledgedWarnings
        )
    }

    func reviewEditor(_ editor: ReviewEditorView, didAcknowledgeWarning warning: String) {
        guard let current = coordinator.currentRecord else { return }
        var ack = Set(current.acknowledgedWarnings ?? [])
        ack.insert(warning)
        _ = try? coordinator.saveRecord(
            record: current,
            userEdits: editor.pendingEdits,
            confirmedFields: editor.pendingConfirmedFields,
            resolvedReasons: editor.pendingResolvedReasons,
            acknowledgedWarnings: ack
        )
    }

    func reviewEditor(_ editor: ReviewEditorView, didRequestKeepSeparate candidate: BondRecord) {
        guard let current = coordinator.currentRecord else { return }
        do {
            try coordinator.keepSeparate(record: current, candidate: candidate)
        } catch {
            showErrorAlert(title: "Keep Separate Failed", message: error.localizedDescription)
        }
    }

    func reviewEditor(_ editor: ReviewEditorView, didRequestMergeCandidate candidate: BondRecord) {
        guard let current = coordinator.currentRecord else { return }
        if !suppressModalAlerts {
            let alert = NSAlert()
            alert.messageText = "Confirm Consolidating Same Bond?"
            alert.informativeText = "This will merge candidate bond #\(candidate.id.prefix(8)) into #\(current.id.prefix(8)). Both photographs will be preserved durably, and user-confirmed values will be kept."
            alert.addButton(withTitle: "Merge Bonds")
            alert.addButton(withTitle: "Cancel")
            let resp = alert.runModal()
            guard resp == .alertFirstButtonReturn else { return }
        }

        do {
            _ = try coordinator.confirmSameBond(
                primary: current,
                duplicate: candidate,
                preferredEdits: editor.pendingEdits
            )
        } catch {
            showErrorAlert(title: "Merge Failed", message: error.localizedDescription)
        }
    }

    func reviewEditor(_ editor: ReviewEditorView, didRequestCompareCandidatePhoto candidate: BondRecord) {
        displayPhotos(for: candidate)
    }

    // MARK: - Keyboard Shortcuts & Navigation Safety

    func confirmDiscardUnsavedChangesIfNeeded() -> Bool {
        guard editorView.hasUnsavedChanges else { return true }
        let resp: NSApplication.ModalResponse
        if let customHandler = unsavedChangesPromptHandler {
            resp = customHandler()
        } else {
            let alert = NSAlert()
            alert.messageText = "Unsaved Changes"
            alert.informativeText = "You have unsaved field changes on this bond. Save before proceeding?"
            alert.addButton(withTitle: "Save Changes")
            alert.addButton(withTitle: "Discard Changes")
            alert.addButton(withTitle: "Cancel")
            resp = alert.runModal()
        }
        if resp == .alertFirstButtonReturn {
            return reviewEditorDidRequestSave(editorView, andNext: false)
        } else if resp == .alertSecondButtonReturn {
            editorView.discardDraft()
            return true
        } else {
            return false
        }
    }

    private func showErrorAlert(title: String, message: String) {
        lastErrorAlertMessage = message
        guard !suppressModalAlerts else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.runModal()
    }

    private func showInfoAlert(title: String, message: String) {
        guard !suppressModalAlerts else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.runModal()
    }

    /// Routes key equivalents (⌘S, ⌘⏎, ⌘[, ⌘], ⌘K, ⌘P, ⌘R, ⌘T, ⌘=, ⌘-, ⌘0)
    /// reliably even when a text field or popup button holds focus.
    @discardableResult
    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) else { return false }

        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if event.keyCode == 36 || event.keyCode == 76 || chars == "\r" || chars == "\n" {
            reviewEditorDidRequestSave(editorView, andNext: true)
            return true
        }
        if event.keyCode == 51 {
            reviewEditorDidRequestDelete(editorView)
            return true
        }

        switch chars {
        case "s":
            reviewEditorDidRequestSave(editorView, andNext: false)
            return true
        case "[":
            reviewEditorDidRequestPrevious(editorView)
            return true
        case "]":
            reviewEditorDidRequestNext(editorView)
            return true
        case "k":
            editorView.confirmCurrentOrAllValidFields()
            return true
        case "p":
            reviewEditorDidRequestReprocess(editorView)
            return true
        case "r":
            photoView.rotateClockwise()
            return true
        case "t":
            photoView.togglePhoto()
            return true
        case "=", "+":
            photoView.zoomIn()
            return true
        case "-":
            photoView.zoomOut()
            return true
        case "0":
            photoView.zoomToFit()
            return true
        default:
            return false
        }
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyEquivalent(event) {
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        photoTask?.cancel()
        analysisTask?.cancel()
        reprocessTask?.cancel()
        photoView.setImages(original: nil, processed: nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        return confirmDiscardUnsavedChangesIfNeeded()
    }
}

private extension ReviewImageLoader.Frame {
    @MainActor var image: NSImage { NSImage(cgImage: pixels, size: size) }
}
