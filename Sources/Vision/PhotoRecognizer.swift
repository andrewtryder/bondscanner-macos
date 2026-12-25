import Foundation

struct OCRJobContext: Sendable {
    let id: String
    let originalURL: URL
    let automatic: Bool
    let focusIssueDate: Bool
    let recentIssueDates: [(month: String, year: String)]
    let captureRequestedAt: TimeInterval
    let enqueuedAt: TimeInterval
    var bracketedExposures: [(biasEV: Float, url: URL, relativePath: String)] = []
}

struct ExposureReading: Sendable {
    let biasEV: Float
    let record: BondRecord
    let photoRel: String
}

struct PhotoReading: Sendable {
    let record: BondRecord
    let rectified: Bool
    let processedJPEG: Data?
    let alternates: [ExposureReading]
}

protocol PhotoRecognizing: Sendable {
    func recognize(_ job: OCRJobContext) async throws -> PhotoReading
    func reprocess(_ url: URL) async throws -> BondRecord
}

/// One active Vision pass per service. Each exposure releases its temporary
/// pixel buffers before the next one starts. Original files remain untouched.
actor PhotoRecognizer: PhotoRecognizing {
    func recognize(_ job: OCRJobContext) throws -> PhotoReading {
        let baseline = try read(job.originalURL, context: job)
        var alternates: [ExposureReading] = []
        for exposure in job.bracketedExposures {
            try Task.checkCancellation()
            do {
                let result = try read(exposure.url, context: job, encode: false)
                alternates.append(ExposureReading(biasEV: exposure.biasEV, record: result.record, photoRel: exposure.relativePath))
            } catch is ReviewError {
                // A missing optional exposure must not invalidate a readable baseline.
                ScanLog.shared.write("Skipping unreadable bracket photo")
            }
        }
        try Task.checkCancellation()
        return PhotoReading(record: baseline.record, rectified: baseline.rectified, processedJPEG: baseline.processedJPEG, alternates: alternates)
    }

    func reprocess(_ url: URL) throws -> BondRecord {
        try read(url, context: nil, encode: false).record
    }

    private func read(_ url: URL, context: OCRJobContext?, encode: Bool = true) throws -> PhotoReading {
        try Task.checkCancellation()
        return try autoreleasepool {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ReviewError.photoFileNotFound("Saved photo is missing.")
            }
            guard let image = cgImageFromFile(url) else {
                throw ReviewError.ocrFailed("Could not decode photograph image")
            }
            let result = scanImage(image, focusIssueDate: context?.focusIssueDate ?? false, recentIssueDates: context?.recentIssueDates ?? [])
            try Task.checkCancellation()
            return PhotoReading(record: result.record, rectified: result.rectified, processedJPEG: encode ? jpegData(result.image) : nil, alternates: [])
        }
    }
}
