import XCTest

final class TrackWriterConversionTests: XCTestCase {
    func testInterleavedSignal() throws {
        try AudioConversionChecks.verifyConversion(layout: .interleaved, silent: false)
    }

    func testInterleavedSilence() throws {
        try AudioConversionChecks.verifyConversion(layout: .interleaved, silent: true)
    }

    func testPlanarSignal() throws {
        try AudioConversionChecks.verifyConversion(layout: .planar, silent: false)
    }

    func testPlanarSilence() throws {
        try AudioConversionChecks.verifyConversion(layout: .planar, silent: true)
    }

    func testInvalidLayoutsAreRejected() throws {
        try AudioConversionChecks.verifyInvalidLayouts()
    }

    func testProductionWriterEncodesDecodableAudio() async throws {
        _ = try await AudioConversionChecks.verifyWriter()
    }
}
