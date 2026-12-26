import SQLite3
import XCTest
@testable import LinkrunnerKit

final class EventQueueStoreTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore(maxRows: Int = EventQueueStore.maxRows,
                           maxBytes: Int = EventQueueStore.maxBytes,
                           maxMemoryRows: Int = EventQueueStore.maxMemoryRows) -> EventQueueStore {
        EventQueueStore(fileURL: dir.appendingPathComponent("q.sqlite"),
                        maxRows: maxRows, maxBytes: maxBytes, maxMemoryRows: maxMemoryRows)
    }

    func testInsertReadDeleteIsFifo() {
        let store = makeStore()
        store.insert(kind: "event", payload: "{\"n\":1}", priority: 1, now: 10)
        store.insert(kind: "init", payload: "{\"n\":2}", priority: 0, now: 20)
        XCTAssertTrue(store.isPersistent)
        XCTAssertEqual(store.count(), 2)

        let first = store.first()
        XCTAssertEqual(first?.payload, "{\"n\":1}")
        XCTAssertEqual(store.first(kind: "init")?.payload, "{\"n\":2}")

        store.delete(id: first!.id)
        XCTAssertEqual(store.first()?.payload, "{\"n\":2}")
        XCTAssertEqual(store.count(), 1)
    }

    func testRowsSurviveReopen() {
        makeStore().insert(kind: "event", payload: "{}", priority: 1, now: 1)
        let reopened = makeStore()
        XCTAssertEqual(reopened.count(), 1)
        XCTAssertEqual(reopened.first()?.kind, "event")
    }

    func testLeadingRowsStopAtAnotherKindAndAtBothLimits() throws {
        // Hindi letters are three bytes each.
        let payload = "{\"n\":\"\(String(repeating: "\u{0905}", count: 100))\"}"
        let memory = EventQueueStore(fileURL: nil)
        for store in [makeStore(), memory] {
            for _ in 0..<4 { store.insert(kind: "event", payload: payload, priority: 1, now: 1) }
            store.insert(kind: "signup", payload: "{}", priority: 0, now: 1)
            store.insert(kind: "event", payload: "{}", priority: 1, now: 1)
            XCTAssertEqual(store.leading(kind: "event", maxRows: 50, maxBytes: 100_000).count, 4)
            XCTAssertEqual(store.leading(kind: "event", maxRows: 3, maxBytes: 100_000).count, 3)
            XCTAssertEqual(store.leading(kind: "event", maxRows: 50, maxBytes: 700).count, 2)
            XCTAssertEqual(store.leading(kind: "event", maxRows: 50, maxBytes: 1).count, 1)

            store.delete(ids: store.leading(kind: "event", maxRows: 50, maxBytes: 100_000).map(\.id))
            XCTAssertEqual(store.first()?.kind, "signup")
            XCTAssertEqual(store.count(), 2)
        }
    }

    func testRowCapDropsOldestLowPriorityFirst() {
        let store = makeStore(maxRows: 3)
        store.insert(kind: "init", payload: "{\"h\":1}", priority: 0, now: 1)
        store.insert(kind: "event", payload: "{\"l\":1}", priority: 1, now: 2)
        store.insert(kind: "event", payload: "{\"l\":2}", priority: 1, now: 3)
        store.insert(kind: "event", payload: "{\"l\":3}", priority: 1, now: 4)

        XCTAssertEqual(store.count(), 3)
        var payloads: [String] = []
        while let row = store.first() { payloads.append(row.payload); store.delete(id: row.id) }
        XCTAssertEqual(payloads, ["{\"h\":1}", "{\"l\":2}", "{\"l\":3}"])
    }

    func testRowCapDropsOldestWhenOnlyHighPriorityRemains() {
        let store = makeStore(maxRows: 2)
        store.insert(kind: "signup", payload: "{\"h\":1}", priority: 0, now: 1)
        store.insert(kind: "signup", payload: "{\"h\":2}", priority: 0, now: 2)
        store.insert(kind: "signup", payload: "{\"h\":3}", priority: 0, now: 3)

        XCTAssertEqual(store.count(), 2)
        XCTAssertEqual(store.first()?.payload, "{\"h\":2}")
    }

    func testByteCapIsEnforced() {
        let store = makeStore(maxBytes: 25)
        store.insert(kind: "event", payload: String(repeating: "a", count: 10), priority: 1, now: 1)
        store.insert(kind: "event", payload: String(repeating: "b", count: 10), priority: 1, now: 2)
        store.insert(kind: "event", payload: String(repeating: "c", count: 10), priority: 1, now: 3)

        XCTAssertEqual(store.count(), 2)
        XCTAssertEqual(store.first()?.payload, String(repeating: "b", count: 10))
    }

    func testPurgeRemovesRowsOlderThanThirtyDays() {
        let store = makeStore()
        let now: Int64 = 40 * 24 * 60 * 60 * 1000
        store.insert(kind: "event", payload: "{\"old\":1}", priority: 1, now: now - EventQueueStore.ttlMs - 1)
        store.insert(kind: "event", payload: "{\"new\":1}", priority: 1, now: now - 1000)

        XCTAssertEqual(store.purgeExpired(now: now), 1)
        XCTAssertEqual(store.count(), 1)
        XCTAssertEqual(store.first()?.payload, "{\"new\":1}")
    }

    func testRetryAndResetBackoff() {
        let store = makeStore()
        store.insert(kind: "event", payload: "{}", priority: 1, now: 100)
        let row = store.first()!
        store.scheduleRetry(id: row.id, attempts: 3, nextAttemptAt: 9_999)
        XCTAssertEqual(store.first()?.attempts, 3)
        XCTAssertEqual(store.first()?.nextAttemptAt, 9_999)

        store.resetBackoff(now: 500)
        XCTAssertEqual(store.first()?.nextAttemptAt, 500)
        XCTAssertEqual(store.first()?.attempts, 3)
    }

    func testCorruptFileIsRecreated() throws {
        let url = dir.appendingPathComponent("q.sqlite")
        try Data("not a database at all, just bytes".utf8).write(to: url)

        let store = makeStore()
        store.insert(kind: "event", payload: "{}", priority: 1, now: 1)
        XCTAssertTrue(store.isPersistent)
        XCTAssertEqual(store.count(), 1)
    }

    func testUnopenablePathFallsBackToBoundedMemory() throws {
        let blocker = dir.appendingPathComponent("file")
        try Data().write(to: blocker)
        let store = EventQueueStore(fileURL: blocker.appendingPathComponent("q.sqlite"), maxMemoryRows: 3)

        store.insert(kind: "init", payload: "{\"h\":1}", priority: 0, now: 1)
        for i in 0..<5 {
            store.insert(kind: "event", payload: "{\"l\":\(i)}", priority: 1, now: Int64(2 + i))
        }
        XCTAssertFalse(store.isPersistent)
        XCTAssertEqual(store.count(), 3)
        XCTAssertEqual(store.first()?.payload, "{\"h\":1}")

        let first = store.first()!
        store.delete(id: first.id)
        XCTAssertEqual(store.first()?.payload, "{\"l\":3}")
    }

    func testMemoryFallbackIsBoundedByBytes() {
        let store = EventQueueStore(fileURL: nil)
        let big = String(repeating: "x", count: 200 * 1024)
        for i in 0..<10 {
            store.insert(kind: "event", payload: big, priority: 1, now: Int64(i))
        }
        XCTAssertEqual(store.count(), 5)
    }

    private final class Clock: @unchecked Sendable { var now: Int64 = 1_000 }

    /// A directory at the database path cannot be opened, like a file on a phone that is still locked.
    private func lockedStore(_ clock: Clock) throws -> (EventQueueStore, unlock: () throws -> Void) {
        let url = dir.appendingPathComponent("q.sqlite")
        let saved = dir.appendingPathComponent("saved.sqlite")
        makeStore().insert(kind: "event", payload: "{\"n\":\"disk\"}", priority: 1, now: 1)
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")
        try FileManager.default.moveItem(at: url, to: saved)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let store = EventQueueStore(fileURL: { url }, clock: { clock.now })
        return (store, {
            try FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: saved, to: url)
        })
    }

    func testALockedFileIsKeptAndMemoryRowsAreSavedAfterUnlock() throws {
        let clock = Clock()
        let (store, unlock) = try lockedStore(clock)
        store.insert(kind: "event", payload: "{\"n\":\"locked\"}", priority: 1, now: 2)
        XCTAssertFalse(store.isPersistent)
        XCTAssertEqual(store.count(), 1)

        try unlock()
        XCTAssertFalse(store.isPersistent, "waits before trying again")
        clock.now += EventQueueStore.reopenIntervalMs
        XCTAssertTrue(store.isPersistent)
        XCTAssertEqual(makeStore().count(), 2)
        XCTAssertEqual(store.first()?.payload, "{\"n\":\"disk\"}")
    }

    func testUnlockIsPickedUpAtOnceByResetBackoff() throws {
        let (store, unlock) = try lockedStore(Clock())
        XCTAssertFalse(store.isPersistent)
        try unlock()
        store.resetBackoff(now: 5)
        XCTAssertTrue(store.isPersistent)
    }

    func testARowBeingSentWhenItMovesToDiskIsDeletedOnce() throws {
        let clock = Clock()
        let (store, unlock) = try lockedStore(clock)
        store.insert(kind: "event", payload: "{\"n\":\"sending\"}", priority: 1, now: 2)
        let sending = store.first()!
        XCTAssertLessThan(sending.id, 0)
        try unlock()
        store.resetBackoff(now: 5)
        XCTAssertEqual(store.count(), 2)
        store.delete(id: sending.id)
        XCTAssertEqual(store.count(), 1)
        XCTAssertEqual(store.first()?.payload, "{\"n\":\"disk\"}")
    }

    func testARowWhoseDeleteFailedIsNotSentAgain() throws {
        let clock = Clock()
        let url = dir.appendingPathComponent("q.sqlite")
        let store = EventQueueStore(fileURL: { url }, clock: { clock.now })
        store.insert(kind: "event", payload: "{\"n\":1}", priority: 1, now: 1)
        store.insert(kind: "event", payload: "{\"n\":2}", priority: 1, now: 2)
        let sent = store.first()!

        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &other), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        store.delete(id: sent.id)
        XCTAssertNil(store.first(), "closed until the next try")
        XCTAssertEqual(sqlite3_exec(other, "COMMIT", nil, nil, nil), SQLITE_OK)
        sqlite3_close(other)

        clock.now += EventQueueStore.reopenIntervalMs
        XCTAssertEqual(store.first()?.payload, "{\"n\":2}")
        XCTAssertEqual(store.count(), 1)
    }

    func testNilPathKeepsRowsInMemory() {
        let store = EventQueueStore(fileURL: nil)
        store.insert(kind: "event", payload: "{}", priority: 1, now: 1)
        XCTAssertFalse(store.isPersistent)
        XCTAssertEqual(store.count(), 1)
    }

    func testQueuePayloadDropsTokenAndKeepsNulls() throws {
        let missing: SendableDictionary? = nil
        let body: SendableDictionary = ["token": "secret-token", "event_name": "x", "event_data": missing as Any]
        let payload = try XCTUnwrap(LinkrunnerSDK.queuePayload(for: body))

        XCTAssertFalse(payload.contains("secret-token"))
        let decoded = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        XCTAssertNil(decoded?["token"])
        XCTAssertEqual(decoded?["event_name"] as? String, "x")
        XCTAssertTrue(decoded?["event_data"] is NSNull)
    }

    func testQueuePayloadRejectsInvalidJson() {
        XCTAssertNil(LinkrunnerSDK.queuePayload(for: ["bad": Date()]))
    }
    private func payloads(_ store: EventQueueStore) -> [String] {
        var out: [String] = []
        while let row = store.first() { out.append(row.payload); store.delete(id: row.id) }
        return out
    }

    func testAnEventNeverPushesOutAPaymentOnDiskOrInMemory() {
        for store in [makeStore(maxRows: 2), EventQueueStore(fileURL: nil, maxMemoryRows: 2)] {
            store.insert(kind: "capture_payment", payload: "p1", priority: 0, now: 1)
            store.insert(kind: "capture_payment", payload: "p2", priority: 0, now: 2)
            XCTAssertFalse(store.insert(kind: "event", payload: "e", priority: 1, now: 3))
            XCTAssertEqual(payloads(store), ["p1", "p2"])
        }
    }

    func testAFullQueueDropsAPaymentBeforeTheInitOnDiskOrInMemory() {
        for store in [makeStore(maxRows: 2), EventQueueStore(fileURL: nil, maxMemoryRows: 2)] {
            store.insert(kind: "init", payload: "i", priority: 0, now: 1)
            store.insert(kind: "capture_payment", payload: "p1", priority: 0, now: 2)
            store.insert(kind: "capture_payment", payload: "p2", priority: 0, now: 3)
            XCTAssertEqual(payloads(store), ["i", "p2"])
        }
    }

    func testAuthFailuresSurviveReopen() {
        let store = makeStore()
        store.insert(kind: "event", payload: "{}", priority: 1, now: 1)
        store.scheduleRetry(id: store.first()!.id, attempts: 4, nextAttemptAt: 5, authFailures: 2)
        XCTAssertEqual(makeStore().first()?.authFailures, 2)
    }

    /// Runs `sql` on the queue file without the SDK, as another SDK version would.
    private func runOnFile(_ sql: String) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("q.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
    }

    func testAFileFromAnOlderSDKKeepsItsRowsAndStillWorksForThatSDK() {
        let oldInsert = "INSERT INTO queue (kind, payload, created_at, attempts, next_attempt_at, priority) VALUES "
        runOnFile("""
        CREATE TABLE queue (id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, payload TEXT NOT NULL,
            created_at INTEGER NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER NOT NULL, priority INTEGER NOT NULL);
        \(oldInsert) ('capture_payment', 'old', 1, 3, 1, 0);
        """)
        do {
            let store = makeStore()
            XCTAssertTrue(store.isPersistent)
            XCTAssertEqual(store.first()?.attempts, 3)
            XCTAssertEqual(store.first()?.authFailures, 0)
            store.insert(kind: "event", payload: "new", priority: 1, now: 2)
        }
        runOnFile("\(oldInsert) ('signup', 'older sdk', 3, 0, 3, 0)")
        XCTAssertEqual(payloads(makeStore()), ["old", "new", "older sdk"])
    }

    func testRowsOfAnotherProjectWaitOnDiskAndInMemory() throws {
        let file = dir.appendingPathComponent("q.sqlite")
        for url in [file, nil] {
            let project = CurrentProject()
            let store = EventQueueStore(fileURL: { url }, project: { project.id })
            store.insert(kind: "event", payload: "older sdk", priority: 1, now: 1)
            project.use(token: "a")
            store.insert(kind: "capture_payment", payload: "a", priority: 0, now: 1)
            project.use(token: "b")
            XCTAssertEqual(store.count(), 1)
            XCTAssertEqual(payloads(store), ["older sdk"])
            if url != nil { XCTAssertNil(try store.newest(kinds: ["capture_payment"])) }
            XCTAssertNil(store.first(kind: "capture_payment"))
            project.use(token: "a")
            XCTAssertEqual(payloads(store), ["a"])
        }
    }
    func testNewestFailsWhenTheDatabaseCannotBeRead() throws {
        let store = EventQueueStore(fileURL: nil)
        XCTAssertThrowsError(try store.newest(kinds: ["push_token"]))
        store.insert(kind: "push_token", payload: "a", priority: 0, now: 1)
        XCTAssertEqual(try store.newest(kinds: ["push_token"])?.payload, "a")
    }
}

