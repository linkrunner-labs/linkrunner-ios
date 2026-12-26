import XCTest
@testable import LinkrunnerKit

final class AppOpenGateTests: XCTestCase {

    private final class World: @unchecked Sendable {
        @Synchronized var onScreen = false
        @Synchronized var checks = 0
        @Synchronized var now: Int64 = 1_000_000
        @Synchronized var saves = true
        @Synchronized var sent: [(token: String, flag: Bool?)] = []
    }

    private let world = World()

    private func makeGate() -> AppOpenGate {
        let world = self.world
        return AppOpenGate(
            readOnScreen: {
                world.$checks.withLock { $0 += 1 }
                return world.onScreen
            },
            clock: { world.now }
        )
    }

    @discardableResult
    private func initialize(_ gate: AppOpenGate, _ token: String = "t", disableIdfa: Bool = false, firstInit: Bool = false) async -> AppOpenGate.Outcome {
        let world = self.world
        return await gate.submit(AppOpenGate.Request(token: token, disableIdfa: disableIdfa), firstInit: firstInit) { flag in
            guard world.saves else { return false }
            world.$sent.withLock { $0.append((token, flag)) }
            return true
        }
    }

    private func open(_ gate: AppOpenGate) async {
        world.onScreen = true
        gate.onAppShown()
        await settle()
    }

    private func leave(_ gate: AppOpenGate) {
        world.onScreen = false
        gate.onAppLeft()
    }

    private func settle() async { try? await Task.sleep(nanoseconds: 100_000_000) }

    func testTwentyBackgroundStartsSendNothing() async {
        for _ in 0..<20 {
            let outcome = await initialize(makeGate())
            XCTAssertEqual(outcome, .waiting)
        }
        XCTAssertEqual(world.sent.count, 0)
    }

    func testAWaitingInitGoesOutOnceWhenTheAppIsOpened() async {
        let gate = makeGate()
        await initialize(gate, "old")
        await initialize(gate, "new")
        world.now += 60_000
        await open(gate)
        gate.onAppShown()
        await settle()
        XCTAssertEqual(world.sent.map(\.token), ["new"])
        XCTAssertEqual(world.sent.first?.flag, true)
    }

    func testANormalLaunchIsNotABackgroundStart() async {
        let gate = makeGate()
        let outcome = await initialize(gate)
        XCTAssertEqual(outcome, .waiting)
        world.now += 300
        await open(gate)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(world.sent.first?.flag, false)
    }

    func testAnOpenOnScreenSendsStraightAwayAndOnlyOnce() async {
        world.onScreen = true
        let gate = makeGate()
        let first = await initialize(gate)
        let second = await initialize(gate)
        XCTAssertEqual([first, second], [.sent, .alreadySent])
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(world.sent.first?.flag, false)
    }

    func testParallelCallsSendOne() async {
        world.onScreen = true
        let gate = makeGate()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<50 { group.addTask { await self.initialize(gate) } }
        }
        XCTAssertEqual(world.sent.count, 1)
    }

    func testChangedSettingsSendInTheSameOpen() async {
        world.onScreen = true
        let gate = makeGate()
        await initialize(gate, "a")
        await initialize(gate, "b")
        await initialize(gate, "b", disableIdfa: true)
        XCTAssertEqual(world.sent.count, 3)
    }

    func testComingBackAfterLeavingSendsAgain() async {
        let gate = makeGate()
        await open(gate)
        await initialize(gate)
        leave(gate)
        let background = await initialize(gate)
        XCTAssertEqual(background, .waiting)
        XCTAssertEqual(world.sent.count, 1)
        await open(gate)
        XCTAssertEqual(world.sent.count, 2)
    }

    func testTheFirstInitAfterInstallIsSentFromTheBackgroundWithoutACheck() async {
        let outcome = await initialize(makeGate(), firstInit: true)
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(world.checks, 0)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertNil(world.sent.first?.flag)
    }

    func testAnAppShownWhileTheCheckRunsIsNotMissed() async {
        let world = self.world
        var gate: AppOpenGate!
        gate = AppOpenGate(readOnScreen: { [unowned self] in
            self.shownDuringCheck?()
            return false
        }, clock: { world.now })
        shownDuringCheck = { gate.onAppShown() }
        let outcome = await initialize(gate)
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(world.sent.first?.flag, false)
    }
    private var shownDuringCheck: (() -> Void)?

    func testAFailedSaveKeepsTheWaitingInitForTheNextOpen() async {
        let gate = makeGate()
        await initialize(gate)
        world.saves = false
        await open(gate)
        XCTAssertEqual(world.sent.count, 0)
        world.saves = true
        leave(gate)
        await open(gate)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testACancelledCallerStillSavesAndDoesNotBlockTheNext() async {
        world.onScreen = true
        let gate = makeGate()
        let task = Task { await self.initialize(gate, "a") }
        task.cancel()
        _ = await task.value
        await initialize(gate, "b")
        XCTAssertEqual(world.sent.map(\.token), ["a", "b"])
    }
}
