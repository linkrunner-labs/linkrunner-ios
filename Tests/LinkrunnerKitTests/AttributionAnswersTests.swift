import XCTest
@testable import LinkrunnerKit

final class AttributionAnswersTests: XCTestCase {

    private final class World: @unchecked Sendable {
        @Synchronized var onScreen = true
        @Synchronized var open = 0
        @Synchronized var now: Int64 = 0
        @Synchronized var fetches = 0
        @Synchronized var source = "ORGANIC"
        @Synchronized var fails = false
        @Synchronized var beforeAnswer: (@Sendable () -> Void)?
    }

    private let world = World()
    private let suite = "attribution-answers-tests"
    private var defaults: UserDefaults!
    private let day = AttributionAnswers.settledAfterMs

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func make(delayMs: UInt64 = 20) -> AttributionAnswers {
        let world = self.world
        return AttributionAnswers(
            defaults: defaults,
            isOnScreen: { world.onScreen },
            currentOpen: { world.open },
            clock: { world.now },
            refreshDelayMs: { delayMs }
        )
    }

    private func get(_ answers: AttributionAnswers, key: String = "k") async throws -> String {
        let world = self.world
        let data = try await answers.get(key: key, installedAt: 0) {
            world.$fetches.withLock { $0 += 1 }
            world.beforeAnswer?()
            if world.fails { throw URLError(.timedOut) }
            return ["attribution_source": world.source, "campaign_data": ["id": "c1", "name": "n", "type": "INORGANIC"], "deeplink": NSNull()]
        }
        return try LRAttributionDataResponse(dictionary: data).attributionSource
    }

    private func settle() async { try? await Task.sleep(nanoseconds: 200_000_000) }

    func testTwentyBackgroundReadsAskOnce() async throws {
        world.onScreen = false
        for _ in 0..<20 { _ = try await get(make()) }
        XCTAssertEqual(world.fetches, 1)
    }

    func testOnScreenInTheFirstDayAsksTheServerEveryTime() async throws {
        world.now = day - 1
        _ = try await get(make())
        world.source = "META"
        let answer = try await get(make())
        XCTAssertEqual(answer, "META")
        XCTAssertEqual(world.fetches, 2)
    }

    func testAfterADayTheSavedAnswerIsUsedAndRefreshedOncePerOpen() async throws {
        world.now = day
        let answers = make()
        _ = try await get(answers)
        world.source = "META"
        let saved = try await get(answers)
        _ = try await get(answers)
        XCTAssertEqual(saved, "ORGANIC")
        await settle()
        XCTAssertEqual(world.fetches, 2)
        let refreshed = try await get(answers)
        XCTAssertEqual(refreshed, "META")
        await settle()
        XCTAssertEqual(world.fetches, 2)
        world.open += 1
        _ = try await get(answers)
        await settle()
        XCTAssertEqual(world.fetches, 3)
    }

    func testAnAnswerFromTheFirstDayIsAskedForAgainOnTheNextOpenHoweverLate() async throws {
        world.now = 60_000
        let answers = make()
        _ = try await get(answers)
        world.now = 3 * day
        world.open += 1
        world.source = "META"
        let answer = try await get(answers)
        XCTAssertEqual(answer, "META")
        _ = try await get(answers)
        XCTAssertEqual(world.fetches, 2)
    }

    func testLeavingBeforeTheDelayEndsSkipsTheRefresh() async throws {
        world.now = day
        let answers = make(delayMs: 60)
        _ = try await get(answers)
        _ = try await get(answers)
        world.onScreen = false
        world.open += 1
        await settle()
        XCTAssertEqual(world.fetches, 1)
    }

    func testAFailedReadIsNotSaved() async throws {
        world.onScreen = false
        world.fails = true
        do { _ = try await get(make()); XCTFail("expected an error") } catch {}
        world.fails = false
        let answer = try await get(make())
        XCTAssertEqual(answer, "ORGANIC")
        XCTAssertEqual(world.fetches, 2)
    }

    func testAnotherKeyOrAClearAsksAgain() async throws {
        world.onScreen = false
        let answers = make()
        _ = try await get(answers)
        _ = try await get(answers, key: "other")
        XCTAssertEqual(world.fetches, 2)
        answers.clear()
        _ = try await get(answers, key: "other")
        XCTAssertEqual(world.fetches, 3)
    }

    func testAnAnswerAskedForBeforeAClearIsNotSaved() async throws {
        world.onScreen = false
        let answers = make()
        world.beforeAnswer = { answers.clear() }
        _ = try await get(answers)
        world.beforeAnswer = nil
        _ = try await get(answers)
        XCTAssertEqual(world.fetches, 2)
    }

    func testAClearCancelsTheRefreshThatWasWaiting() async throws {
        world.now = day
        let answers = make(delayMs: 60)
        _ = try await get(answers)
        _ = try await get(answers)
        answers.clear()
        await settle()
        XCTAssertEqual(world.fetches, 1)
        XCTAssertNil(defaults.data(forKey: AttributionAnswers.answerKey))
    }
}
