import XCTest
@testable import LinkrunnerKit

final class RequestSigningOrderTests: XCTestCase {
    override func tearDown() {
        LinkrunnerSDK.shared.resetRequestSigning()
        super.tearDown()
    }

    func testSigningIsConfiguredWhenTheTokenIsSet() {
        LinkrunnerSDK.shared.resetRequestSigning()
        LinkrunnerSDK.shared.applyCredentials(token: "tok_sign", secretKey: "secret", keyId: "key_1")
        XCTAssertTrue(LinkrunnerSDK.shared.isRequestSigningConfigured)
    }

    func testMissingKeysLeaveSigningOff() {
        LinkrunnerSDK.shared.resetRequestSigning()
        LinkrunnerSDK.shared.applyCredentials(token: "tok_plain", secretKey: nil, keyId: "key_1")
        XCTAssertFalse(LinkrunnerSDK.shared.isRequestSigningConfigured)
    }
}