private actor CallRecorder {
    private(set) var names: [String] = []
    func add(_ name: String) { names.append(name) }
}

final class HeldRequestsTests: XCTestCase {
    private func request(_ kind: QueuedRequestKind, _ name: String) -> HeldRequest {
        HeldRequest(kind: kind, body: ["n": name], priority: kind == .event ? EventQueueStore.priorityLow : EventQueueStore.priorityHigh)
    }

    private func names(_ held: HeldRequests) -> [String] {
        var out: [String] = []
        held.release { requests in
            out = requests.compactMap { $0.body["n"] as? String }
            return Task {}
        }
        return out
    }

    func testANewerCallWaitsUntilTheHeldOnesAreSaved() async {
        let held = HeldRequests()
        _ = held.hold(request(.setCustomerUserId, "old"))
        let saved = CallRecorder()
        held.release { _ in
            Task {
                try? await Task.sleep(nanoseconds: 100_000_000)
                await saved.add("old")
            }
        }
        await held.waitUntilSaved()
        await saved.add("new")
        let order = await saved.names
        XCTAssertEqual(order, ["old", "new"])
    }

    func testCallsBeforeInitializeAreHandedOverOnceInOrder() {
        let held = HeldRequests()
        XCTAssertTrue(held.hold(request(.signup, "s")))
        XCTAssertTrue(held.hold(request(.event, "e")))
        XCTAssertEqual(names(held), ["s", "e"])
        XCTAssertFalse(held.hold(request(.event, "late")))
        XCTAssertTrue(names(held).isEmpty)
    }

    func testAFullListDropsTheOldestEventBeforeASignup() {
        let held = HeldRequests(maxRequests: 3)
        _ = held.hold(request(.signup, "s"))
        for name in ["a", "b", "c"] { _ = held.hold(request(.event, name)) }
        XCTAssertEqual(names(held), ["s", "b", "c"])
    }

    func testAnEventNeverPushesOutAPayment() {
        let held = HeldRequests(maxRequests: 2)
        for name in ["p1", "p2"] { _ = held.hold(request(.capturePayment, name)) }
        XCTAssertTrue(held.hold(request(.event, "e")))
        XCTAssertEqual(names(held), ["p1", "p2"])
    }
}
