import XCTest
@testable import Dustjacket

final class DeepLinkTests: XCTestCase {
    func testBookURLRoundTrips() {
        let url = DustjacketDeepLink.bookURL(id: 4242)
        XCTAssertEqual(url.absoluteString, "dustjacket://book/4242")
        XCTAssertEqual(DustjacketDeepLink.bookID(from: url), 4242)
    }

    func testOtherURLsAreIgnored() {
        XCTAssertNil(DustjacketDeepLink.bookID(from: URL(string: "https://example.com/book/4")!))
        XCTAssertNil(DustjacketDeepLink.bookID(from: URL(string: "dustjacket://scan")!))
        XCTAssertNil(DustjacketDeepLink.bookID(from: URL(string: "dustjacket://book/abc")!))
    }
}
