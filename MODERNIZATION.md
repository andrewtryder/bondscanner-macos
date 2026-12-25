# Bond Scanner modernization

## Review order

1. **Build settings.** Xcode 27 and Swift 6.4 build the app for macOS 26 and later. The macOS 27 SDK supplies the existing image attachment APIs. Text review still checks the local model at runtime. XcodeGen and the standalone build use Swift 5 language mode with complete concurrency checking. The language setting is separate from the compiler version.
2. **Camera.** Review device changes, delayed callbacks, and exposure restoration before measuring throughput. The session queue handles configuration, device format retries, power changes, focus and photo submission. A constrained start prefers up to 1080p when supported. Power changes during scanning adjust cadence without changing still dimensions. The device can clamp the requested frame rate.
3. **Vision and review.** Confirm orientation and field accuracy with the private fixtures. The live upright region is a positive fast path. A miss falls back to the four orientations. The saved-photo path scores the same four orientations and keeps full-resolution OCR. Preview thumbnails have a 2,048-pixel long edge limit and a 48 MiB cache cost limit. Full-detail images replace previews after navigation settles.
4. **Storage.** Verify first launch, legacy JSON migration, reopening, failed saves, deletion, backup and restore. An existing database is no longer rewritten on startup. WAL, schema version, export columns and ad-hoc signing are unchanged.

## Concurrency boundaries

- The main actor owns the app delegate, AppKit views, review selection, record snapshots, request IDs and pending jobs. Space triggers scanning in the scanner window and remains available to text editors and focused buttons.
- `CameraSessionController` is the only explicit `@unchecked Sendable` conformance. Its mutable fields belong to the serial AVFoundation delegate queue. AppKit binds the preview layer before startup. Photo callbacks read their arguments and hand off immutable results. A generation check rejects events after switches and the request table consumes a photo ID once. No sample buffer crosses the delegate boundary.
- `PhotoRecognizer` serializes saved-photo and review OCR. Each exposure returns only its record and the baseline can supply encoded JPEG data. Cancellation is cooperative between Vision passes. A running synchronous Vision request can finish before cancellation takes effect. The app checks again before publishing a result. Interrupted PROCESSING rows resume at launch.
- `ReviewImageLoader` owns the preview cache. Only the main actor creates NSImage instances. Navigation cancels pending image, reprocessing and manual analysis tasks. AI suggestions must match the current record and revision before saving.
- `CollectionStore` runs startup validation, pending changes, database opening and migration. The process lock stays held during startup. DatabaseManager uses a locked registry for the shared reference and a recursive lock for connection transactions. The registry uses unchecked lock access because the connection is not Sendable. Keep connection internals behind transaction methods. Never suspend inside a transaction.
- Export snapshots capture both destination URLs before scheduling. A mutex protects the debounce task and version. A serial queue orders writes and supports the synchronous termination flush. No cloud service, remote inference or new runtime dependency was added.

## Remaining work and release checks

Interactive SQLite commits, duplicate lookup, processed-file publication and some recovery operations are still synchronous. Preserve durable-before-visible ordering when moving them to an async writer. Recheck the record revision and deletion state after any suspension. The exposure adapter still uses callbacks and timeout handling. Review compiler diagnostics there before enabling Swift 6 language mode.

Run the following on a Mac with Xcode 27 or later, XcodeGen, SwiftFormat, SwiftLint and jq.

```sh
./scripts/local-ci.sh
xcodebuild -project BondScanner.xcodeproj -scheme BondScanner -configuration Release -destination 'generic/platform=macOS' build
```

Run Thread Sanitizer separately on the hosted tests. Exercise rapid camera switching, disconnects mid-bracket, processing followed by Undo, quit during migration, repeated imports, rapid review navigation and zoom. Check VoiceOver labels and restored window positions. Use Instruments to compare peak memory and frame latency with the same hardware, images and scan settings.

Use the existing BondScannerRealOCRRegression scheme only with the private local manifest. Compare field-level results, orientation, serial re-arm and multi-exposure provenance against the previous revision. Keep photos, manifests, logs and reports local. The default test scheme does not opt into private evaluation or model inference.

## Publishing a disk image

GitHub Actions builds the Release app, runs the standard tests, and verifies the mounted disk image. Routine merges, pull requests, and manual builds discard the image without uploading it.

To publish a new version, update `CFBundleShortVersionString` in `Info.plist`, bump `CFBundleVersion`, and review the PR checks. Only publish major releases and bug fixes. Use the exact merge commit title `Release Bond Scanner vX.Y (major)` or `Release Bond Scanner vX.Y (bugfix)` on `main`, substituting the app version. Write public release notes in the commit body. The release job checks the version, verifies the checksum and creates a GitHub Release for that commit. Use a fresh version for each release.

The app uses ad-hoc signing. Verify the downloaded DMG on a separate Mac before recommending it to other users. A successful CI signature check establishes bundle integrity only. Developer ID distribution and notarization require separate credentials.
