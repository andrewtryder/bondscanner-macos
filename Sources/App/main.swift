import AppKit

#if compiler(<6.4)
    #error("Bond Scanner requires Xcode 27 or later with the macOS 27 SDK.")
#endif

#if BONDSCANNER_OCR_HARNESS
    ocrHarnessMain()
#else
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = BondScannerApp()
    app.delegate = delegate
    app.run()
#endif
