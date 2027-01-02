import Network
import XCTest
@testable import DownpourCore

/// Videos that come in pieces or as two files, from the list down to the finished file.
@MainActor
final class StreamTests: XCTestCase {
    private var home: URL!
    private let page = URL(string: "https://site.example/watch")!, realHome = ProcessInfo.processInfo.environment["DOWNPOUR_HOME"]

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("DOWNPOUR_NO_TOOLS", "1", 1) // hardly anybody has ffmpeg
    }
    override func tearDown() async throws {
        unsetenv("DOWNPOUR_NO_TOOLS"); unsetenv("DOWNPOUR_FENCE_ALSO")
        if let realHome { setenv("DOWNPOUR_HOME", realHome, 1) } else { unsetenv("DOWNPOUR_HOME") }
        try? FileManager.default.removeItem(at: home)
    }

    /// A stand-in for yt-dlp: a shell script that knows how often it has been asked, as `$n`.
    private func pretend(_ script: String) throws {
        let engine = home.appendingPathComponent("engine/Tools/yt-dlp"), file = engine.appendingPathComponent("yt-dlp_macos")
        try FileManager.default.createDirectory(at: engine, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: calls)
        try "#!/bin/bash\nread page\necho x >> '\(calls.path)'\nn=0; while read l; do n=$((n + 1)); done < '\(calls.path)'\n\(script)\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        setenv("DOWNPOUR_HOME", home.appendingPathComponent("engine").path, 1); setenv("DOWNPOUR_FENCE_ALSO", "/bin", 1)
    }
    private var calls: URL { home.appendingPathComponent("engine/Tools/cache/calls") }
    private var asked: Int { (try? String(contentsOf: calls, encoding: .utf8))?.filter { $0 == "x" }.count ?? 0 }

    /// An HLS video in twelve pieces of about 200 KB. The same number of seconds, whatever is in them.
    private struct Clip {
        let whole: Data, files: [String: Data]
        init(seed: UInt64, width: UInt32 = 1920) {
            var reel = Reel.picture(count: 48, size: 45_000..<55_000, seed: seed)
            reel.perPiece = 4
            reel.size.0 = width
            let data = reel.inPieces
            var list = "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-MAP:URI=\"head.mp4\"\n", pieces = ["head.mp4": reel.head], at = reel.head.count
            func size(_ i: Int) -> Int { data[i..<i + 4].reduce(0) { $0 << 8 | Int($1) } }
            for n in 0..<12 {
                let end = at + size(at) + size(at + size(at)) // its table, and what is in it
                pieces["\(n).m4s"] = data.subdata(in: at..<end)
                list += "#EXTINF:0.133,\n\(n).m4s\n"
                at = end
            }
            pieces["list.m3u8"] = Data((list + "#EXT-X-ENDLIST\n").utf8)
            whole = data
            files = pieces
        }
        /// - Parameter until: this piece and what comes after it is refused.
        func replies(at folder: String, until: Int = 12) -> [String: PageServer.Reply] {
            Dictionary(uniqueKeysWithValues: files.map { name, data in ("/\(folder)/\(name)", PageServer.Reply(type: "video/mp4", body: data, status: (Int(name.prefix { $0.isNumber }) ?? -1) < until ? 200 : 403)) })
        }
    }

    private func center() -> DownloadCenter {
        let c = DownloadCenter(home: home.appendingPathComponent("support"))
        c.settings.folder = home.appendingPathComponent("Downloads").path
        return c
    }
    private func offer(_ server: PageServer, _ folder: String, name: String = "Film.mp4", page: URL? = nil) -> DownloadCenter.Offer {
        let list = server.base.appendingPathComponent(folder + "/list.m3u8")
        return .init(request: RequestSpec(url: list), name: name, source: .hls(playlist: list, audio: nil), page: page ?? self.page)
    }
    private func see(_ what: String, _ seconds: Double = 20, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Since it was begun, Downpour may have learned to pick the better sound. That is no reason to fetch gigabytes of pictures again.
    func testAFilmGoesOnWithAnotherSound() {
        let c = center(), here = URL(string: "http://127.0.0.1:9/film.mpd")!
        func offer(_ video: String?, _ audio: String) -> DownloadCenter.Offer { .init(request: RequestSpec(url: here), name: video == nil ? "Film.m4a" : "Film.mp4", source: .dash(manifest: here, video: video, audio: audio), page: page) }
        let film = c.add(offer("1080p", "surround")), song = c.add(offer(nil, "surround"))
        XCTAssertNil(c.claimStream(offer("720p", "surround")))
        XCTAssertNil(c.claimStream(offer(nil, "stereo")))
        XCTAssertTrue(c.claimStream(offer("1080p", "stereo")) === film)
        XCTAssertTrue(c.claimStream(offer(nil, "surround")) === song)
    }

    func testAnExpiredVideoGoesOnFromTheBrowser() async throws {
        let film = Clip(seed: 1), other = Clip(seed: 2)
        let server = try PageServer(film.replies(at: "old", until: 8).merging(film.replies(at: "new")) { a, _ in a }.merging(other.replies(at: "other")) { a, _ in a }.merging(["/gone/list.m3u8": .init(body: Data(), status: 410)]) { a, _ in a })
        let c = center(), d = c.add(offer(server, "old"))
        c.begin(d)
        try await see("the refusal") { d.status == .failed }
        XCTAssertEqual(d.record.error, .linkExpired(403))
        let kept = d.record.received
        XCTAssertGreaterThan(kept, 1_500_000)

        // Not this one: another page, another name, or not even a stream.
        XCTAssertNil(c.claimStream(offer(server, "new", page: URL(string: "https://site.example/other")!)))
        XCTAssertNil(c.claimStream(offer(server, "new", name: "Other.mp4")))
        XCTAssertNil(c.claimStream(.init(request: RequestSpec(url: server.base), name: "Film.mp4", page: page)))

        // Another quality: as many pieces, just as long. What is there stays as it is.
        XCTAssertTrue(c.claimStream(offer(server, "other")) === d)
        try await see("the comparison") { d.status == .failed && d.record.error != .linkExpired(403) }
        XCTAssertEqual(d.record.error, .differentFile)
        XCTAssertEqual(d.record.received, kept)
        XCTAssertEqual(d.record.source, offer(server, "old").source)

        // The right one, with new addresses.
        XCTAssertTrue(c.claimStream(offer(server, "new")) === d)
        try await see("the film") { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: d.record.file), try joined(film))
        XCTAssertEqual(server.requests.filter { $0.hasPrefix("/new/") && $0.hasSuffix(".m4s") }.count, 5, "four that were missing, and one to compare")

        // Its playlist can go before its pieces do.
        let late = c.add(offer(server, "gone"))
        c.begin(late)
        try await see("the other refusal") { late.status == .failed }
        XCTAssertEqual(late.record.error, .linkExpired(410))
    }

    /// A queue that keeps its files up to date needs what the browser has said for the next look. But nobody looks at a video again.
    func testAVideoKeepsNoSecrets() async throws {
        let server = try PageServer(Clip(seed: 6).replies(at: "film")), c = center()
        c.settings.queues[0].keepsUpToDate = true
        var offer = offer(server, "film")
        offer.request.headers = ["X-Token": "secret"]
        offer.request.others = [.init(url: server.base.appendingPathComponent("key"), headers: ["Authorization": "Bearer secret"])]
        let d = c.add(offer)
        c.enqueue([d]); c.startQueue()
        try await see("the film") { d.status == .finished && d.record.ready == nil }
        XCTAssertTrue(d.record.request.others.isEmpty && d.record.request.headers.isEmpty)
        c.save()
        XCTAssertNil(try Data(contentsOf: home.appendingPathComponent("support/downloads.json")).range(of: Data("secret".utf8)))
    }

    /// Some servers hand out a cookie with the playlist, and only who brings it along gets the rest. Whoever pastes an address has no browser that does that for them.
    func testACookieThatComesWithThePlaylist() async throws {
        let film = Clip(seed: 7), pass = ["Set-Cookie": "pass=42; Path=/"], lock = Lock(), whole = try joined(film), pieces = (0..<12).map { "film/\($0).m4s" }
        func manifest(_ inside: String) -> PageServer.Reply { .init(type: "application/dash+xml", body: Data("<MPD mediaPresentationDuration='PT1.6S'><Period><AdaptationSet mimeType='video/mp4'><Representation id='1' bandwidth='1000'>\(inside)</Representation></AdaptationSet></Period></MPD>".utf8), headers: pass) }
        var replies = film.replies(at: "film").merging(film.replies(at: "inner")) { a, _ in a }
        replies["/film/whole.mp4"] = .init(type: "video/mp4", body: film.whole)
        // Everything up to here takes the cookie, and what follows hands it out: a playlist, an overview, a server on the way, and manifests.
        let needs = replies.mapValues { _ in "pass=42" }
        var closed = String(decoding: film.files["list.m3u8"]!, as: UTF8.self).replacingOccurrences(of: "URI=\"", with: "URI=\"film/")
        closed = closed.replacingOccurrences(of: "#EXTINF:0.133,\n0.m4s", with: "#EXT-X-KEY:METHOD=AES-128,URI=\"film/key\",IV=0x\(lock.iv.map { String(format: "%02x", $0) }.joined())\n#EXTINF:0.133,\n0.m4s").replacingOccurrences(of: ".133,\n", with: ".133,\nclosed/")
        for name in film.files.keys where name.hasSuffix(".m4s") { replies["/closed/\(name)"] = .init(type: "video/mp4", body: try lock.whole(film.files[name]!, "AES-128")) }
        replies["/film/key"] = .init(type: "application/octet-stream", body: lock.key)
        replies["/list.m3u8"] = .init(type: "application/vnd.apple.mpegurl", body: Data(closed.utf8), headers: pass)
        replies["/all.m3u8"] = .init(type: "application/vnd.apple.mpegurl", body: Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=9000,RESOLUTION=1920x1080\ninner/list.m3u8\n".utf8), headers: pass)
        replies["/go.m3u8"] = .init(body: Data(), headers: pass.merging(["Location": "/inner/list.m3u8"]) { a, _ in a }, status: 302)
        replies["/pieces.mpd"] = manifest("<SegmentList duration='1'><Initialization sourceURL='film/head.mp4'/>\(pieces.map { "<SegmentURL media='\($0)'/>" }.joined())</SegmentList>")
        replies["/whole.mpd"] = manifest("<BaseURL>film/whole.mp4</BaseURL>")
        let server = try PageServer(replies, needs: needs.merging(["/film/key": "pass=42", "/closed/5.m4s": "pass=42"]) { a, _ in a }), home = home!
        @Sendable func at(_ address: String) -> URL { server.base.appendingPathComponent(address) }
        @Sendable func fetch(_ address: String, _ source: MediaSource) async -> Data {
            do { return try await Data(contentsOf: StreamDownload(spec: RequestSpec(url: at(address)), source: source, work: home.appendingPathComponent(UUID().uuidString)).run()) } catch { XCTFail("\(address): \(error)"); return Data() }
        }
        async let list = fetch("list.m3u8", .hls(playlist: at("list.m3u8"), audio: nil)), all = fetch("all.m3u8", .hls(playlist: at("inner/list.m3u8"), audio: nil)), go = fetch("go.m3u8", .hls(playlist: at("go.m3u8"), audio: nil))
        async let parts = fetch("pieces.mpd", .dash(manifest: at("pieces.mpd"), video: "1", audio: nil)), one = fetch("whole.mpd", .dash(manifest: at("whole.mpd"), video: "1", audio: nil))
        for (name, film) in await [("a playlist, with a key", list), ("an overview", all), ("a server on the way", go), ("a manifest with pieces", parts), ("a manifest with a single file", one)] { XCTAssertEqual(film, whole, name) }
        // Nobody asks an overview for no reason.
        XCTAssertEqual(server.requests.filter { $0 == "/all.m3u8" }.count, 1)
    }

    /// What it should be in the end.
    private func joined(_ clip: Clip, without missing: Int? = nil) throws -> Data {
        let work = home.appendingPathComponent("expected"), whole = home.appendingPathComponent("whole.mp4")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try (0..<12).filter { $0 != missing }.reduce(clip.files["head.mp4"]!) { $0 + clip.files["\($1).m4s"]! }.write(to: whole)
        return try Data(contentsOf: MP4Joiner.join([whole], in: work))
    }

    /// Storage that doesn't let strangers look around says the same when there is nothing as when somebody mustn't have it. But everything else comes.
    func testAPieceThatIsRefusedForGood() async throws {
        let film = Clip(seed: 8), rest = try joined(film, without: 5), folder = home!
        try await withThrowingTaskGroup(of: Void.self) { group in
            for status in [403, 410] {
                let server = try PageServer(film.replies(at: "film").merging(["/film/5.m4s": .init(body: Data("no".utf8), status: status)]) { $1 }), list = server.base.appendingPathComponent("film/list.m3u8")
                group.addTask {
                    let job = StreamDownload(spec: RequestSpec(url: list), source: .hls(playlist: list, audio: nil), work: folder.appendingPathComponent("\(status)")), file = try await job.run()
                    XCTAssertEqual(try Data(contentsOf: file), rest, "\(status)")
                    XCTAssertEqual(job.snapshot().note, "One of 13 pieces isn’t on the server any more, so there is a short gap.", "\(status)")
                    XCTAssertGreaterThan(server.requests.count { $0.hasSuffix("m3u8") }, 1, "\(status): a new look could have helped")
                }
            }
            try await group.waitForAll()
        }
    }

    /// An address can expire when nearly everything is there. That little is no reason to do without it, because a new one brings the rest.
    func testAnAddressThatExpiresAtTheEnd() async throws {
        let film = Clip(seed: 9), whole = try joined(film), work = home.appendingPathComponent("work")
        nonisolated(unsafe) var left = 12 // the opening, and all but one
        let server = try FlexServer { q in
            if q.path.hasSuffix("m3u8") { return .init(status: 200, body: film.files["list.m3u8"]!) }
            left -= 1
            return left < 0 ? .init(status: 403) : .init(status: 200, body: film.files[String(q.path.dropFirst())]!)
        }, list = server.url("/list.m3u8")
        func fetch() async throws -> URL { try await StreamDownload(spec: RequestSpec(url: list), source: .hls(playlist: list, audio: nil), work: work).run() }
        do { _ = try await fetch(); XCTFail("one is missing") } catch { XCTAssertEqual(error as? DownloadError, .linkExpired(403)) }
        let before = server.log.count
        left = .max
        let file = try await fetch()
        XCTAssertEqual(try Data(contentsOf: file), whole)
        XCTAssertEqual(server.log.dropFirst(before).count { !$0.path.hasSuffix("m3u8") }, 2, "the one that was missing, and one to compare")
    }

    /// Every look at the playlist gives new addresses, but they don't last long. What has been asked for before comes from a cache, which doesn't care.
    func testAddressesThatExpireAgainAndAgain() async throws {
        let film = Clip(seed: 11), whole = try joined(film), work = home.appendingPathComponent("work")
        nonisolated(unsafe) var looks = 0, left = 0, cache = Set<String>()
        let server = try FlexServer { q in
            let name = String(q.path.dropFirst().prefix { $0 != "?" }), file = film.files[name]!
            if name == "list.m3u8" {
                looks += 1
                left = [7, 5, 12][min(looks, 3) - 1] // the opening and six, all but one of the others, and then as many as anybody wants
                return .init(status: 200, body: Data(String(decoding: file, as: UTF8.self).replacingOccurrences(of: "m4s", with: "m4s?\(looks)").utf8))
            }
            if !cache.contains(name) { guard left > 0, name == "head.mp4" || q.path.hasSuffix("?\(looks)") else { return .init(status: 403) }; left -= 1; cache.insert(name) }
            return .init(status: 200, body: file)
        }, list = server.url("/list.m3u8"), job = StreamDownload(spec: RequestSpec(url: list), source: .hls(playlist: list, audio: nil), work: work), file = try await job.run()
        XCTAssertEqual(try Data(contentsOf: file), whole)
        XCTAssertNil(job.snapshot().note)
        XCTAssertEqual(looks, 3)
    }

    /// When the power goes in the first seconds, there is nothing but the opening, and many pieces that are cut off somewhere. That isn't another video.
    func testAfterACrashAtTheBeginning() async throws {
        let film = Clip(seed: 13), server = try PageServer(film.replies(at: "film", until: 0).merging(film.replies(at: "later")) { a, _ in a }), work = home.appendingPathComponent("work")
        func job(_ folder: String) -> StreamDownload { let list = server.base.appendingPathComponent(folder + "/list.m3u8"); return StreamDownload(spec: RequestSpec(url: list), source: .hls(playlist: list, audio: nil), work: work) }
        do { _ = try await job("film").run(); XCTFail("most of it was refused") } catch {}
        for n in 1...8 { try Data(count: 400_000).write(to: work.appendingPathComponent(String(format: "picture-.%06d.tmp", n))) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent("picture-.part").path), "the files have other names now")
        let file = try await job("later").run()
        XCTAssertEqual(try Data(contentsOf: file), try joined(film))
    }

    private func manifest(_ seconds: String, _ inside: String = "duration='4'/>") -> PageServer.Reply {
        .init(type: "application/dash+xml", body: Data("<MPD mediaPresentationDuration='PT\(seconds)S'><Period><AdaptationSet mimeType='video/mp4'><SegmentTemplate timescale='30' startNumber='0' initialization='head.mp4' media='$Number$.m4s' \(inside)<Representation id='v' bandwidth='9'/></AdaptationSet></Period></MPD>".utf8))
    }

    /// Some manifests only say how long a piece is. Picture and sound hardly ever end at the very same moment, so one of them can have a piece less than it seems.
    func testAPieceThatWasNeverThere() async throws {
        let film = Clip(seed: 7), whole = try joined(film), folder = home!
        try await withThrowingTaskGroup(of: Void.self) { group in
            for status in [404, 403, 410] {
                let server = try PageServer(film.replies(at: "film").merging(["/film/m.mpd": manifest("1.65"), "/film/12.m4s": .init(body: Data("no".utf8), status: status)]) { $1 }), url = server.base.appendingPathComponent("film/m.mpd")
                group.addTask {
                    let job = StreamDownload(spec: RequestSpec(url: url), source: .dash(manifest: url, video: "v", audio: nil), work: folder.appendingPathComponent("\(status)")), file = try await job.run()
                    XCTAssertEqual(try Data(contentsOf: file), whole, "\(status)")
                    XCTAssertNil(job.snapshot().note, "\(status): nothing is missing")
                    XCTAssertTrue(server.requests.contains("/film/12.m4s"), "it could have been there")
                }
            }
            try await group.waitForAll()
        }
    }

    /// The manifest doesn't list the pieces, and the last one isn't there. But it says how long the film is, so there has to be one.
    func testTheEndOfAFilmIsMissing() async throws {
        let film = Clip(seed: 15), server = try PageServer(film.replies(at: "film").merging(["/film/m.mpd": manifest("1.6"), "/film/11.m4s": .init(body: Data("no".utf8), status: 404)]) { $1 }), url = server.base.appendingPathComponent("film/m.mpd")
        let job = StreamDownload(spec: RequestSpec(url: url), source: .dash(manifest: url, video: "v", audio: nil), work: home.appendingPathComponent("work")), file = try await job.run()
        XCTAssertEqual(try Data(contentsOf: file), try joined(film, without: 11)); XCTAssertNotNil(job.snapshot().note)
    }

    /// A site can pack a video anew, with other names for everything. A film without its sound is worth less than a word about that.
    func testAManifestWithOtherNames() async throws {
        let server = try PageServer(Clip(seed: 12).replies(at: "film").merging(["/film/m.mpd": manifest("1.6")]) { $1 }), url = server.base.appendingPathComponent("film/m.mpd")
        for (video, audio) in [("v", "a"), ("w", nil), (nil, "a")] as [(String?, String?)] {
            do { let file = try await StreamDownload(spec: RequestSpec(url: url), source: .dash(manifest: url, video: video, audio: audio), work: home.appendingPathComponent("work")).run(); XCTFail("made \(file.lastPathComponent)") } catch { XCTAssertEqual(error as? DownloadError, StreamPlan.gone) }
        }
        XCTAssertFalse(server.requests.contains { $0.hasSuffix(".m4s") })
    }

    /// Earlier versions sometimes counted one piece more. What they have begun goes on all the same.
    func testGoingOnWithOnePieceLess() async throws {
        let film = Clip(seed: 10), work = home.appendingPathComponent("work"), server = try PageServer(film.replies(at: "film").merging(film.replies(at: "old", until: 8)) { a, _ in a }.merging(["/old/m.mpd": manifest("1.6", "><SegmentTimeline><S t='0' d='4' r='12'/></SegmentTimeline></SegmentTemplate>"), "/film/m.mpd": manifest("1.6")]) { $1 })
        func job(_ folder: String) -> StreamDownload { let url = server.base.appendingPathComponent(folder + "/m.mpd"); return StreamDownload(spec: RequestSpec(url: url), source: .dash(manifest: url, video: "v", audio: nil), work: work) }
        let first = job("old")
        first.start()
        let there = Int64((0..<8).reduce(film.files["head.mp4"]!.count) { $0 + film.files["\($1).m4s"]!.count })
        try await see("what there is") { first.snapshot().received >= there }
        await withCheckedContinuation { c in first.stop { c.resume() } }
        let file = try await job("film").run()
        XCTAssertEqual(try Data(contentsOf: file), try joined(film))
        XCTAssertEqual(server.requests.count { $0.hasPrefix("/film/") && $0.hasSuffix(".m4s") }, 5, "four that were missing, and one to compare")
    }

    /// The opening of a video says how the rest is packed. With that of another quality, the whole film would be rubbish.
    func testAnotherQualityAfterABadStart() async throws {
        let large = Clip(seed: 4), small = Clip(seed: 5, width: 640), server = try PageServer(large.replies(at: "large", until: 0).merging(small.replies(at: "small")) { a, _ in a })
        let c = center(), d = c.add(offer(server, "large"))
        c.begin(d)
        try await see("the refusal") { d.status == .failed }
        XCTAssertEqual(d.record.received, Int64(large.files["head.mp4"]!.count), "nothing but the opening")
        XCTAssertTrue(c.claimStream(offer(server, "small")) === d)
        try await see("the film") { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: d.record.file), try joined(small))
    }

    /// The space for the joined video is needed as well.
    func testNoRoomForASecondCopy() async throws {
        let disk = try SmallDisk()
        defer { disk.giveBack() }
        let picture = try MiniServer(size: 36_000_000), sound = try MiniServer(size: 100_000), work = disk.url.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work) }
        picture.speed = 200_000
        func track(_ kind: String, _ s: MiniServer) -> String { "<AdaptationSet mimeType='\(kind)/mp4'><Representation id='1' bandwidth='1000'><BaseURL>\(s.url)</BaseURL></Representation></AdaptationSet>" }
        let server = try PageServer(["/m.mpd": .init(type: "application/dash+xml", body: Data("<MPD mediaPresentationDuration='PT9S'><Period>\(track("video", picture))\(track("audio", sound))</Period></MPD>".utf8))]), url = server.base.appendingPathComponent("m.mpd")
        let job = StreamDownload(spec: RequestSpec(url: url), source: .dash(manifest: url, video: "1", audio: "1"), work: work), began = Date()
        do { _ = try await job.run(); XCTFail("there is no room") } catch { XCTAssertEqual(error as? DownloadError, .diskFull(needed: 36_100_000)) }
        XCTAssertLessThan(Date().timeIntervalSince(began), 5, "at the start, not at the end")
    }

    /// Sound as it comes in a stream. Nobody listens to it here.
    private func stream(frames: Int) throws -> Muxer.Input {
        let size = 2000, head: [UInt8] = [0xFF, 0xF1, 0x4C, 0x80 | UInt8(size >> 11), UInt8(size >> 3 & 0xFF), UInt8(size & 7) << 5 | 0x1F, 0xFC], file = home.appendingPathComponent("a.aac")
        try (0..<frames).reduce(into: Data()) { d, _ in d += head + [UInt8](repeating: 7, count: size - head.count) }.write(to: file)
        return .init(url: file, container: "aac", isVideo: false)
    }

    /// It must not pass for finished, with a file that hardly any player opens.
    func testPausingWhileJoining() async throws {
        let input = try stream(frames: 5000), folder = home!, task = Task { try await Muxer.mux([input], in: folder) }
        task.cancel()
        do { let file = try await task.value; XCTFail("made \(file.lastPathComponent)") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["a.aac"])
        let file = try await Muxer.mux([input], in: folder)
        XCTAssertEqual(file.lastPathComponent, "output.mp4")
    }

    func testNoRoomToConvert() async throws {
        let disk = try SmallDisk(), input = try stream(frames: 15_000), work = disk.url.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work); disk.giveBack() }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try disk.leave(15_000_000)
        do { let file = try await Muxer.mux([input], in: work); XCTFail("made \(file.lastPathComponent)") } catch { XCTAssertEqual(DownloadError(error), .diskFull(needed: 30_000_000)) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [])

        XCTAssertEqual(DownloadError(CocoaError(.fileWriteOutOfSpace)), .diskFull(needed: 0))
        XCTAssertEqual(DownloadError.diskFull(needed: 0).message, "There isn’t enough disk space.")
    }

    /// The number is there so that people know how much to clear away. One piece isn't enough.
    func testAFullDiskSaysHowMuchIsNeeded() async throws {
        let disk = try SmallDisk(), film = Clip(seed: 3), server = try PageServer(film.replies(at: "film")), list = server.base.appendingPathComponent("film/list.m3u8"), size = Int64(film.whole.count)
        let work = disk.url.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work); disk.giveBack() }
        try disk.leave(1_500_000)
        func fetch() async throws -> URL { try await StreamDownload(spec: RequestSpec(url: list), source: .hls(playlist: list, audio: nil), work: work).run() }
        do { _ = try await fetch(); XCTFail("there is no room") } catch {
            guard case .diskFull(let needed) = DownloadError(error) else { return XCTFail("\(error)") }
            XCTAssertTrue((size - 1_500_000...2 * size + 1000).contains(needed), "\(needed) of \(size)")
        }
        disk.makeRoom()
        let file = try await fetch()
        XCTAssertGreaterThan(try Data(contentsOf: file).count, film.whole.count / 2)
        XCTAssertLessThan(server.requests.filter { $0.hasSuffix(".m4s") }.count, 24, "from the beginning")
    }

    /// Two qualities of one video. The engine is only asked once, and the answer is for both, even if the first loses interest.
    func testPausingOneOfTwoFromTheSamePage() async throws {
        let sound = Reel.sound(count: 300, size: 900..<1100).ordinary, server = try PageServer(["/a.m4a": .init(type: "audio/mp4", body: sound), "/b.m4a": .init(type: "audio/mp4", body: sound)])
        let formats = ["a", "b"].map { "{\"format_id\":\"\($0)\",\"ext\":\"m4a\",\"vcodec\":\"none\",\"acodec\":\"mp4a\",\"protocol\":\"http\",\"url\":\"\(server.base)/\($0).m4a\"}" }.joined(separator: ",")
        try pretend("SECONDS=0; while [ $SECONDS -lt 3 ]; do :; done\necho '{\"title\":\"Rain\",\"formats\":[\(formats)]}'")

        let c = center(), list = ["a", "b"].map { id in c.add(.init(request: RequestSpec(url: page), name: id + ".m4a", source: .tool(page: page, format: id, quality: "audio", ext: "m4a"), page: page)) }
        c.begin(list[0])
        try await see("the question") { asked > 0 }
        c.begin(list[1])
        try await Task.sleep(for: .milliseconds(300))
        c.pause(list[0])
        try await see("the first to stop", 1.5) { list[0].live.phase == .stopped }
        try await see("the other one") { list[1].status == .finished && list[1].record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: list[1].record.file), sound)
        XCTAssertEqual(list[0].status, .paused)
        XCTAssertEqual(asked, 1)
    }

    /// Without a network, it waits for as long as that takes. If there is one, and the site can't be reached, only for a while.
    func testYtDlpWaitsForTheNetwork() async throws {
        defer { Reachability.shared.become(true) }
        func fetch(_ name: String) -> Task<Void, Error> {
            let track = StreamPlan.Track(isVideo: true, request: RequestSpec(url: page), parts: [], container: "mp4", id: "v")
            let job = ToolDownload(page: page, item: 1, as: RequestSpec(url: page), [track], to: [home.appendingPathComponent(name)], work: home.appendingPathComponent(name + "-work"), connections: 4, proxy: nil, limiters: [], patience: 0.5)
            return Task { try await job.run() }
        }
        let refusal = "printf 'ERROR: \\r[download] Got error: [Errno 61] Connection refused. Giving up after 10 retries\\nERROR: fragment 1 not found, unable to continue\\n' >&2; exit 1"
        try pretend("while [ $# -gt 0 ]; do if [ \"$1\" = -o ]; then to=\"${2%%%*}v.mp4\"; fi; shift; done\nif [ $n -lt 3 ]; then \(refusal); fi\necho film > \"$to\"; echo \"FILE|v|$to\"")
        // macOS says what there is as soon as anybody wants to know, and would get in the way later.
        _ = Reachability.shared.isOnline
        try await Task.sleep(for: .milliseconds(300))
        Reachability.shared.become(false)
        let patient = fetch("patient.mp4")
        try await see("the first try") { Reachability.shared.become(false); return asked == 1 }
        for _ in 0..<10 { Reachability.shared.become(false); try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(asked, 1)
        Reachability.shared.become(true)
        try await see("the second try") { asked == 2 }
        // This one counts, and there is nobody who would wait any longer. Or the third one brings it.
        _ = try? await patient.value
        try pretend(refusal)
        do { try await fetch("never.mp4").value; XCTFail("there is nothing") } catch { XCTAssertEqual(error as? DownloadError, .network("The site can’t be reached at the moment.")) }
        XCTAssertLessThan(asked, 4)
    }

    /// The engine goes wherever a website leads it. Programs on this Mac are none of that one's business, except for a proxy.
    func testWebsitesDontGetAtThisMacThroughTheEngine() async throws {
        let program = try PageServer([:]), proxy = try PageServer([:]), ports = [program, proxy].map { $0.base.port! }, hosts = ["127.0.0.1", "localhost", "0.0.0.0", "::ffff:127.0.0.1"]
        try pretend("for a in \(hosts.joined(separator: " ")); do for p in \(ports[0]) \(ports[1]); do if (exec 3<>/dev/tcp/$a/$p) 2>/dev/null; then echo \"$a $p\"; fi; done; done")
        func reached(from page: URL, by proxy: ProxySettings? = nil) async throws -> [String] {
            String(decoding: try await EngineRoom.run(page, as: nil, [], proxy: proxy).output, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        func all(_ port: Int) -> [String] { hosts.map { "\($0) \(port)" } }
        let away = try await reached(from: page), here = try await reached(from: program.base)
        XCTAssertEqual(away, [])
        XCTAssertEqual(Set(here), Set(ports.flatMap(all)), "a page on this Mac may")
        for host in ["127.0.0.1", "localhost"] {
            let way = try await reached(from: page, by: ProxySettings(kind: .http, host: host, port: ports[1]))
            XCTAssertEqual(way, all(ports[1]), host)
        }
        let other = try await reached(from: page, by: ProxySettings(kind: .socks, host: "192.0.2.1", port: ports[1]))
        XCTAssertEqual(other, [], "a proxy on another computer")
    }

    /// For a photo, the engine has nothing but an error. The videos in the same post are there all the same.
    func testAPostWithPhotosInIt() async throws {
        let who = RequestSpec(url: page, cookies: [.init(name: "login", value: "x", domain: "site.example")]), error = "echo 'ERROR: [Instagram] C1: No video formats found!' >&2\nexit 1"
        func read(_ path: String) async throws -> [String: Any] { try await EngineRoom.shared.read(page.appendingPathComponent(path), as: who, []) }
        try pretend("echo '{\"entries\":[null,{\"id\":\"b\",\"formats\":[{\"url\":\"https://cdn.example/b.mp4\"}]},null]}'\n" + error)
        let (info, item) = EngineRoom.firstVideo(in: try await read("mixed"))
        XCTAssertEqual(info["id"] as? String, "b")
        XCTAssertEqual(item, 2)
        XCTAssertEqual(asked, 1, "a stranger wouldn't get to see more")
        for (path, nothing) in [("none", "null"), ("photos", "{\"entries\":[null,null]}")] {
            try pretend("echo '\(nothing)'\n" + error)
            do { _ = try await read(path); XCTFail(path) } catch { XCTAssertEqual((error as? EngineRoom.Problem)?.text, "The site says: No video formats found!") }
            XCTAssertEqual(asked, 2, "the cookies could be in the way")
        }
        XCTAssertEqual(EngineRoom.oneVideo(on: URL(string: "https://www.instagram.com/me/p/C1/")!).last, "1:20")
        XCTAssertEqual(EngineRoom.oneVideo(on: URL(string: "https://www.instagram.com/reel/C1/")!).last, "1")
    }

    /// Sites that cut a long title can leave half an emoji in it, and the engine passes that on.
    func testHalfAnEmojiInATitle() async throws {
        func read(_ path: String) async throws -> [String: Any] { try await EngineRoom.shared.read(page.appendingPathComponent(path), as: nil, []) }
        let answer = #"{"title":"Rain \ud83c","description":"\ud83c\udf27 all day \udf27","formats":[{"url":"https://cdn.example/a.mp4"}]}"#
        // The second one is an answer although there was a photo as well.
        for (path, end) in [("cut", ""), ("cut-among-photos", "\necho 'ERROR: No video formats found!' >&2; exit 1")] {
            try pretend("printf '%s' '\(answer)'\(end)")
            let info = try await read(path)
            XCTAssertEqual(info["title"] as? String, "Rain ?"); XCTAssertEqual(info["description"] as? String, "🌧 all day ?"); XCTAssertEqual((info["formats"] as? [Any])?.count, 1)
        }
        // What nobody can read isn't worth remembering.
        try pretend("if [ $n = 1 ]; then echo '{\"title\":'; else printf '%s' '\(answer)'; fi")
        do { _ = try await read("broken"); XCTFail("there is nothing to read") } catch {}
        let info = try await read("broken")
        XCTAssertEqual(info["title"] as? String, "Rain ?")
    }

    /// For a video that was found on a page, "1080p" is what the user would like. What it has is only known now.
    func testLessThanChosen() async throws {
        let film = Reel.both(Reel.picture(count: 60), Reel.sound(count: 90)), server = try PageServer(["/360.mp4": .init(type: "video/mp4", body: film), "/1080.mp4": .init(type: "video/mp4", body: film)]), c = center()
        func answer(_ heights: Int...) -> String { "echo '{\"formats\":[\(heights.map { "{\"format_id\":\"\($0)\",\"ext\":\"mp4\",\"height\":\($0),\"protocol\":\"http\",\"url\":\"\(server.base)/\($0).mp4\"}" }.joined(separator: ","))]}'" }
        func fetch(_ page: String) async throws -> Download {
            let page = URL(string: page)!, choice = try XCTUnwrap(MediaInspector.standardChoices(for: page, seconds: nil, soundOnly: false).first { $0.label == "1080p" })
            let d = c.add(.init(request: RequestSpec(url: page), name: "Rain.mp4", source: choice.source, page: page))
            c.begin(d)
            try await see("the film") { d.status == .finished && d.record.ready == nil }
            return d
        }
        // YouTube sometimes offers less than it has.
        try pretend("if [ $n = 1 ]; then \(answer(360)); else \(answer(360, 1080)); fi")
        let full = try await fetch("https://site.example/moody")
        XCTAssertNil(full.record.note)
        XCTAssertEqual(Set(server.requests), ["/1080.mp4"])
        XCTAssertEqual(asked, 2)
        // And some videos don't have more. Then the user gets to know, also tomorrow. The same if it doesn't like to be asked again.
        try pretend(answer(360))
        let small = try await fetch("https://site.example/old")
        XCTAssertEqual(asked, 2)
        try pretend("if [ $n = 1 ]; then \(answer(360)); else echo 'ERROR: [x] 1: Sign in to confirm that you are not a robot' >&2; exit 1; fi")
        let other = try await fetch("https://site.example/strict")
        XCTAssertEqual(other.record.note, "1080p wasn’t on offer, so this is 360p.")
        c.save()
        XCTAssertEqual(DownloadCenter(home: home.appendingPathComponent("support"), startsWorking: false)[small.id]?.record.note, "1080p wasn’t on offer, so this is 360p.")
    }

    /// The page only had a name for itself. What the video is called, the engine says when it is asked for the download.
    func testAVideoTakesItsOwnName() async throws {
        let film = Reel.both(Reel.picture(count: 60), Reel.sound(count: 90)), server = try PageServer(["/1.mp4": .init(type: "video/mp4", body: film)]), c = center()
        func pretend(_ title: String) throws { try self.pretend("echo '{\(title)\"formats\":[{\"format_id\":\"1\",\"ext\":\"mp4\",\"height\":720,\"protocol\":\"http\",\"url\":\"\(server.base)/1.mp4\"}]}'") }
        func add(_ name: String, _ path: String = "blog", needsTitle: Bool = true) -> Download { // an address of its own, because answers are remembered
            let page = page.deletingLastPathComponent().appendingPathComponent(path)
            return c.add(.init(request: RequestSpec(url: page), name: name, source: .tool(page: page, format: "", quality: "max", ext: "mp4"), page: page, needsTitle: needsTitle))
        }
        try pretend("\"title\":\"Rain / Storm\u{AD}.\",")
        let guesses = [add("Blog.mp4"), add("Blog (2).mp4")], mine = add("Blog (3).mp4"), seen = add("Blog (4).mp4"), known = add("The film.mp4", needsTitle: false)
        // Some wait until tomorrow.
        c.save()
        XCTAssertEqual(DownloadCenter(home: home.appendingPathComponent("support"), startsWorking: false).downloads.map(\.record.needsTitle), [true, true, true, true, false])
        // What the user has written or agreed to stays.
        c.rename(mine, to: "My film.mp4")
        c.confirm(seen, name: seen.record.name, folder: seen.record.folder, later: false)
        let all = guesses + [mine, seen, known]
        all.forEach(c.begin)
        try await see("all of them") { all.allSatisfy { $0.status == .finished && $0.record.ready == nil } }
        XCTAssertEqual(Set(guesses.map(\.record.name)), ["Rain - Storm.mp4", "Rain - Storm (1).mp4"], "both are there")
        XCTAssertEqual([mine, seen, known].map(\.record.name), ["My film.mp4", "Blog (4).mp4", "The film.mp4"])
        XCTAssertTrue(all.allSatisfy { FileManager.default.fileExists(atPath: $0.record.file.path) })
        // If the engine doesn't know either, the guess has to do.
        try pretend("")
        let nameless = add("Blog.mp4", "nameless")
        c.begin(nameless)
        try await see("the last one") { nameless.status == .finished && nameless.record.ready == nil }
        XCTAssertEqual(nameless.record.name, "Blog.mp4")
    }

    func testPausingWhileNobodyAnswers() async throws {
        let silent = try NWListener(using: .tcp, on: .any), ready = expectation(description: "a port")
        silent.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        silent.newConnectionHandler = { $0.start(queue: .global()) } // takes the call and says nothing
        silent.start(queue: .global())
        defer { silent.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        let c = center(), list = URL(string: "http://127.0.0.1:\(silent.port!.rawValue)/list.m3u8")!
        let d = c.add(.init(request: RequestSpec(url: list), name: "Film.mp4", source: .hls(playlist: list, audio: nil), page: page))
        c.begin(d)
        try await Task.sleep(for: .milliseconds(500))
        c.pause(d)
        try await see("the pause", 2) { d.live.phase == .stopped }
    }
}
