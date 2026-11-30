import XCTest
@testable import Zurafa

@MainActor final class HermesURLTests: XCTestCase {
    func testWarnsOnlyWhenNothingEncryptsTheKey() {
        for url in ["http://127.0.0.1:8642", "http://localhost:8642", "http://[::1]:8642", "http://box.tail1.ts.net", "http://100.101.2.3:8642", "https://example.com", ""] {
            XCTAssertFalse(HermesPane.unencrypted(url), url)
        }
        for url in ["http://192.168.1.5:8642", "http://example.com", "HTTP://example.com", "http://100.1.2.3", "http://127.evil.com", "http://ts.net.evil.com"] {
            XCTAssertTrue(HermesPane.unencrypted(url), url)
        }
    }
}
