# Bond Scanner for macOS

Scan U.S. paper savings bonds (Series E, EE, and I), check the readings against the photographs, and export your inventory to CSV or JSON. Bond Scanner runs locally on your Mac. It checks field formats and flags possible duplicates. It cannot verify a bond’s authenticity or redemption status with the Treasury.

[Download the latest DMG](https://github.com/andrewtryder/bondscanner-macos/releases/latest) · [Build from source](#build-from-source) · [Keyboard shortcuts](#keyboard-shortcuts)

![Bond Scanner with the camera preview and bond inventory](Resources/screenshot.jpg)

## Install

1. On **macOS 26 or later**, download the DMG from [Releases](https://github.com/andrewtryder/bondscanner-macos/releases). Check the release notes for supported Mac architectures.
2. Open the disk image and drag **BondScanner** into **Applications**.
3. Launch Bond Scanner and allow camera access for live scanning. You can also import existing photos.

The app is ad-hoc signed, with no Developer ID signature or Apple notarization. macOS may block the first launch. Review [Apple’s guidance on opening downloaded apps](https://support.apple.com/en-us/102445) and proceed only if you trust the download.

## Scan and review

1. **Capture.** Place the bond flat in even light. Use a built-in camera, USB webcam, or iPhone with Continuity Camera. Turn on **Auto** and hold the bond steady inside the guide, or press **Space** to scan manually. Use **Import** for photos already on your Mac.
2. **Check the readings.** Open **Bonds** and double-click a row, or choose **Review Next** to work through flagged records. Compare the serial number, series, issue date, and denomination with the image. Use **Loupe** for faint print.
3. **Save and export.** Correct any errors, then choose **Save** or **Save & Next**. Bond Scanner updates the local CSV and JSON exports automatically. Use **Export CSV** for a separate copy.

Apple Vision handles OCR. Optional Apple Intelligence suggestions require an eligible Mac with the on-device model available. Text review works on macOS 26 and later. Photo analysis requires macOS 27 or later. Check suggestions against the original before saving.

## Keyboard shortcuts

| In the scanner | Action |
| --- | --- |
| Space | Scan now |
| Return in the bonds list | Review the selected record |
| ⌘⌥R | Review unresolved bonds |
| ⌘E | Export CSV |
| ⌘, | Open Settings |

| In Review | Action |
| --- | --- |
| ⌘S / ⌘Return | Save / Save & Next |
| ⌘[ / ⌘] | Previous / next record |
| ⌘P | Reprocess the saved photo with OCR |
| ⌘T | Switch between original and processed photos |
| ⌘R | Rotate the view clockwise |
| ⌘+ / ⌘− / ⌘0 | Zoom in / zoom out / fit |
| ⌘⌫ | Delete the record after confirmation |

## Privacy and backups

The default collection is `~/BondScans/`. The app keeps records in `bonds.sqlite3`, images in `photos/`, and exports in `bonds.csv` and `records.json`. **Quit Bond Scanner and back up the entire collection folder** to include photos and SQLite journal files. Exports alone omit the photos.

Use **Settings** to change the collection location, then restart the app. Keep the folder and exported files outside cloud-synced directories if you want them to stay on this Mac.

## Build from source

Use Xcode 27 or later with the macOS 27 SDK and Swift 6.4 or later. From the repository root, run `./build.sh --install` to install in `~/Applications`, or `./build.sh` to build in `build/`.

For Xcode and the standard tests, use [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
xcodegen generate
open BondScanner.xcodeproj
xcodebuild test -project BondScanner.xcodeproj -scheme BondScanner -destination 'platform=macOS'
```

See [development and validation](MODERNIZATION.md) for full local checks and release instructions. Keep private OCR images, manifests, and reports under the ignored `local-fixtures/` directory. See the [example manifest](local-fixtures.example.json) and [regression tests](Tests/BondScannerTests/PrivateOCRRegressionTests.swift).

[MIT License](LICENSE)
