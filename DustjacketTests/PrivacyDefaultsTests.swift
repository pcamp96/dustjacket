import XCTest
@testable import Dustjacket

final class PrivacyDefaultsTests: XCTestCase {
    func testNewEntriesArePrivateUntilThePersonChooses() {
        let key = PrivacyDefaults.journalPrivacyKey, defaults = UserDefaults.standard
        let live = defaults.object(forKey: key)
        defer { defaults.set(live, forKey: key) }

        defaults.removeObject(forKey: key)
        XCTAssertEqual(PrivacyDefaults.startingJournalPrivacy(bookPrivacy: 1), 3)

        for chosen in [1, 2, 3] {
            defaults.set(chosen, forKey: key)
            XCTAssertEqual(PrivacyDefaults.startingJournalPrivacy(bookPrivacy: 1), chosen, "A choice already made is kept")
            XCTAssertEqual(PrivacyDefaults.startingJournalPrivacy(bookPrivacy: 2), chosen)
            XCTAssertEqual(PrivacyDefaults.startingJournalPrivacy(bookPrivacy: 3), 3, "A private book")
            XCTAssertEqual(PrivacyDefaults.startingJournalPrivacy(bookPrivacy: nil), 3, "Not known yet")
        }
    }
}
