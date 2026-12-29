import XCTest
@testable import LinkrunnerKit

final class BuildFactsTests: XCTestCase {

    private func profile(entitlements: String) -> Data {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Name</key>
            <string>iOS Team Provisioning Profile</string>
            <key>Entitlements</key>
            <dict>
                \(entitlements)
            </dict>
        </dict>
        </plist>
        """
        var data = Data([0x30, 0x82, 0x0F, 0x1A, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02, 0xA0])
        data.append(Data(plist.utf8))
        data.append(Data([0xA0, 0x82, 0x0B, 0x3C, 0x30, 0x82, 0x00, 0xFF]))
        return data
    }

    func testGetTaskAllowTrueFromDevelopmentProfile() {
        let data = profile(entitlements: "<key>get-task-allow</key><true/>")
        XCTAssertEqual(BuildFacts.getTaskAllow(fromProvisioningProfile: data), true)
    }

    func testGetTaskAllowFalseFromDistributionProfile() {
        let data = profile(entitlements: "<key>get-task-allow</key><false/>")
        XCTAssertEqual(BuildFacts.getTaskAllow(fromProvisioningProfile: data), false)
    }

    func testGetTaskAllowMissingKeyIsNil() {
        let data = profile(entitlements: "<key>application-identifier</key><string>ABC.com.example</string>")
        XCTAssertNil(BuildFacts.getTaskAllow(fromProvisioningProfile: data))
    }

    func testGarbageAndEmptyProfilesAreNil() {
        XCTAssertNil(BuildFacts.getTaskAllow(fromProvisioningProfile: Data()))
        XCTAssertNil(BuildFacts.getTaskAllow(fromProvisioningProfile: Data([0x00, 0x01, 0x02, 0xFF])))
        XCTAssertNil(BuildFacts.getTaskAllow(fromProvisioningProfile: Data("<?xml version=\"1.0\"?><plist><dict>".utf8)))
    }

    func testOversizedProfileIsNotParsed() {
        var data = profile(entitlements: "<key>get-task-allow</key><true/>")
        data.append(Data(count: BuildFacts.MAX_PROFILE_BYTES))
        XCTAssertNil(BuildFacts.getTaskAllow(fromProvisioningProfile: data))
    }

    func testAppStoreEnvironment() {
        XCTAssertEqual(BuildFacts.appStoreEnvironment(hasProvisioningProfile: false, receiptFileName: "receipt", isSimulator: false), "production")
        XCTAssertEqual(BuildFacts.appStoreEnvironment(hasProvisioningProfile: false, receiptFileName: "sandboxReceipt", isSimulator: false), "sandbox")
        XCTAssertEqual(BuildFacts.appStoreEnvironment(hasProvisioningProfile: true, receiptFileName: "sandboxReceipt", isSimulator: false), "sandbox")
        XCTAssertEqual(BuildFacts.appStoreEnvironment(hasProvisioningProfile: true, receiptFileName: "receipt", isSimulator: false), "sandbox")
        XCTAssertEqual(BuildFacts.appStoreEnvironment(hasProvisioningProfile: false, receiptFileName: nil, isSimulator: false), "")
        XCTAssertEqual(BuildFacts.appStoreEnvironment(hasProvisioningProfile: false, receiptFileName: "other", isSimulator: false), "")
        XCTAssertEqual(BuildFacts.appStoreEnvironment(hasProvisioningProfile: false, receiptFileName: "receipt", isSimulator: true), "")
    }

    func testMakeAppStoreBuild() {
        let facts = BuildFacts.make(profileData: nil, receiptFileName: "receipt", isSimulator: false)
        XCTAssertEqual(facts, BuildFacts(isDebuggable: false, isEmulator: false, appStoreEnvironment: "production"))
    }

    func testMakeXcodeDeviceBuild() {
        let data = profile(entitlements: "<key>get-task-allow</key><true/>")
        let facts = BuildFacts.make(profileData: data, receiptFileName: "sandboxReceipt", isSimulator: false)
        XCTAssertEqual(facts, BuildFacts(isDebuggable: true, isEmulator: false, appStoreEnvironment: "sandbox"))
    }

    func testMakeUnreadableProfileIsNotDebuggable() {
        let facts = BuildFacts.make(profileData: Data(), receiptFileName: "receipt", isSimulator: false)
        XCTAssertEqual(facts, BuildFacts(isDebuggable: false, isEmulator: false, appStoreEnvironment: "sandbox"))
    }

    func testDictionaryShape() {
        let dict = BuildFacts(isDebuggable: true, isEmulator: false, appStoreEnvironment: "sandbox").toDictionary()
        XCTAssertEqual(dict.count, 7)
        XCTAssertEqual(dict["build_facts_version"] as? Int, 2)
        XCTAssertEqual(dict["is_debuggable"] as? Bool, true)
        XCTAssertEqual(dict["installer_package"] as? String, "")
        XCTAssertEqual(dict["initiating_package"] as? String, "")
        XCTAssertEqual(dict["package_source"] as? Int, -1)
        XCTAssertEqual(dict["is_emulator"] as? Bool, false)
        XCTAssertEqual(dict["app_store_environment"] as? String, "sandbox")
        XCTAssertNotNil(try? JSONSerialization.data(withJSONObject: dict))
    }

    func testDeviceDataCarriesBuildFacts() async {
        let dict = await LinkrunnerSDK.shared.deviceData().toDictionary()
        XCTAssertEqual(dict["build_facts_version"] as? Int, 2)
        XCTAssertNotNil(dict["is_debuggable"] as? Bool)
        XCTAssertEqual(dict["installer_package"] as? String, "")
        XCTAssertEqual(dict["initiating_package"] as? String, "")
        XCTAssertEqual(dict["package_source"] as? Int, -1)
        #if targetEnvironment(simulator)
        XCTAssertEqual(dict["is_emulator"] as? Bool, true)
        XCTAssertEqual(dict["app_store_environment"] as? String, "")
        #endif
    }

    func testCurrentIsStableAcrossReads() {
        XCTAssertEqual(BuildFacts.current, BuildFacts.current)
    }
}
