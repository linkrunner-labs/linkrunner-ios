import XCTest
@testable import LinkrunnerKit

final class QueueStubURLProtocol: URLProtocol {
    struct Sent {
        let path: String
        let body: [String: Any]
        let at: Date
    }
    enum Reply {
        case status(Int, [String: Any], headers: [String: String] = [:])
        case error(URLError.Code)
    }

    private static let lock = NSLock()
    private static var _sent: [Sent] = []
    private static var _handler: (String, [String: Any]) -> Reply = { _, _ in .status(200, ["status": 200]) }

    static var sent: [Sent] { lock.lock(); defer { lock.unlock() }; return _sent }
    static func reset(_ handler: @escaping (String, [String: Any]) -> Reply) {
        lock.lock(); defer { lock.unlock() }
        _sent = []
        _handler = handler
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.bodyData(request).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self._sent.append(Sent(path: path, body: body, at: Date()))
        let reply = Self._handler(path, body)
        Self.lock.unlock()

        switch reply {
        case .status(let code, let json, let headers):
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: json)) ?? Data())
            client?.urlProtocolDidFinishLoading(self)
        case .error(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        }
    }

    override func stopLoading() {}

    private static func bodyData(_ request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

private final class SteppingClock: @unchecked Sendable {
    @Synchronized private var offset: Int64 = 0
    var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) + offset }
    func moveBackAnHour() { if offset == 0 { offset = -3_600_000 } }
}

private final class ExpiringClock: @unchecked Sendable {
    @Synchronized private var offset: Int64 = 0
    var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) + offset }
    func expire() { offset = EventQueueStore.ttlMs + 60_000 }
}

final class RequestQueueSenderTests: XCTestCase {

    private var dir: URL!
    private var store: EventQueueStore!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var session: URLSession!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = EventQueueStore(fileURL: dir.appendingPathComponent("q.sqlite"))
        suiteName = "lr-queue-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QueueStubURLProtocol.self]
        session = URLSession(configuration: config)
        QueueStubURLProtocol.reset { _, _ in .status(200, ["status": 200]) }
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeSender(
        token: String? = "tok_123",
        config: RequestQueueSender.Config = .init(minIntervalMs: 0, backoffBaseMs: 20, backoffMaxMs: 200, initWaitMs: 300, gatePollMs: 20),
        responses: ResponseLog? = nil,
        clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        firstInitPending: @escaping @Sendable () -> Bool = { false }
    ) -> (RequestQueueSender, InitGate) {
        let gate = InitGate(defaults: defaults)
        let session = self.session!
        let transport: RequestQueueSender.Transport = { endpoint, body in
            var request = URLRequest(url: URL(string: "https://api.linkrunner.io" + endpoint)!)
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await session.data(for: request)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? SendableDictionary
            let http = response as! HTTPURLResponse
            return QueueAnswer(status: http.statusCode, json: json, retryAfterMs: RetryAfter.ms(from: http))
        }
        let sender = RequestQueueSender(
            store: store,
            gate: gate,
            transport: transport,
            tokenProvider: { token },
            installIdProvider: { "install_1" },
            onResponses: { kind, answers in answers.forEach { responses?.append(kind, $0) } },
            clock: clock,
            firstInitPending: firstInitPending,
            serverPause: ServerPause(defaults: defaults),
            config: config
        )
        return (sender, gate)
    }

    private func enqueue(_ kind: QueuedRequestKind, _ body: [String: Any], priority: Int = 1) {
        let payload = LinkrunnerSDK.queuePayload(for: body)!
        store.insert(kind: kind.rawValue, payload: payload, priority: priority, now: Int64(Date().timeIntervalSince1970 * 1000))
    }

    private func markInitSent() {
        InitGate(defaults: defaults).markSent(installId: "install_1")
    }

    func testSendsInFifoOrderWithTokenInjectedButNotStored() async {
        markInitSent()
        enqueue(.event, ["token": "should_not_store", "event_name": "a"])
        enqueue(.signup, ["user_data": ["id": "u1"]], priority: 0)
        enqueue(.event, ["event_name": "b"])
        XCTAssertFalse(store.first()!.payload.contains("should_not_store"))

        let (sender, _) = makeSender()
        await sender.kick()
        await sender.waitUntilIdle()

        let sent = QueueStubURLProtocol.sent
        XCTAssertEqual(sent.map(\.path), ["/api/client/capture-event", "/api/client/trigger", "/api/client/capture-event"])
        XCTAssertEqual(sent.map { $0.body["event_name"] as? String }, ["a", nil, "b"])
        XCTAssertTrue(sent.allSatisfy { $0.body["token"] as? String == "tok_123" })
        XCTAssertEqual(store.count(), 0)
    }

