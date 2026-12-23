import XCTest
@testable import LinkrunnerKit

final class ClientRequestTests: XCTestCase {
    private let url = URL(string: "https://example.com/api/client/init")!

    private func request(token: Any?, installId: Any? = "iid") -> URLRequest {
        var body: SendableDictionary = [:]
        if let token = token { body["token"] = token }
        if let installId = installId { body["install_instance_id"] = installId }
        return LinkrunnerSDK.clientRequest(url: url, body: body)
    }

    func testNamesTheProjectAndInstallInHeaders() {
        let r = request(token: "tok")
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(r.value(forHTTPHeaderField: "X-LR-Project-Token"), "tok")
        XCTAssertEqual(r.value(forHTTPHeaderField: "X-LR-Install-Id"), "iid")
    }

    func testAValueHTTPCannotCarryIsLeftOut() {
        for token in ["tok\n", "tok\r\nX-Evil: 1", "t\u{f6}k", "tok\0", "", "  "] {
            let r = request(token: token)
            XCTAssertNil(r.value(forHTTPHeaderField: "X-LR-Project-Token"), token.debugDescription)
            XCTAssertNil(r.value(forHTTPHeaderField: "X-Evil"))
            XCTAssertEqual(r.value(forHTTPHeaderField: "X-LR-Install-Id"), "iid")
        }
        XCTAssertNil(request(token: nil).value(forHTTPHeaderField: "X-LR-Project-Token"))
        XCTAssertNil(request(token: "tok", installId: nil).value(forHTTPHeaderField: "X-LR-Install-Id"))
    }

    func testSigningKeepsTheHeadersAndSignsOnlyTheBody() {
        let signer = RequestSigningInterceptor()
        signer.configure(secretKey: "secret", keyId: "key_1")
        var r = request(token: "tok")
        r.httpBody = Data("{}".utf8)
        let signed = signer.signRequest(r)
        XCTAssertEqual(signed.value(forHTTPHeaderField: "X-LR-Project-Token"), "tok")
        XCTAssertEqual(signed.value(forHTTPHeaderField: "X-LR-Install-Id"), "iid")
        XCTAssertEqual(signed.value(forHTTPHeaderField: "x-Key-Id"), "key_1")
        XCTAssertNotNil(signed.value(forHTTPHeaderField: "x-Signature"))
        XCTAssertEqual(signed.httpBody, r.httpBody)
    }
}
