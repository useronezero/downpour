import XCTest
@testable import DownpourCore

/// What is remembered about servers: how many connections they put up with.
final class MannersTests: XCTestCase {
    private func site(_ n: Int = 0, _ scheme: String = "https") -> Site { Site(URL(string: "\(scheme)://files\(n).example/a.zip"))! }

    func testWhatAServerAllows() {
        let m = Manners(), s = site()
        XCTAssertNil(m.known(s)); XCTAssertNil(m.known(nil))
        m.note(s, takes: 8); XCTAssertEqual(m.known(s)?.most, 8); XCTAssertEqual(m.known(s)?.isLimit, false)
        m.note(s, takes: 4); XCTAssertEqual(m.known(s)?.most, 8, "a smaller download says nothing about more")
        m.note(s, takes: 16); XCTAssertEqual(m.known(s)?.most, 16)
        m.note(s, refusesMoreThan: 5); XCTAssertEqual(m.known(s)?.most, 5); XCTAssertEqual(m.known(s)?.isLimit, true)
        m.note(s, takes: 3); m.note(s, takes: 5); XCTAssertEqual(m.known(s)?.isLimit, true, "it still has that limit")
        m.note(s, takes: 6); XCTAssertEqual(m.known(s)?.most, 6); XCTAssertEqual(m.known(s)?.isLimit, false, "it allows more by now")
        m.note(s, refusesMoreThan: 0); XCTAssertEqual(m.known(s)?.most, 1, "one is always worth a try")
        XCTAssertNil(m.known(site(0, "http")), "another door, another rule"); XCTAssertNil(m.known(site(1)))
        m.forget(s); XCTAssertNil(m.known(s))
        m.note(s, takes: 2); m.note(site(1), takes: 2); m.forgetAll(); XCTAssertNil(m.known(s)); XCTAssertNil(m.known(site(1)))
    }

    /// "Not now" and "not so many" sound the same. If it was the first, nobody should have to suffer from it for the rest of the day.
    func testARefusalIsForgottenBeforeLong() {
        let m = Manners(), s = site(), limit = Manners.longestIfLimit
        m.note(s, refusesMoreThan: 1, now: 1000)
        for minute in 1...9 { m.note(s, takes: 1, now: 1000 + Double(minute) * 60) } // one small download after the other
        XCTAssertEqual(m.known(s, now: 1540)?.isLimit, true); XCTAssertEqual(m.known(s, now: 1540)?.at, 1000, "that they were let in one by one is no news")
        XCTAssertNil(m.known(s, now: 1000 + limit))
        m.note(s, takes: 1, now: 1001 + limit); XCTAssertEqual(m.known(s, now: 1002 + limit)?.isLimit, false)
        m.note(s, takes: 8, now: 2000); XCTAssertEqual(m.known(s, now: 2000 + limit * 10)?.most, 8, "what it does take stays")
    }

    /// Somebody who downloads from thousands of servers doesn't need all of them remembered.
    func testItDoesNotGrowForEver() {
        let m = Manners()
        for n in 0..<1000 { m.note(site(n), takes: 4) }
        XCTAssertEqual((0..<1000).filter { m.known(site($0)) != nil }.count, 300)
        XCTAssertNotNil(m.known(site(999))); XCTAssertNil(m.known(site(0)))
    }

    /// Unencrypted requests may be meant to go another way. Until somebody has looked, they are left to macOS.
    func testDetours() {
        nonisolated(unsafe) var asked: [String] = [], answers: [(Bool) -> Void] = []
        let d = Detour { server, then in asked.append(server.name); answers.append(then) }
        func server(_ name: String, _ isSecure: Bool = false) -> Plug.Server { .init(name: name, port: isSecure ? 443 : 80, isSecure: isSecure) }
        for plain in [server("files.example", true), server("localhost"), server("127.0.0.1"), server("192.168.1.7"), server("nas.local")] { XCTAssertEqual(d.isStraight(plain), true, plain.name) }
        XCTAssertEqual(asked, [])
        for _ in 0..<5 { XCTAssertNil(d.isStraight(server("a.example"))) }
        XCTAssertNil(d.isStraight(server("b.example"))); XCTAssertEqual(asked, ["a.example", "b.example"], "each is looked at once")
        answers[0](true); answers[1](false)
        XCTAssertEqual(d.isStraight(server("a.example")), true); XCTAssertEqual(d.isStraight(server("b.example")), false)
        // Another network, and an answer that is still about the last one.
        XCTAssertNil(d.isStraight(server("c.example"))); d.forgetAll(); answers[2](true)
        XCTAssertNil(d.isStraight(server("c.example"))); XCTAssertNil(d.isStraight(server("a.example"))); XCTAssertEqual(asked.count, 5)
        answers[3](true); XCTAssertEqual(d.isStraight(server("c.example")), true)
    }

    func testFromEverywhereAtOnce() {
        let m = Manners()
        DispatchQueue.concurrentPerform(iterations: 2000) { n in m.note(self.site(n % 7), takes: n % 32); _ = m.known(self.site(n % 7)); if n % 100 == 0 { m.forgetAll() } }
    }
}
