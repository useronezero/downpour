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
            guard case .tool(_, let format, let quality, _) = c.source else { return XCTFail() }
            let plan = try await StreamPlan.page(page, format, quality ?? "", as: RequestSpec(url: page), isFresh: false, proxy: nil)
            guard plan.isOurs else { print("   \(c.label): left to yt-dlp"); continue }
            for t in plan.tracks {
                let who = Fetcher(t.request), parts = t.parts.map { [$0.first!, $0.last!] } ?? [StreamPlan.Part(url: t.request.url, range: 0..<1)]
                for p in parts where p.bytes == nil {
                    let at = p.range?.lowerBound ?? 0, (_, http) = try await who.piece(of: p.url, at..<at + 1)
                    XCTAssertTrue((200..<300).contains(http.statusCode), "\(http.statusCode)")
                }
                print("   \(c.label): \(t.isVideo ? "picture" : "sound") \(t.id), \(t.container), \(t.parts.map { "\($0.count) pieces" } ?? "a file")\(t.size.map { ", \($0 / 1_000_000) MB" } ?? "") from \((t.parts?.last?.url ?? t.request.url).host ?? "")")
            }
        }
    }

    func testYouTube() async throws { try await look("https://www.youtube.com/watch?v=aqz-KE-bpKQ") }
    func testTED() async throws { try await look("https://www.ted.com/talks/tim_urban_inside_the_mind_of_a_master_procrastinator") }
    func testArchive() async throws { try await look("https://archive.org/details/BigBuckBunny_124") }
    func testWikimedia() async throws { try await look("https://commons.wikimedia.org/wiki/File:Big_Buck_Bunny_4K.webm") }
    func testPlainPage() async throws { try await look("https://www.w3schools.com/html/html5_video.asp") }
}
