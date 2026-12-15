import XCTest

final class MicFormatNormalizerTests: XCTestCase {
    func testSourceClockPreserved() throws { try MicNormalizationChecks.verifySourceTimestamps() }
    func testMonoPassthrough() async throws { try await MicNormalizationChecks.verifyMonoPassthrough() }
    func testThreeChannelsToMono() async throws { try await MicNormalizationChecks.verifyThreeChannelsToMono() }
    func testOneToThreeChannelSwitch() async throws { try await MicNormalizationChecks.verifyOneToThreeSwitch() }
    func testThreeToOneChannelSwitch() async throws { try await MicNormalizationChecks.verifyThreeToOneSwitch() }
    func testSampleRateSwitch() async throws { try await MicNormalizationChecks.verifySampleRateSwitch() }
    func testTimestampsStayMonotonic() async throws { try await MicNormalizationChecks.verifyTimestampsStayMonotonic() }
}
