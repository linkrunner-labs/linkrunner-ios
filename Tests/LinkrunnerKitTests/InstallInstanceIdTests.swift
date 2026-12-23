import XCTest
@testable import LinkrunnerKit

final class InstallInstanceIdTests: XCTestCase {
    func testCallsAtTheSameTimeOnANewInstallGetOneId() {
        for _ in 0..<50 {
            let suite = "install-id-tests-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let lock = NSLock()
            var ids = Set<String>()
            DispatchQueue.concurrentPerform(iterations: 16) { _ in
                let id = LinkrunnerSDK.installInstanceId(in: defaults)
                lock.lock(); ids.insert(id); lock.unlock()
            }
            XCTAssertEqual(ids.count, 1)
            XCTAssertTrue(defaults.bool(forKey: LinkrunnerSDK.FIRST_INIT_PENDING_KEY))
        }
    }
}
