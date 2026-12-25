@testable import BondScanner
import Foundation

// Let existing synthetic fixtures exercise the same record-only reconciliation
// path as saved photographs without retaining alternate pixels in the app.
extension MultiExposureOCREvaluator {
    static func evaluate(
        baselineResult: OCRResult,
        baselinePhotoRel: String,
        bracketedResults: [(biasEV: Float, result: OCRResult, photoRel: String)],
        baseRecord: BondRecord
    ) -> EvaluationResult {
        evaluateReadings(
            baselineResult: baselineResult.record,
            baselinePhotoRel: baselinePhotoRel,
            bracketedResults: bracketedResults.map { ExposureReading(biasEV: $0.biasEV, record: $0.result.record, photoRel: $0.photoRel) },
            baseRecord: baseRecord
        )
    }
}

extension BondScannerApp {
    func applyMultiExposureOCR(
        baselineResult: OCRResult,
        baselinePhotoRel: String,
        bracketedResults: [(biasEV: Float, result: OCRResult, photoRel: String)],
        to id: String,
        automatic: Bool = false
    ) {
        let reading = PhotoReading(
            record: baselineResult.record,
            rectified: baselineResult.rectified,
            processedJPEG: jpegData(baselineResult.image),
            alternates: bracketedResults.map { ExposureReading(biasEV: $0.biasEV, record: $0.result.record, photoRel: $0.photoRel) }
        )
        applyReading(reading, to: id, baselinePhoto: baselinePhotoRel, automatic: automatic, bracketed: true)
    }
}