    func testInitIsSentBeforeEarlierRowsOnFreshInstall() async {
        enqueue(.event, ["event_name": "early"])
        enqueue(.initialize, ["install_instance_id": "install_1"], priority: 0)
        enqueue(.event, ["event_name": "late"])

        let (sender, gate) = makeSender()
        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.map(\.path).first, "/api/client/init")
        XCTAssertEqual(QueueStubURLProtocol.sent.compactMap { $0.body["event_name"] as? String }, ["early", "late"])
        XCTAssertTrue(gate.isSent(installId: "install_1"))
    }

    func testRowsWaitForMissingInitThenReleaseAfterTimeout() async {
        enqueue(.event, ["event_name": "a"])
        let (sender, gate) = makeSender()

        let start = Date()
        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.28)
        XCTAssertEqual(QueueStubURLProtocol.sent.count, 1)
        XCTAssertTrue(gate.isOpen(installId: "install_1"))
        XCTAssertFalse(gate.isSent(installId: "install_1"))
    }

    func testRowsKeepWaitingWhileAFirstInitIsNotSavedYet() async {
        enqueue(.event, ["event_name": "early"])
        let (sender, _) = makeSender(firstInitPending: { true })
        await sender.kick()
        try? await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertTrue(QueueStubURLProtocol.sent.isEmpty)

        enqueue(.initialize, ["install_instance_id": "install_1"], priority: 0)
        await sender.kick()
        await sender.waitUntilIdle()
        XCTAssertEqual(QueueStubURLProtocol.sent.map(\.path), ["/api/client/init", "/api/client/capture-event"])
    }

    func testAClockMovedBackDoesNotStopTheQueue() async {
        markInitSent()
        enqueue(.event, ["event_name": "a"])
        enqueue(.event, ["event_name": "b"])
        let clock = SteppingClock()
        QueueStubURLProtocol.reset { _, _ in clock.moveBackAnHour(); return .status(200, [:]) }
        let (sender, _) = makeSender(config: .init(minIntervalMs: 50, backoffBaseMs: 20, backoffMaxMs: 200, initWaitMs: 300, gatePollMs: 20), clock: { clock.now })
        let start = Date()
        await sender.kick()
        await sender.waitUntilIdle()
        XCTAssertEqual(QueueStubURLProtocol.sent.count, 2)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testInitRetriesAndHoldsEventsWhileOffline() async {
        var initCalls = 0
        QueueStubURLProtocol.reset { path, _ in
            if path == "/api/client/init" {
                initCalls += 1
                return initCalls < 3 ? .error(.notConnectedToInternet) : .status(200, [:])
            }
            return .status(200, [:])
        }
        enqueue(.initialize, ["install_instance_id": "install_1"], priority: 0)
        enqueue(.event, ["event_name": "a"])

        let (sender, _) = makeSender()
        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.map(\.path),
                       ["/api/client/init", "/api/client/init", "/api/client/init", "/api/client/capture-event"])
    }

    func testRequestsArePaced() async {
        markInitSent()
        for i in 0..<6 { enqueue(.event, ["event_name": "e\(i)"]) }
        let (sender, _) = makeSender(config: .init(minIntervalMs: 100, backoffBaseMs: 20, backoffMaxMs: 200, initWaitMs: 300, gatePollMs: 20))

        await sender.kick()
        await sender.waitUntilIdle()

        let times = QueueStubURLProtocol.sent.map(\.at)
        XCTAssertEqual(times.count, 6)
        // The pace is kept between sends, so one slow arrival makes the next gap look short; the whole run cannot be.
        XCTAssertGreaterThanOrEqual(times.last?.timeIntervalSince(times[0]) ?? 0, 0.3)
    }

    func testRetriesServerErrorsRateLimitsAndNetworkErrors() async {
        markInitSent()
        var calls = 0
        QueueStubURLProtocol.reset { _, _ in
            calls += 1
            switch calls {
            case 1: return .status(503, [:])
            case 2: return .status(429, [:])
            case 3: return .error(.timedOut)
            case 4: return .status(408, [:])
            default: return .status(200, [:])
            }
        }
        enqueue(.event, ["event_name": "a"])
        let (sender, _) = makeSender()

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.count, 5)
        XCTAssertEqual(store.count(), 0)
    }

    func testBackoffGrowsBetweenAttempts() async {
        markInitSent()
        var calls = 0
        QueueStubURLProtocol.reset { _, _ in
            calls += 1
            return calls < 4 ? .status(500, [:]) : .status(200, [:])
        }
        enqueue(.event, ["event_name": "a"])
        let (sender, _) = makeSender(config: .init(minIntervalMs: 0, backoffBaseMs: 50, backoffMaxMs: 1_000, initWaitMs: 300, gatePollMs: 20))

        await sender.kick()
        await sender.waitUntilIdle()

        let times = QueueStubURLProtocol.sent.map(\.at)
        XCTAssertEqual(times.count, 4)
        let gaps = zip(times, times.dropFirst()).map { $1.timeIntervalSince($0) }
        XCTAssertGreaterThanOrEqual(gaps[0], 0.045)
        XCTAssertGreaterThanOrEqual(gaps[1], 0.045)
        XCTAssertGreaterThanOrEqual(gaps[2], 0.045)
    }

    func testBackoffIsSpreadUpToALimitThatDoubles() {
        for (attempt, limit) in [(1, Int64(30_000)), (2, 60_000), (4, 240_000), (5, 300_000), (50, 300_000)] {
            let waits = (0..<2_000).map { _ in RequestQueueSender.backoffMs(attempts: attempt, firstInit: false) }
            XCTAssertTrue(waits.allSatisfy { (1_000...limit).contains($0) }, "\(attempt)")
            // Spread over the whole range, so phones that failed together do not come back together.
            for part in 1...10 {
                XCTAssertTrue(waits.contains { (limit * Int64(part - 1) / 10...limit * Int64(part) / 10).contains($0) }, "\(attempt) \(part)")
            }
        }
        XCTAssertTrue((0..<2_000).allSatisfy { _ in (1_000...2_000).contains(RequestQueueSender.backoffMs(attempts: 1, firstInit: true)) })
    }

    func testNothingGoesOutBeforeTheTimeTheServerAskedFor() async {
        markInitSent()
        var calls = 0
        QueueStubURLProtocol.reset { _, _ in
            calls += 1
            return calls == 1 ? .status(429, [:], headers: ["Retry-After": "2"]) : .status(200, [:])
        }
        for name in ["a", "b", "c"] { enqueue(.event, ["event_name": name]) }
        let (first, _) = makeSender()
        await first.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)
        // An app open, and a restart with a new sender, keep to it too.
        await first.kick(resetBackoff: true)
        let (second, _) = makeSender()
        await second.kick(resetBackoff: true)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(QueueStubURLProtocol.sent.count, 1)
        await first.waitUntilIdle()
        await second.waitUntilIdle()
        let times = QueueStubURLProtocol.sent.map(\.at)
        XCTAssertGreaterThanOrEqual(times[1].timeIntervalSince(times[0]), 2)
        XCTAssertEqual(store.count(), 0)
    }

    func testABackgroundTaskIsKeptForShortRetryWaitsOnly() async {
        markInitSent()
        for (waitMs, ends) in [(Int64(19_000), false), (21_000, true)] {
            defaults.removeObject(forKey: ServerPause.untilKey)
            ServerPause(defaults: defaults).start(now: Int64(Date().timeIntervalSince1970 * 1000), waitMs: waitMs)
            enqueue(.capturePayment, ["payment_id": "p"])
            let ended = Counter()
            let (sender, _) = makeSender(config: .init())
            await sender.setIdleHandler { Task { _ = await ended.next() } }
            await sender.kick()
            try? await Task.sleep(nanoseconds: 300_000_000)
            let count = await ended.value
            XCTAssertEqual(count > 0, ends, "\(waitMs)")
        }
    }

    func testTheServersWaitCanBeSixHoursAndEndsWhenTheClockMovesBack() {
        let pause = ServerPause(defaults: defaults), now: Int64 = 1_800_000_000_000, hour: Int64 = 3_600_000
        XCTAssertNil(pause.until(now: now))
        pause.start(now: now, waitMs: 6 * hour)
        XCTAssertEqual(ServerPause(defaults: defaults).until(now: now + 5 * hour), now + 6 * hour)
        XCTAssertEqual(pause.until(now: now - 1_000), now + 6 * hour)
        XCTAssertNil(pause.until(now: now - hour))
        XCTAssertNil(pause.until(now: now + 6 * hour))
    }

    func testEventsAndPaymentsCarryWhenTheyHappenedAndWhenTheyAreSent() async {
        markInitSent()
        let saved = Int64(Date().timeIntervalSince1970 * 1000) - 3_600_000
        for (kind, body) in [
            (QueuedRequestKind.event, ["event_name": "new", "event_timestamp": "2026-01-31T10:15:30.007Z"]),
            (.event, ["event_name": "saved by an older sdk"]),
            (.capturePayment, ["payment_id": "p"]),
            (.setUserData, ["user_data": "u"])
        ] {
            store.insert(kind: kind.rawValue, payload: LinkrunnerSDK.queuePayload(for: body)!, priority: 0, now: saved)
        }
        let (sender, _) = makeSender()
        await sender.kick()
        await sender.waitUntilIdle()

        let bodies = QueueStubURLProtocol.sent.map(\.body)
        XCTAssertEqual(bodies.map { $0["event_timestamp"] as? String },
                       ["2026-01-31T10:15:30.007Z", WireTime.string(saved), WireTime.string(saved), nil])
        XCTAssertEqual(bodies.map { $0["sent_at"] != nil }, [true, true, true, false])
        XCTAssertGreaterThan(bodies[1]["sent_at"] as? String ?? "", WireTime.string(saved + 3_500_000))
    }

    func testTimesAreUTCWithMilliseconds() {
        XCTAssertEqual(WireTime.string(1_769_854_530_007), "2026-01-31T10:15:30.007Z")
        XCTAssertEqual(WireTime.string(1_769_854_530_999), "2026-01-31T10:15:30.999Z")
    }

    func testRetryAfterIsReadAsSecondsOrADate() {
        func ms(_ headers: [String: String]) -> Int64? {
            RetryAfter.ms(from: HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 429, httpVersion: nil, headerFields: headers)!)
        }
        let date = "Wed, 23 Dec 2026 10:00:00 GMT", sixHours: Int64 = 21_600_000
        XCTAssertEqual(ms(["Retry-After": "30"]), 30_000)
        XCTAssertEqual(ms(["retry-after": " 30 "]), 30_000)
        XCTAssertEqual(ms(["Retry-After": "0"]), 1_000)
        XCTAssertEqual(ms(["Retry-After": "-5"]), 1_000)
        XCTAssertEqual(ms(["Retry-After": "\(Int64.max)"]), sixHours)
        XCTAssertEqual(ms(["Date": date, "Retry-After": "Wed, 23 Dec 2026 10:02:00 GMT"]), 120_000)
        XCTAssertEqual(ms(["Date": date, "Retry-After": "Wed, 23 Dec 2026 09:00:00 GMT"]), 1_000)
        XCTAssertEqual(ms(["Date": date, "Retry-After": "Thu, 24 Dec 2026 10:00:00 GMT"]), sixHours)
        for headers in [[:], ["Retry-After": ""], ["Retry-After": "soon"], ["Retry-After": "1.5"]] { XCTAssertNil(ms(headers)) }
    }

    func testClientErrorsDropTheRowAndMoveOn() async {
        markInitSent()
        QueueStubURLProtocol.reset { _, body in
            body["event_name"] as? String == "bad" ? .status(400, [:]) : .status(200, [:])
        }
        enqueue(.event, ["event_name": "bad"])
        enqueue(.event, ["event_name": "good"])
        let (sender, _) = makeSender()

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.compactMap { $0.body["event_name"] as? String }, ["bad", "good"])
        XCTAssertEqual(store.count(), 0)
    }

    func testRejectedInitReleasesTheGate() async {
        QueueStubURLProtocol.reset { path, _ in path == "/api/client/init" ? .status(401, [:]) : .status(200, [:]) }
        enqueue(.initialize, ["install_instance_id": "install_1"], priority: 0)
        enqueue(.event, ["event_name": "a"])
        let (sender, gate) = makeSender()

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.map(\.path), Array(repeating: "/api/client/init", count: 5) + ["/api/client/capture-event"])
        XCTAssertFalse(gate.isSent(installId: "install_1"))
        XCTAssertTrue(gate.isOpen(installId: "install_1"))
    }

    func testSuccessfulResponsesReachTheSkanHandler() async {
        markInitSent()
        let log = ResponseLog()
        enqueue(.event, ["event_name": "a"])
        enqueue(.capturePayment, ["payment_id": "p"], priority: 0)
        let (sender, _) = makeSender(responses: log)

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(log.kinds, [.event, .capturePayment])
        XCTAssertEqual(QueuedRequestKind.event.skanSource, "event")
        XCTAssertEqual(QueuedRequestKind.capturePayment.skanSource, "payment")
        XCTAssertEqual(QueuedRequestKind.signup.skanSource, "signup")
        XCTAssertNil(QueuedRequestKind.setUserData.skanSource)
    }

    func testNothingIsSentWithoutAToken() async {
        markInitSent()
        enqueue(.event, ["event_name": "a"])
        let (sender, _) = makeSender(token: nil)

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertTrue(QueueStubURLProtocol.sent.isEmpty)
        XCTAssertEqual(store.count(), 1)
    }

    func testExpiredRowsAreNotSent() async {
        markInitSent()
        let old = Int64(Date().timeIntervalSince1970 * 1000) - EventQueueStore.ttlMs - 1_000
        store.insert(kind: "event", payload: "{\"event_name\":\"old\"}", priority: 1, now: old)
        enqueue(.event, ["event_name": "fresh"])
        let (sender, _) = makeSender()

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.compactMap { $0.body["event_name"] as? String }, ["fresh"])
    }

    func testARowThatExpiresBetweenTriesIsNotSentAgain() async {
        markInitSent()
        let clock = ExpiringClock()
        QueueStubURLProtocol.reset { _, _ in clock.expire(); return .status(503, [:]) }
        enqueue(.event, ["event_name": "a"])
        let (sender, _) = makeSender(clock: { clock.now })

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.count, 1)
        XCTAssertEqual(store.count(), 0)
    }

    func testAuthTriesAreCountedAcrossRestarts() async {
        markInitSent()
        QueueStubURLProtocol.reset { _, _ in .status(401, [:]) }
        enqueue(.capturePayment, ["payment_id": "p"], priority: 0)
        store.scheduleRetry(id: store.first()!.id, attempts: 4, nextAttemptAt: 0, authFailures: 4)
        store = EventQueueStore(fileURL: dir.appendingPathComponent("q.sqlite"))
        let (sender, _) = makeSender()

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.count, 1)
        XCTAssertEqual(store.count(), 0)
    }
    func testAPaymentSavedForOneProjectIsNeverSentAfterASwitch() async {
        markInitSent()
        let project = CurrentProject(), file = dir.appendingPathComponent("p.sqlite")
        store = EventQueueStore(fileURL: { file }, project: { project.id })
        project.use(token: "tok_a")
        enqueue(.capturePayment, ["payment_id": "a"], priority: 0)
        project.use(token: "tok_b")
        enqueue(.capturePayment, ["payment_id": "b"], priority: 0)

        for token in ["tok_b", "tok_a"] {
            project.use(token: token)
            let (sender, _) = makeSender(token: token)
            await sender.kick()
            await sender.waitUntilIdle()
        }

        let sent = QueueStubURLProtocol.sent
        XCTAssertEqual(sent.map { $0.body["payment_id"] as? String }, ["b", "a"])
        XCTAssertEqual(sent.map { $0.body["token"] as? String }, ["tok_b", "tok_a"])
        XCTAssertFalse(sent.contains { $0.body["project"] != nil })
    }
    func testKickWithResetWakesALongBackoff() async {
        markInitSent()
        var calls = 0
        QueueStubURLProtocol.reset { _, _ in
            calls += 1
            return calls == 1 ? .error(.notConnectedToInternet) : .status(200, [:])
        }
        enqueue(.event, ["event_name": "a"])
        let (sender, _) = makeSender(config: .init(minIntervalMs: 0, backoffBaseMs: 60_000, backoffMaxMs: 60_000, initWaitMs: 300, gatePollMs: 20))

        let start = Date()
        await sender.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)
        await sender.kick(resetBackoff: true)
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.count, 2)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testKickWithResetDuringAFailingSendStillWakesTheBackoff() async {
        markInitSent()
        enqueue(.event, ["event_name": "a"])
        let calls = Counter()
        let transport: RequestQueueSender.Transport = { _, _ in
            if await calls.next() == 1 {
                try await Task.sleep(nanoseconds: 500_000_000)
                throw URLError(.notConnectedToInternet)
            }
            return QueueAnswer(status: 200)
        }
        let sender = RequestQueueSender(
            store: store,
            gate: InitGate(defaults: defaults),
            transport: transport,
            tokenProvider: { "tok_123" },
            installIdProvider: { "install_1" },
            config: .init(minIntervalMs: 0, backoffBaseMs: 60_000, backoffMaxMs: 60_000, initWaitMs: 300, gatePollMs: 20)
        )

        let start = Date()
        await sender.kick()
        try? await Task.sleep(nanoseconds: 100_000_000)
        await sender.kick(resetBackoff: true)
        await sender.waitUntilIdle()

        let total = await calls.value
        XCTAssertEqual(total, 2)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testOfflineFailuresDoNotUseUpTheAuthTries() async {
        markInitSent()
        var calls = 0
        QueueStubURLProtocol.reset { _, _ in
            calls += 1
            if calls <= 10 { return .error(.notConnectedToInternet) }
            return calls < 15 ? .status(403, [:]) : .status(200, [:])
        }
        enqueue(.capturePayment, ["payment_id": "p"])
        let (sender, _) = makeSender()

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.count, 15)
        XCTAssertEqual(store.count(), 0)
    }

    func testARefusedRowIsDroppedAfterFiveAuthErrors() async {
        markInitSent()
        QueueStubURLProtocol.reset { _, _ in .status(403, [:]) }
        enqueue(.event, ["event_name": "a"])
        let (sender, _) = makeSender()

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.count, 5)
        XCTAssertEqual(store.count(), 0)
    }

    func testAnAuthErrorThatClearsLosesNothing() async {
        markInitSent()
        var calls = 0
        QueueStubURLProtocol.reset { _, _ in
            calls += 1
            return calls < 3 ? .status(403, [:]) : .status(200, [:])
        }
        enqueue(.event, ["event_name": "a", "event_id": "id-1"])
        let (sender, _) = makeSender()

        await sender.kick()
        await sender.waitUntilIdle()

        XCTAssertEqual(QueueStubURLProtocol.sent.map { $0.body["event_id"] as? String }, ["id-1", "id-1", "id-1"])
        XCTAssertEqual(store.count(), 0)
    }

    func testRetryClassification() {
        XCTAssertEqual(RequestQueueSender.classify(status: 200, canRetryAuth: false), .sent)
        XCTAssertEqual(RequestQueueSender.classify(status: 201, canRetryAuth: false), .sent)
        XCTAssertEqual(RequestQueueSender.classify(status: 408, canRetryAuth: false), .retry)
        XCTAssertEqual(RequestQueueSender.classify(status: 429, canRetryAuth: false), .retry)
        XCTAssertEqual(RequestQueueSender.classify(status: 502, canRetryAuth: false), .retry)
        XCTAssertEqual(RequestQueueSender.classify(status: 400, canRetryAuth: false), .drop)
        XCTAssertEqual(RequestQueueSender.classify(status: 403, canRetryAuth: false), .drop)
        XCTAssertEqual(RequestQueueSender.classify(status: 401, canRetryAuth: true), .retry)
        XCTAssertEqual(RequestQueueSender.classify(status: 400, canRetryAuth: true), .drop)
        XCTAssertEqual(RequestQueueSender.classify(error: URLError(.notConnectedToInternet)), .retry)
        XCTAssertEqual(RequestQueueSender.classify(error: URLError(.secureConnectionFailed)), .retry)
        XCTAssertEqual(RequestQueueSender.classify(error: URLError(.badURL)), .drop)
        XCTAssertEqual(RequestQueueSender.classify(error: NSError(domain: "x", code: 1)), .drop)
    }

    // MARK: - Batches

    private static let batchPath = "/api/client/capture-event/batch"

    private func track(_ names: String..., install: String = "install_1") {
        for name in names { enqueue(.event, ["event_name": name, "install_instance_id": install]) }
    }

    private static func names(_ body: [String: Any]) -> [String] {
        ((body["events"] as? [[String: Any]]) ?? [body]).compactMap { $0["event_name"] as? String }
    }

    private static func results(_ statuses: [Int?]) -> [String: Any] {
        ["status": 200, "data": ["results": statuses.enumerated().compactMap { i, status in status.map { ["index": i, "status": $0] } }]]
    }

    private func batchesSent() -> [[String]] {
        QueueStubURLProtocol.sent.filter { $0.path == Self.batchPath }.map { Self.names($0.body) }
    }

    private func singlesSent() -> [String] {
        QueueStubURLProtocol.sent.filter { $0.path == "/api/client/capture-event" }.flatMap { Self.names($0.body) }
    }

    private func drain(_ sender: RequestQueueSender) async {
        await sender.kick()
        await sender.waitUntilIdle()
    }

    func testOneWaitingEventUsesTheSingleApi() async {
        markInitSent()
        track("a")
        await drain(makeSender().0)
        XCTAssertEqual(QueueStubURLProtocol.sent.map(\.path), ["/api/client/capture-event"])
    }

    func testWaitingEventsGoTogetherUpToTheLimitAndAreSpacedOut() async {
        markInitSent()
        for i in 0..<12 { track("e\(i)") }
        await drain(makeSender(config: .init(minIntervalMs: 0, maxBatchEvents: 5, fullBatchIntervalMs: 200)).0)

        XCTAssertEqual(batchesSent().map(\.count), [5, 5, 2])
        XCTAssertEqual(batchesSent().flatMap { $0 }, (0..<12).map { "e\($0)" })
        let times = QueueStubURLProtocol.sent.map(\.at)
        XCTAssertGreaterThan(times[1].timeIntervalSince(times[0]), 0.19)
        XCTAssertEqual(store.count(), 0)
        let body = QueueStubURLProtocol.sent[0].body
        XCTAssertEqual(body["token"] as? String, "tok_123")
        XCTAssertEqual(body["install_instance_id"] as? String, "install_1")
        XCTAssertEqual(body["platform"] as? String, "IOS")
        let event = (body["events"] as? [[String: Any]])?.first
        XCTAssertNotNil(event?["event_timestamp"])
        XCTAssertNotNil(event?["sent_at"])
    }

    func testABatchStopsAtACallThatIsNotAnEvent() async {
        markInitSent()
        track("a", "b")
        enqueue(.signup, ["user_data": ["id": "u1"]], priority: 0)
        track("c")
        await drain(makeSender().0)
        XCTAssertEqual(QueueStubURLProtocol.sent.map(\.path), [Self.batchPath, "/api/client/trigger", "/api/client/capture-event"])
        XCTAssertEqual(batchesSent(), [["a", "b"]])
    }

    func testEventsOfTwoInstallsNeverShareABatch() async {
        markInitSent()
        track("a", "b", install: "i1")
        track("c", "d", install: "i2")
        await drain(makeSender().0)
        XCTAssertEqual(batchesSent(), [["a", "b"], ["c", "d"]])
    }

    func testEachEventOfABatchIsHandledByItsOwnAnswer() async {
        markInitSent()
        track("ok", "bad", "failed", "missing", "ok2")
        QueueStubURLProtocol.reset { _, body in
            .status(200, Self.names(body).count == 5 ? Self.results([200, 400, 500, nil, 200]) : ["status": 200])
        }
        await drain(makeSender().0)
        XCTAssertEqual(batchesSent(), [["ok", "bad", "failed", "missing", "ok2"], ["failed", "missing"]])
        XCTAssertEqual(store.count(), 0)
    }

    func testAnEventRefusedForItsKeyGetsFiveTries() async {
        markInitSent()
        track("a", "b")
        QueueStubURLProtocol.reset { _, _ in .status(200, Self.results([401, 403])) }
        await drain(makeSender().0)
        XCTAssertEqual(batchesSent().count, 5)
        XCTAssertEqual(store.count(), 0)
    }

    func testAServerWithoutTheBatchApiGetsEveryEventOneByOne() async {
        for status in [400, 401, 403, 404, 405, 413] {
            markInitSent()
            track("a", "b", "c")
            QueueStubURLProtocol.reset { path, _ in .status(path == Self.batchPath ? status : 200, ["status": 200]) }
            await drain(makeSender().0)
            XCTAssertEqual(batchesSent().count, 1, "\(status)")
            XCTAssertEqual(singlesSent(), ["a", "b", "c"], "\(status)")
            XCTAssertEqual(store.count(), 0, "\(status)")
        }
    }

    func testABatchLostOnTheNetworkIsSentAgainTogether() async {
        markInitSent()
        track("a", "b", "c")
        var failures = 0
        QueueStubURLProtocol.reset { _, _ in
            failures += 1
            return failures < 5 ? .error(.timedOut) : .status(200, ["status": 200])
        }
        await drain(makeSender().0)
        XCTAssertEqual(batchesSent(), Array(repeating: ["a", "b", "c"], count: 5))
        XCTAssertEqual(store.count(), 0)
    }

    func testABatchThatKeepsFailingOnTheServerIsSentOneByOne() async {
        markInitSent()
        track("a", "poison", "b")
        QueueStubURLProtocol.reset { path, body in
            if path == Self.batchPath { return .status(500, [:]) }
            return .status(Self.names(body) == ["poison"] ? 400 : 200, ["status": 200])
        }
        await drain(makeSender().0)
        XCTAssertEqual(batchesSent().count, 2)
        XCTAssertEqual(singlesSent(), ["a", "poison", "b"])
        XCTAssertEqual(store.count(), 0)
    }

    func testABatchKeepsItsProjectWhenTheAppSwitchesWhileItIsBuilt() async {
        markInitSent()
        let project = CurrentProject(), file = dir.appendingPathComponent("p.sqlite"), log = ResponseLog()
        store = EventQueueStore(fileURL: { file }, project: { project.id })
        project.use(token: "tok_a")
        track("a", "b")
        let token = SwitchingToken("tok_a")
        let sender = RequestQueueSender(
            store: store,
            gate: InitGate(defaults: defaults),
            transport: { _, body in
                log.append(.event, ["data": body])
                return QueueAnswer(status: 200, json: ["status": 200])
            },
            tokenProvider: { token.value },
            installIdProvider: { "install_1" },
            enrich: { body, _ in
                token.value = "tok_b"
                project.use(token: "tok_b")
                return body
            },
            config: .init(minIntervalMs: 0, backoffBaseMs: 20, backoffMaxMs: 200, initWaitMs: 300, gatePollMs: 20)
        )
        await drain(sender)
        XCTAssertEqual(log.tokens, ["tok_a"])
    }

    func testConversionValuesOfABatchArriveInOrder() async {
        markInitSent()
        track("a", "refused", "b")
        QueueStubURLProtocol.reset { _, _ in
            .status(200, ["data": ["results": [
                ["index": 2, "status": 200, "data": ["fine_conversion_value": 7]],
                ["index": 1, "status": 400],
                ["index": 0, "status": 200, "data": ["fine_conversion_value": 3]]
            ]]])
        }
        let log = ResponseLog()
        await drain(makeSender(responses: log).0)
        XCTAssertEqual(log.fineValues, [3, 7])
    }
}

final class ResponseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _kinds: [QueuedRequestKind] = []
    var kinds: [QueuedRequestKind] { lock.lock(); defer { lock.unlock() }; return _kinds }
    private var _tokens: [String] = []
    var tokens: [String] { lock.lock(); defer { lock.unlock() }; return _tokens }
    private var _fineValues: [Int] = []
    var fineValues: [Int] { lock.lock(); defer { lock.unlock() }; return _fineValues }
    func append(_ kind: QueuedRequestKind, _ response: SendableDictionary) {
        lock.lock(); defer { lock.unlock() }
        _kinds.append(kind)
        if let value = (response["data"] as? SendableDictionary)?["fine_conversion_value"] as? Int { _fineValues.append(value) }
        if let token = (response["data"] as? SendableDictionary)?["token"] as? String { _tokens.append(token) }
    }
}

private final class SwitchingToken: @unchecked Sendable {
    @Synchronized var value: String
    init(_ value: String) { self.value = value }
}

private actor Counter {
    private(set) var value = 0
    func next() -> Int {
        value += 1
        return value
    }
}
