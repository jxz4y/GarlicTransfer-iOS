import XCTest
@testable import GarlicCore

final class PrivacyTextTests:XCTestCase {
    func testTransferProgressRemainsReadable() {
        let upload="Sent 14 of 72 MiB — sdimg_SAVEDATASARC0001"
        let download="Downloading Example Game: 14.0 of 72.0 MiB · 2.0 MiB/s · ETA 0:29"
        for message in [upload,download] {
            XCTAssertEqual(PrivacyText.redactCredentials(message),message)
            XCTAssertEqual(PrivacyText.redact(message),message)
        }
    }

    func testPrivatePathsAndCredentialsStayHidden() {
        let path="/private/var/mobile/Documents/save.zip"
        let credential="synthetic-private-worker-key"
        XCTAssertFalse(PrivacyText.redact("Reading "+path).contains(path))
        XCTAssertFalse(PrivacyText.redactCredentials("X-Worker-Key: "+credential).contains(credential))
        XCTAssertFalse(PrivacyText.redact("Sent 14 of 72 MiB, X-Worker-Key: "+credential).contains(credential))
    }
}
