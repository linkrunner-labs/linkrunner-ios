import XCTest
@testable import LinkrunnerKit

final class RepeatedCallQueueTests: XCTestCase {

    private final class World: @unchecked Sendable {
        @Synchronized var now: Int64 = 1_800_000_000_000
        @Synchronized var installedAt: Int64 = 0
        @Synchronized var status = 200
        @Synchronized var project = "project"
        @Synchronized var sent: [String] = []
    }

    private let world = World()
    private var dir: URL!
    private var store: EventQueueStore!
    private var suite: String!
    private var defaults: UserDefaults!
    private var calls: RepeatedCallQueue!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("q.sqlite"), world = self.world
        store = EventQueueStore(fileURL: { file }, project: { CurrentProject.id(token: world.project) })
        suite = "push-token-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        calls = makeCalls()
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeCalls() -> RepeatedCallQueue {
        let world = self.world
        return RepeatedCallQueue(store: store, sent: SentCalls(defaults: defaults, clock: { world.now }), installedAt: { world.installedAt })
    }

    private func set(_ token: String, install: String = "install") {
        queue(.pushToken, ["push_token": token], install: install)
    }

    private func queue(_ kind: QueuedRequestKind, _ data: SendableDictionary, install: String = "install") {
        let body = data.merging(["platform": "IOS", "install_instance_id": install, "device_data": ["t": UUID().uuidString]]) { a, _ in a }
        let insert = { _ = self.store.insert(kind: kind.rawValue, payload: LinkrunnerSDK.queuePayload(for: body)!,
                                             priority: EventQueueStore.priorityHigh, now: Int64(Date().timeIntervalSince1970 * 1000)) }
        guard let call = RepeatedCall(kind: kind) else { return insert() }
        calls.queueIfNeeded(call, body: body, projectToken: world.project, insert: insert)
    }

    private func user(_ name: String) { queue(.setUserData, ["user_data": ["id": "1", "name": name, "is_first_time_user": true, "n": 1.5] as SendableDictionary]) }
    private func clevertap(_ id: String) { queue(.integrations, ["integration_info": ["clevertap_id": id] as SendableDictionary]) }

    private func drain() async {
        let world = self.world, calls = self.calls!
        let gate = InitGate(defaults: defaults)
        gate.markSent(installId: "install")
        let sender = RequestQueueSender(
            store: store,
            gate: gate,
            transport: { _, body in
                let status = world.status
                let data = (body["user_data"] ?? body["integration_info"]) as? [String: Any]
                let label = (body["push_token"] ?? data?["name"] ?? data?["clevertap_id"] ?? body["user_id"]) as? String
                if status == 200 { world.$sent.withLock { $0.append(label ?? "") } }
                return QueueAnswer(status: status)
            },
            tokenProvider: { world.project },
            installIdProvider: { "install" },
            onSent: { kind, body in calls.onAccepted(kind, body: body) },
            serverPause: ServerPause(defaults: defaults),
            config: .init(minIntervalMs: 0, backoffBaseMs: 20, backoffMaxMs: 200, initWaitMs: 300, gatePollMs: 20)
        )
        await sender.kick()
        await sender.waitUntilIdle()
    }

    func testUnchangedTokenIsSentOnceAcrossRestarts() async {
        for _ in 0..<10 {
            set("a")
            await drain()
            calls = makeCalls()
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
        world.now += RepeatedCall.pushToken.resendAfterMs - 1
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
        let saved = defaults.string(forKey: SentCalls.sentKey(.pushToken))
        XCTAssertEqual(saved?.count, 64)
        XCTAssertFalse(saved?.contains("apns-token") ?? true)
    }

    func testNewestIsTheLastSavedRowOfItsKind() throws {
        set("a"); set("b")
        store.insert(kind: QueuedRequestKind.event.rawValue, payload: "{}", priority: 1, now: 1)
        XCTAssertTrue(try store.newest(kinds: [QueuedRequestKind.pushToken.rawValue])!.payload.contains("\"b\""))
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
        calls = makeCalls()
        set("a")
        XCTAssertEqual(store.count(), 1)
    }

    func testUnchangedUserDataAndIntegrationsAreSentOnce() async {
        for _ in 0..<5 {
            user("A"); clevertap("ct")
            await drain()
            calls = makeCalls()
        }
        XCTAssertEqual(world.sent, ["A", "ct"])
    }

    func testUserDataChangedAndChangedBackIsSentInOrder() async {
        for name in ["A", "A", "B", "B", "A", "A"] { user(name) }
        XCTAssertEqual(store.count(), 3)
        await drain()
        XCTAssertEqual(world.sent, ["A", "B", "A"])
    }

    func testUserDataAndIntegrationsAreSentAgainAfterADay() async {
        user("A"); clevertap("ct"); await drain()
        world.now += 24 * 60 * 60 * 1000 - 1
        user("A"); clevertap("ct"); await drain()
        XCTAssertEqual(world.sent, ["A", "ct"])
        world.now += 1
        user("A"); clevertap("ct"); await drain()
        XCTAssertEqual(world.sent, ["A", "ct", "A", "ct"])
    }

    func testEveryCallOfANewInstallIsSentOnItsFirstDay() async {
        world.installedAt = world.now
        for _ in 0..<3 { user("A"); clevertap("ct"); set("token"); await drain() }
        XCTAssertEqual(world.sent, ["A", "ct", "token", "A", "ct", "A", "ct"])
        world.now += 24 * 60 * 60 * 1000
        for _ in 0..<3 { user("A"); await drain() }
        XCTAssertEqual(world.sent.count, 8)
    }

    func testSignupOrANewUserIdSendsUserDataAgain() async {
        user("A"); await drain()
        queue(.setCustomerUserId, ["user_id": "2"]); await drain()
        user("A"); await drain()
        queue(.signup, ["user_data": ["id": "1", "name": "S"] as SendableDictionary])
        user("A"); user("A"); await drain()
        XCTAssertEqual(world.sent, ["A", "2", "A", "S", "A"])
    }

    func testADeepLinkSendsUserDataAndIntegrationsAgainButNotThePushToken() async {
        user("A"); clevertap("ct"); set("token"); await drain()
        calls.onDeeplink()
        user("A"); clevertap("ct"); set("token"); await drain()
        XCTAssertEqual(world.sent, ["A", "ct", "token", "A", "ct"])
    }
}
