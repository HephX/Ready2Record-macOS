import XCTest
final class CallSessionTests: XCTestCase {
    func testStateMachine() throws { try CallSessionChecks.stateMachine() }
    func testNativeClassification() throws { try CallSessionChecks.classification() }
    @MainActor func testControllerRaces() async throws { try await CallSessionChecks.controller() }
}
