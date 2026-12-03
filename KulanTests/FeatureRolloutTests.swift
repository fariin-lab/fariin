import XCTest
@testable import Kulan

// Feature rollout (owner 2026-12-03, FeatureRollout.swift): the bucket must match the server's
// numbers exactly, and each state/filter must open or close the way the panel says.
final class FeatureRolloutTests: XCTestCase {

    func testBucketVectorsMatchServer() {
        XCTAssertEqual(FeatureRollout.bucket(key: "news", uid: "abc"), 20)
        XCTAssertEqual(FeatureRollout.bucket(key: "articles", uid: "abc"), 96)
        XCTAssertEqual(FeatureRollout.bucket(key: "news", uid: "uid123"), 34)
    }

    private func rule(_ d: [String: Any]) -> RolloutRule { RolloutRule(d)! }

    func testAllIsEveryone() {
        XCTAssertTrue(rule(["state": "all"]).isOn(key: "news", uid: "x", isPlus: false, country: nil))
    }

    func testOffIsListedUsersOnly() {
        let r = rule(["state": "off", "users": ["owner"], "percent": 100])
        XCTAssertTrue(r.isOn(key: "news", uid: "owner", isPlus: false, country: nil))
        XCTAssertFalse(r.isOn(key: "news", uid: "other", isPlus: true, country: "SO"))
        XCTAssertFalse(r.isOn(key: "news", uid: nil, isPlus: true, country: "SO"))
    }

    func testLimitedWithNoFilterIsNobody() {
        let r = rule(["state": "limited"])
        XCTAssertFalse(r.isOn(key: "news", uid: "abc", isPlus: true, country: "SO"))
    }

    func testLimitedPassesEveryFilterThatIsSet() {
        let r = rule(["state": "limited", "plusOnly": true, "countries": ["so"], "percent": 21])
        // bucket("news:abc") = 20 < 21
        XCTAssertTrue(r.isOn(key: "news", uid: "abc", isPlus: true, country: "SO"))
        XCTAssertFalse(r.isOn(key: "news", uid: "abc", isPlus: false, country: "SO"))
        XCTAssertFalse(r.isOn(key: "news", uid: "abc", isPlus: true, country: "KE"))
        XCTAssertFalse(r.isOn(key: "news", uid: "abc", isPlus: true, country: nil))
        let r20 = rule(["state": "limited", "percent": 20])
        XCTAssertFalse(r20.isOn(key: "news", uid: "abc", isPlus: false, country: nil))
    }

    func testUnknownStateReadsAsOff() {
        let r = rule(["state": "everyone", "users": ["owner"]])
        XCTAssertFalse(r.isOn(key: "news", uid: "abc", isPlus: true, country: "SO"))
        XCTAssertTrue(r.isOn(key: "news", uid: "owner", isPlus: false, country: nil))
    }

    func testStoredRoundTrip() {
        let r = rule(["state": "limited", "users": ["a"], "plusOnly": true, "countries": ["SO"], "percent": 10])
        XCTAssertEqual(RolloutRule(r.stored), r)
    }

    func testDeviceLocationCountryMatchesServer() {
        XCTAssertEqual(MyCountry.countryFromLocation("Mogadishu, Somalia"), "SO")
        XCTAssertEqual(MyCountry.countryFromLocation("Nairobi, Kenya"), "KE")
        XCTAssertEqual(MyCountry.countryFromLocation("London, United Kingdom"), "GB")
        XCTAssertEqual(MyCountry.countryFromLocation("City, SO"), "SO")
        // Current codes, never the withdrawn ones (server fix 2026-12-03).
        XCTAssertEqual(MyCountry.countryFromLocation("Berlin, Germany"), "DE")
        XCTAssertEqual(MyCountry.countryFromLocation("Belgrade, Serbia"), "RS")
        XCTAssertEqual(MyCountry.countryFromLocation("Hanoi, Vietnam"), "VN")
        XCTAssertEqual(MyCountry.countryFromLocation("Sana'a, Yemen"), "YE")
        XCTAssertNil(MyCountry.countryFromLocation("City, ZZ"))
        XCTAssertNil(MyCountry.countryFromLocation("Somewhere, Atlantis"))
        XCTAssertNil(MyCountry.countryFromLocation(""))
        XCTAssertNil(MyCountry.countryFromLocation(nil))
    }

    func testPhoneCountry() {
        XCTAssertEqual(MyCountry.region(forPhone: "+252612345678", locale: nil), "SO")
        XCTAssertEqual(MyCountry.region(forPhone: "+15551234567", locale: "CA"), "CA")
        XCTAssertEqual(MyCountry.region(forPhone: "+15551234567", locale: "SO"), "US")
        XCTAssertEqual(MyCountry.region(forPhone: "+447700900123", locale: nil), "GB")
        XCTAssertNil(MyCountry.region(forPhone: "0612345678", locale: nil))
    }
}
