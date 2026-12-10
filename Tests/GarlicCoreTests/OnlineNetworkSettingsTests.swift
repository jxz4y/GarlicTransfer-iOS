import XCTest
@testable import GarlicCore
final class OnlineNetworkSettingsTests:XCTestCase {
    func testOrigins()throws {
        XCTAssertEqual(try OnlineNetworkSettings.origin(" HTTPS://GarlicSaves.com:443/ "),OnlineNetworkSettings.defaultOrigin)
        XCTAssertThrowsError(try OnlineNetworkSettings.origin("http://garlicsaves.com"))
        XCTAssertThrowsError(try OnlineNetworkSettings.origin("https://example.com/path"))
        XCTAssertThrowsError(try OnlineNetworkSettings.origin("https://user@example.com"))
        XCTAssertFalse(OnlineNetworkSettings.sameOrigin(URL(string:"https://example.com:8443")!,URL(string:"https://example.com")!))
    }
    func testCustomHostedServerOrigin()throws {
        let custom=try OnlineNetworkSettings.origin(" https://saves.example.org/ ")
        XCTAssertEqual(custom.absoluteString,"https://saves.example.org")
        XCTAssertFalse(OnlineNetworkSettings.sameOrigin(custom,OnlineNetworkSettings.defaultOrigin))
        XCTAssertTrue(OnlineNetworkSettings.sameOrigin(custom,custom.appendingPathComponent("api/v1/jobs")))
        XCTAssertThrowsError(try OnlineNetworkSettings.origin("https://saves.example.org/register"))
        XCTAssertThrowsError(try OnlineNetworkSettings.origin("https://saves.example.org/?code=example"))
    }
    func testProxy()throws {
        XCTAssertNil(try OnlineNetworkSettings.proxy(""))
        XCTAssertEqual(try OnlineNetworkSettings.proxy("socks5://192.168.0.2:7890")?.port,7890)
        XCTAssertEqual(try OnlineNetworkSettings.proxy("https://proxy.example.com:443")?.scheme,"https")
        XCTAssertThrowsError(try OnlineNetworkSettings.proxy("http://user:pass@proxy.example.com:80"))
        XCTAssertThrowsError(try OnlineNetworkSettings.proxy("http://proxy.example.com"))
        XCTAssertThrowsError(try OnlineNetworkSettings.proxy("ftp://proxy.example.com:21"))
    }
}
