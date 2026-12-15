import XCTest
@testable import Ready2Record

@MainActor
final class RecordingLocationTests: XCTestCase {
    func testStorageSelectionAndRecovery() async throws {
        try await RecordingLocationChecks.run()
    }
}
