import XCTest

final class AudioDriftTests: XCTestCase {
    func testLongSourceClocksAndGaps() throws { try AudioDriftChecks.timeline() }
    func testBackpressureAndFinish() async throws { try await AudioDriftChecks.backpressure() }
    func testResamplingBoundaries() async throws { try await AudioDriftChecks.segmentBoundaries() }
    func testTwoSourceMix() async throws { try await AudioDriftChecks.mixedSources() }
    func testEncodedMarkersAfterExport() async throws { try await AudioDriftChecks.export() }
}
