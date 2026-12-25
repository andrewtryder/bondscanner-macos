import AppKit
import AVFoundation
import FoundationModels

extension BondScannerApp {
    func setupMenu() {
        let bar = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Bond Scanner")
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Bond Scanner", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        bar.addItem(appItem)
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let reviewMenuItem = NSMenuItem(title: "Review Unresolved Bonds…", action: #selector(openReviewWorkflow), keyEquivalent: "r")
        reviewMenuItem.keyEquivalentModifierMask = [.command, .option]
        reviewMenuItem.target = self
        fileMenu.addItem(reviewMenuItem)
        let exportCSVMenuItem = NSMenuItem(title: "Export CSV…", action: #selector(exportCSVAction), keyEquivalent: "e")
        exportCSVMenuItem.target = self
        fileMenu.addItem(exportCSVMenuItem)
        fileItem.submenu = fileMenu
        bar.addItem(fileItem)
        let reviewAIItem = NSMenuItem(title: "On-Device AI", action: nil, keyEquivalent: "")
        let reviewAIMenu = NSMenu(title: "On-Device AI")
        let automaticAI = NSMenuItem(title: "Automatically Analyze REVIEW Records", action: #selector(toggleAutomaticAIReview(_:)), keyEquivalent: "")
        automaticAI.target = self
        automaticAI.state = ReviewCoordinator.automaticAIEnabled ? .on : .off
        automaticAI.toolTip = "Uses Apple’s on-device model only. It creates unverified suggestions and never changes bond fields automatically."
        reviewAIMenu.addItem(automaticAI)
        let analyzeBacklog = NSMenuItem(title: "Analyze Existing Reviews", action: #selector(analyzeExistingReviews), keyEquivalent: "")
        analyzeBacklog.target = self
        reviewAIMenu.addItem(analyzeBacklog)
        let pauseAI = NSMenuItem(title: "Pause AI Review Queue", action: #selector(pauseAIReviewQueue), keyEquivalent: "")
        pauseAI.target = self
        reviewAIMenu.addItem(pauseAI)
        let resumeAI = NSMenuItem(title: "Resume AI Review Queue", action: #selector(resumeAIReviewQueue), keyEquivalent: "")
        resumeAI.target = self
        reviewAIMenu.addItem(resumeAI)
        let cancelAI = NSMenuItem(title: "Cancel AI Review Queue", action: #selector(cancelAIReviewQueue), keyEquivalent: "")
        cancelAI.target = self
        reviewAIMenu.addItem(cancelAI)
        reviewAIItem.submenu = reviewAIMenu
        bar.addItem(reviewAIItem)
        let debugItem = NSMenuItem()
        let debugMenu = NSMenu(title: "Debug")
        let open = NSMenuItem(title: "Open Debug Log", action: #selector(openDebugLog), keyEquivalent: "")
        open.target = self
        debugMenu.addItem(open)
        debugItem.submenu = debugMenu
        bar.addItem(debugItem)
        let cameraItem = NSMenuItem()
        let cameraMenu = NSMenu(title: "Camera")
        cameraItem.submenu = cameraMenu
        bar.addItem(cameraItem)
        cameraSubmenu = cameraMenu
        refreshCameraMenu()
        NSApp.mainMenu = bar
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }

    @objc func openReviewWorkflow() {
        reviewWindowController?.showReviewWindow(selectingRecordId: nil, filter: .allReview)
    }

    @objc func toggleAutomaticAIReview(_ sender: NSMenuItem) {
        ReviewCoordinator.automaticAIEnabled.toggle()
        sender.state = ReviewCoordinator.automaticAIEnabled ? .on : .off
        status(ReviewCoordinator.automaticAIEnabled
            ? "On-device AI will prepare suggestions for new REVIEW records."
            : "Automatic on-device AI review is off. Manual analysis remains available.")
    }

    @objc func analyzeExistingReviews() {
        reviewWindowController?.coordinator.analyzeExistingReviews()
        reviewWindowController?.showReviewWindow(selectingRecordId: nil, filter: .allReview)
    }

    @objc func pauseAIReviewQueue() {
        reviewWindowController?.coordinator.pauseAIReview()
    }

    @objc func resumeAIReviewQueue() {
        reviewWindowController?.coordinator.resumeAIReview()
    }

    @objc func cancelAIReviewQueue() {
        reviewWindowController?.coordinator.cancelAIReview()
    }

    @objc func openDebugLog() {
        ScanLog.shared.write("user opened debug log")
        NSWorkspace.shared.open(debugURL)
    }

    func label(_ text: String, size: CGFloat = 15, bold: Bool = false) -> NSTextField {
        let view = NSTextField(labelWithString: text)
        view.font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
        view.textColor = NSColor.labelColor
        view.lineBreakMode = .byTruncatingTail
        return view
    }

    func symbolImage(_ name: String, description: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: description)
    }

    func makeWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1360, height: 880),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        self.window = window
        window.title = "Bond Scanner"
        window.minSize = NSSize(width: 1050, height: 660)
        window.center()
        window.setFrameAutosaveName("BondScannerMain")
        window.isReleasedWhenClosed = false
        let root = NSView(frame: window.contentLayoutRect)
        root.autoresizingMask = [.width, .height]
        window.contentView = root

        let toolbar = NSToolbar(identifier: "BondScannerToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        let reviewCoord = ReviewCoordinator(records: records, ocrService: ocrService)
        let rwc = ReviewWindowController(coordinator: reviewCoord)
        rwc.onRecordsChanged = { [weak self] updatedRecords in
            guard let self else { return }
            if let activeOCRID, !updatedRecords.contains(where: { $0.id == activeOCRID }) {
                cancelOCR(for: activeOCRID)
            }
            let ids = Set(updatedRecords.map(\.id))
            ocrPending.removeAll { !ids.contains($0.id) }
            records = updatedRecords
            updateCount(syncReviewCoordinator: false)
        }
        reviewWindowController = rwc

        let bondsDrawer = BondsDrawerView(frame: .zero)
        self.bondsDrawer = bondsDrawer
        bondsDrawer.translatesAutoresizingMaskIntoConstraints = false
        bondsDrawer.onCollapseRequested = { [weak self] in self?.toggleDrawer() }
        bondsDrawer.onOpenPhotoRequested = { [weak self] record in self?.openBondPhoto(record) }
        bondsDrawer.onReviewRequested = { [weak self] record in
            self?.reviewWindowController?.showReviewWindow(selectingRecordId: record.id)
        }
        bondsDrawer.onReviewNextRequested = { [weak self] in
            self?.reviewWindowController?.showReviewWindow(selectingRecordId: nil, filter: .allReview)
        }
        root.addSubview(bondsDrawer)
        let drawerWidthConstraint = bondsDrawer.widthAnchor.constraint(equalToConstant: Self.drawerWidth)
        self.drawerWidthConstraint = drawerWidthConstraint

        let preview = PreviewView(frame: .zero)
        self.preview = preview
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.videoLayer.session = cameraController.session
        preview.onAutoContrastChanged = { [weak self] enabled in self?.setAutoContrast(enabled: enabled) }
        preview.onManualAdjustmentsChanged = { [weak self] contrast, brightness in self?.applyManualContrastBrightness(contrast: contrast, brightness: brightness) }
        preview.onFocusSliderChanged = { [weak self] position in self?.applyManualFocusPosition(position) }
        preview.onAutoFocusRequested = { [weak self] in self?.refocusCamera() }
        let initialSettings = EnhancementController.shared.settings
        preview.applyVideoLayerFilter(
            contrast: initialSettings.manualContrast,
            brightness: initialSettings.manualBrightness,
            sharpness: initialSettings.manualSharpness
        )
        preview.layer?.cornerRadius = 14
        preview.layer?.cornerCurve = .continuous
        preview.layer?.masksToBounds = true
        root.addSubview(preview)

        // Status strip: live counts as chips, then the current status and last-scan lines.
        let capturedChip = StatChipView(symbol: "tray.full.fill", caption: "Captured", tint: .systemBlue)
        self.capturedChip = capturedChip
        let verifiedChip = StatChipView(symbol: "checkmark.seal.fill", caption: "Verified", tint: .systemGreen)
        self.verifiedChip = verifiedChip
        let reviewChip = StatChipView(symbol: "exclamationmark.triangle.fill", caption: "Need review", tint: .systemOrange)
        self.reviewChip = reviewChip
        let duplicateChip = StatChipView(symbol: "doc.on.doc.fill", caption: "Duplicate", tint: .systemPurple)
        self.duplicateChip = duplicateChip
        let readingChip = StatChipView(symbol: "text.viewfinder", caption: "Reading", tint: .systemTeal)
        self.readingChip = readingChip
        let chipRow = NSStackView(views: [capturedChip, verifiedChip, reviewChip, duplicateChip, readingChip])
        chipRow.orientation = .horizontal
        chipRow.alignment = .centerY
        chipRow.spacing = 8
        duplicateChip.isHidden = true
        readingChip.isHidden = true

        let statusLabel = label("Starting webcam\u{2026}", size: 15)
        self.statusLabel = statusLabel
        statusLabel.font = .systemFont(ofSize: 15, weight: .medium)
        let lastLabel = label("Hold a bond steady inside the guide corners.", size: 13)
        self.lastLabel = lastLabel
        lastLabel.textColor = .secondaryLabelColor
        let aiLabel = label("OCR: Apple Vision (offline)", size: 11)
        let focusLabel = label("Focus: checking camera\u{2026}", size: 11)
        self.focusLabel = focusLabel
        for footer in [aiLabel, focusLabel] {
            footer.textColor = .tertiaryLabelColor
        }
        let footerRow = NSStackView(views: [aiLabel, focusLabel])
        footerRow.orientation = .horizontal
        footerRow.alignment = .firstBaseline
        footerRow.spacing = 14

        let infoStack = NSStackView(views: [chipRow, statusLabel, lastLabel, footerRow])
        infoStack.orientation = .vertical
        infoStack.alignment = .leading
        infoStack.spacing = 6
        infoStack.setCustomSpacing(10, after: chipRow)
        infoStack.setCustomSpacing(10, after: lastLabel)
        infoStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(infoStack)
        for v in [statusLabel, lastLabel, focusLabel] {
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            v.widthAnchor.constraint(lessThanOrEqualTo: infoStack.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            bondsDrawer.topAnchor.constraint(equalTo: root.topAnchor),
            bondsDrawer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bondsDrawer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            drawerWidthConstraint,

            preview.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            preview.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            preview.trailingAnchor.constraint(equalTo: bondsDrawer.leadingAnchor, constant: -16),
            preview.bottomAnchor.constraint(equalTo: infoStack.topAnchor, constant: -14),

            infoStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            infoStack.trailingAnchor.constraint(equalTo: bondsDrawer.leadingAnchor, constant: -20),
            infoStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
        ])
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                aiLabel.stringValue = SystemLanguageModel.default.isAvailable
                    ? "OCR: Apple Vision + Apple Intelligence (all on-device)"
                    : "OCR: Apple Vision (Apple Intelligence model unavailable; still offline)"
            }
        #endif
    }

    func status(_ text: String) {
        statusLabel?.stringValue = text
    }

    func updateCount(syncReviewCoordinator: Bool = true) {
        var processing = 0, duplicates = 0, reviews = 0, verified = 0
        for record in records {
            switch record.status {
            case "PROCESSING": processing += 1
            case "DUPLICATE": duplicates += 1
            case "OK": verified += 1
            default: reviews += 1
            }
        }
        capturedChip?.setValue(records.count)
        verifiedChip?.setValue(verified)
        reviewChip?.setValue(reviews)
        duplicateChip?.setValue(duplicates)
        duplicateChip?.isHidden = duplicates == 0
        readingChip?.setValue(processing)
        readingChip?.isHidden = processing == 0
        bondsDrawer?.updateRecords(records)
        if syncReviewCoordinator {
            reviewWindowController?.coordinator.setAllRecords(records)
        }
    }

    @objc func toggleAuto() {
        automatic.toggle()
        autoButton?.state = automatic ? .on : .off
        ScanLog.shared.write("automatic mode toggled to \(automatic)")
        status(automatic ? "Automatic scanning on. Remove each bond after the confirmation flash." : "Manual mode. Press Space to scan each bond.")
    }

    @objc func toggleFastScan() {
        fastScanEnabled.toggle()
        cameraController.update(fast: fastScanEnabled)
        fastButton?.state = fastScanEnabled ? .on : .off
        ScanLog.shared.write("fast scan toggled to \(fastScanEnabled)")
        status(fastScanEnabled
            ? "Fast Scan on: quicker frame lock and immediate re-arm when a bond is removed."
            : "Fast Scan off: standard stabilization and OCR re-arm timing.")
    }

    @objc func toggleDrawer() {
        drawerVisible.toggle()
        bondsDrawer?.isHidden = !drawerVisible
        drawerWidthConstraint?.constant = drawerVisible ? Self.drawerWidth : 0
    }

    func openBondPhoto(_ record: BondRecord) {
        let relative = record.photo.isEmpty ? record.sourcePhoto : record.photo
        guard !relative.isEmpty else {
            status("No saved photo path for that record.")
            return
        }
        let url = outputRoot.appendingPathComponent(relative)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            status("Saved photo not found on disk.")
        }
    }

    @objc func openFolder() {
        NSWorkspace.shared.open(outputRoot)
    }
}
