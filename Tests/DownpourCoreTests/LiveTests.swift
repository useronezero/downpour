import XCTest
@testable import DownpourCore

/// Real sites, reading only: what is on offer, where it comes from, and whether the first and last pieces can be had.
/// Nothing is saved. Sites change and connections fail, so this only runs when asked to:
/// DOWNPOUR_LIVE=1 DOWNPOUR_HOME=<folder> DOWNPOUR_ENGINE=.build/engine swift test --filter LiveTests
final class LiveTests: XCTestCase {
    private func look(_ address: String, atLeast height: Int? = nil) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOWNPOUR_LIVE"] != nil)
        let page = URL(string: address)!, began = Date(), offer = await MediaInspector.inspectPage(page)
        print("== \(address)\n   “\(offer.title ?? "")”, \(offer.choices.map(\.label).joined(separator: ", "))\(offer.problem.map { "PROBLEM: " + $0 } ?? "") (\(Int(Date().timeIntervalSince(began))) s)")
        guard let first = offer.choices.first else { return XCTFail(offer.problem ?? "nothing") }
        for c in [first, offer.choices.last!] {
            guard case .tool(_, let format, let sort, _) = c.source else { return XCTFail() }
            let plan: StreamPlan
            do { plan = try await StreamPlan.page(page, format, sort, as: RequestSpec(url: page), isFresh: false, proxy: nil) } catch is StreamPlan.NotOurs { print("   \(c.label): left to yt-dlp"); continue }
            for t in plan.tracks {
                let who = Fetcher(plan.visitor!), size = t.parts.reduce(0) { $0 + Int64($1.range?.count ?? 0) }
                for p in [t.parts.first!, t.parts.last!] {
                    let at = p.range?.lowerBound ?? 0, (_, http) = try await who.piece(of: p.url, at..<at + 1)
                    XCTAssertTrue((200..<300).contains(http.statusCode), "\(http.statusCode)")
                }
                print("   \(c.label): \(t.isVideo ? "picture" : "sound") \(t.id), \(t.container), \(t.parts.count) pieces\(size > 0 ? ", \(size / 1_000_000) MB" : "") from \(t.parts.last!.url.host ?? "")")
            }
        }
    }

    func testYouTube() async throws { try await look("https://www.youtube.com/watch?v=aqz-KE-bpKQ") }
    func testYouTubeShort() async throws { try await look("https://www.youtube.com/watch?v=jNQXAC9IVRw") }
    func testDailymotion() async throws { try await look("https://www.dailymotion.com/video/x8qjxr1") }
    func testSoundCloud() async throws { try await look("https://soundcloud.com/forss/flickermood") }
    func testTED() async throws { try await look("https://www.ted.com/talks/tim_urban_inside_the_mind_of_a_master_procrastinator") }
    func testArchive() async throws { try await look("https://archive.org/details/BigBuckBunny_124") }
    func testWikimedia() async throws { try await look("https://commons.wikimedia.org/wiki/File:Big_Buck_Bunny_4K.webm") }
    func testBandcamp() async throws { try await look("https://c418.bandcamp.com/track/sweden") }
    func testReddit() async throws { try await look("https://www.reddit.com/r/videos/comments/6rrwyj/that_small_heart_attack/") }
    func testX() async throws { try await look("https://x.com/SpaceX/status/1732824684683784516") }
    func testStreamable() async throws { try await look("https://streamable.com/dnd1") }
    func testPlainPage() async throws { try await look("https://www.w3schools.com/html/html5_video.asp") }
}
