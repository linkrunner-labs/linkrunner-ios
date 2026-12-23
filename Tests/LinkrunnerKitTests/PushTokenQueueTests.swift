import XCTest
@testable import LinkrunnerKit

final class PushTokenQueueTests: XCTestCase {

    private final class World: @unchecked Sendable {
        @Synchronized var now: Int64 = 1_000_000
        @Synchronized var status = 200
        @Synchronized var project = "project"
        @Synchronized var sent: [String] = []
    }

    private let world = World()
    private var dir: URL!
    private var store: EventQueueStore!
    private var suite: String!
    private var defaults: UserDefaults!
    private var tokens: PushTokenQueue!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("q.sqlite"), world = self.world
        store = EventQueueStore(fileURL: { file }, project: { CurrentProject.id(token: world.project) })
        suite = "push-token-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        tokens = makeTokens()
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeTokens() -> PushTokenQueue {
        let world = self.world
        return PushTokenQueue(store: store, sent: SentPushToken(defaults: defaults, clock: { world.now }))
    }

    private func set(_ token: String, install: String = "install") {
        let body: SendableDictionary = ["push_token": token, "platform": "IOS", "install_instance_id": install]
        tokens.queueIfNeeded(body, projectToken: world.project) {
            store.insert(kind: QueuedRequestKind.pushToken.rawValue, payload: LinkrunnerSDK.queuePayload(for: body)!,
                         priority: EventQueueStore.priorityHigh, now: Int64(Date().timeIntervalSince1970 * 1000))
        }
    }

    private func drain() async {
        let world = self.world, tokens = self.tokens!
        let gate = InitGate(defaults: defaults)
        gate.markSent(installId: "install")
        let sender = RequestQueueSender(
            store: store,
            gate: gate,
            transport: { _, body in
                let status = world.status
                if status == 200 { world.$sent.withLock { $0.append(body["push_token"] as? String ?? "") } }
                return (status, nil)
            },
            tokenProvider: { world.project },
            installIdProvider: { "install" },
            onSent: { kind, body in if kind == .pushToken { tokens.onSent(body) } },
            config: .init(minIntervalMs: 0, backoffBaseMs: 20, backoffMaxMs: 200, initWaitMs: 300, gatePollMs: 20)
        )
        await sender.kick()
        await sender.waitUntilIdle()
    }

    func testUnchangedTokenIsSentOnceAcrossRestarts() async {
        for _ in 0..<10 {
            set("a")
            await drain()
            tokens = makeTokens()
        }
        XCTAssertEqual(world.sent, ["a"])
    }

    func testAToBAndBackToASendsAllThree() async {
        for token in ["a", "b", "a"] { set(token); await drain() }
        XCTAssertEqual(world.sent, ["a", "b", "a"])
    }

    func testAToBAndBackToAWhileOfflineStillEndsOnA() async {
        set("a"); await drain()
        set("b"); set("a"); set("a")
        XCTAssertEqual(store.count(), 2)
        await drain()
        XCTAssertEqual(world.sent, ["a", "b", "a"])
    }

    func testRepeatsWhileOfflineSaveOneRow() async {
        for _ in 0..<10 { set("a") }
        XCTAssertEqual(store.count(), 1)
        await drain()
        XCTAssertEqual(world.sent, ["a"])
    }

    func testCallsAtTheSameTimeSaveOneRow() {
        DispatchQueue.concurrentPerform(iterations: 50) { _ in set("a") }
        XCTAssertEqual(store.count(), 1)
    }

    func testARejectedTokenIsTriedAgain() async {
        world.status = 400
        set("a"); await drain()
        world.status = 200
        set("a"); await drain()
        XCTAssertEqual(world.sent, ["a"])
    }

    func testSentAgainAfterSevenDaysOrAClockMovedBack() async {
        set("a"); await drain()
        world.now += SentPushToken.resendAfterMs - 1
        set("a"); await drain()
        XCTAssertEqual(world.sent, ["a"])
        world.now += 1
        set("a"); await drain()
        XCTAssertEqual(world.sent, ["a", "a"])
        world.now -= 1
        set("a"); await drain()
        XCTAssertEqual(world.sent, ["a", "a", "a"])
    }

    func testAnotherProjectOrInstallGetsTheToken() async {
        set("a"); await drain()
        world.project = "project-2"
        set("a"); await drain()
        set("a", install: "install-2"); await drain()
        XCTAssertEqual(world.sent, ["a", "a", "a"])
    }

    func testOnlyAHashIsSaved() async {
        set("apns-token"); await drain()
        let saved = defaults.string(forKey: SentPushToken.sentKey)
        XCTAssertEqual(saved?.count, 64)
        XCTAssertFalse(saved?.contains("apns-token") ?? true)
    }

    func testNewestIsTheLastSavedRowOfItsKind() throws {
        set("a"); set("b")
        store.insert(kind: QueuedRequestKind.event.rawValue, payload: "{}", priority: 1, now: 1)
        XCTAssertTrue(try store.newest(kind: QueuedRequestKind.pushToken.rawValue)!.payload.contains("\"b\""))
        XCTAssertTrue(store.first()!.payload.contains("\"a\""))
    }

    func testAnotherProjectGetsTheTokenWhileTheFirstRowIsStillThere() {
        set("a")
        world.project = "project-2"
        set("a"); set("a")
        XCTAssertEqual(store.count(), 1)
        world.project = "project"
        XCTAssertEqual(store.count(), 1)
    }

    func testAQueueThatCannotBeReadSendsTheToken() async {
        set("a"); await drain()
        store = EventQueueStore(fileURL: nil)
        tokens = makeTokens()
        set("a")
        XCTAssertEqual(store.count(), 1)
    }
}
