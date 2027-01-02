import XCTest
@testable import DownpourCore

final class ParsingTests: XCTestCase {
    func testContentDisposition() {
        let cases: [(String, String?)] = [
            (#"attachment; filename="report.pdf""#, "report.pdf"),
            ("attachment; filename=report.pdf", "report.pdf"),
            ("attachment;filename=a b.zip;size=3", "a b.zip"),
            (#"attachment; filename="fallback.txt"; filename*=UTF-8''na%C3%AFve%20caf%C3%A9.txt"#, "naïve café.txt"),
            (#"attachment; filename*=utf-8'en'%e2%82%ac%20rates.csv"#, "€ rates.csv"),
            (#"attachment; filename="semi;colon.txt""#, "semi;colon.txt"),
            (#"attachment; filename="say \"hi\".txt""#, #"say "hi".txt"#),
            (#"attachment; filename="my%20file.zip""#, "my file.zip"),
            (#"attachment; filename="100%.txt""#, "100%.txt"),
            ("attachment; filename==?UTF-8?B?0YTQsNC50LsudHh0?=", "файл.txt"),
            (#"filename="nodisposition.bin""#, "nodisposition.bin"),
            ("inline", nil), ("attachment; filename=\"\"", nil), ("", nil),
            // UTF-8 that arrived decoded as Latin-1
            (String(data: Data(#"attachment; filename="日本.zip""#.utf8), encoding: .isoLatin1)!, "日本.zip"),
        ]
        for (header, expected) in cases { XCTAssertEqual(FileNaming.dispositionName(header), expected, header) }
    }

    /// Programs that were written long ago, or with a little too much care.
    func testNamesAsServersSendThem() {
        /// The way a header arrives that isn't written in UTF-8.
        func raw(_ s: String, _ set: CFStringEncodings) -> String { String(data: s.data(using: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(set.rawValue))))!, encoding: .isoLatin1)! }
        let cases: [(String, String?)] = [
            // Quotes that nobody meant to be in the name.
            ("attachment; filename='rain.zip'", "rain.zip"), (#"attachment; filename=\"rain.zip\""#, "rain.zip"), (#"attachment; filename="\"rain.zip\"""#, "rain.zip"), ("attachment; filename=“rain.zip”", "rain.zip"), ("attachment; filename=\"Rock 'n' Roll.mp3\"", "Rock 'n' Roll.mp3"),
            // Nothing where the better name should be.
            ("attachment; filename*=UTF-8''; filename=\"rain.zip\"", "rain.zip"),
            // Other character sets, as long as they are named.
            ("attachment; filename*=GBK''%D3%EA.zip", "雨.zip"), ("attachment; filename*=Shift_JIS''%89J.zip", "雨.zip"), ("attachment; filename*=windows-1251''%D4%E0%E9%EB.zip", "Файл.zip"), ("attachment; filename*=ISO-8859-1''caf%E9.zip", "café.zip"), ("attachment; filename*=ISO-8859-1''Don%92t.zip", "Don’t.zip"), ("attachment; filename*=GB2312''%87%E5.zip", "囧.zip"), ("attachment; filename*=Shift_JIS''%87%8A.zip", "㈱.zip"),
            // As in mails, where a long name comes in several pieces.
            ("attachment; filename=\"=?UTF-8?B?6Zuo?= =?UTF-8?B?LnppcA==?=\"", "雨.zip"), ("attachment; filename=\"=?GB2312?B?0+o=?=.zip\"", "雨.zip"), ("attachment; filename=\"=?utf-8?Q?Rain=20songs_2.zip?=\"", "Rain songs 2.zip"), ("attachment; filename=\"=?broken\"", "=?broken"),
            (#"attachment; filename="100%+1.zip""#, "100%+1.zip"), (#"attachment; filename="caf%E9.zip""#, "caf%E9.zip"),
        ]
        for (header, expected) in cases { XCTAssertEqual(FileNaming.dispositionName(header), expected, header) }
        XCTAssertNotNil(FileNaming.dispositionName(String(data: "attachment; filename=\"caf\u{E9}.zip\"".data(using: .windowsCP1252)!, encoding: .isoLatin1)!)?.range(of: #"^caf.\.zip$"#, options: .regularExpression))
        // A slash can be punctuation, or a folder on the server.
        for (said, name) in [("Invoice 12/2025", "Invoice 12-2025.pdf"), ("INV/2024-25/0012.pdf", "2024-25-0012.pdf"), ("2026/05/rain.pdf", "rain.pdf"), ("../../etc/12.pdf", "12.pdf")] { XCTAssertEqual(FileNaming.name(disposition: said, url: URL(string: "https://x.com/get")!, mime: "application/pdf"), name) }
        // Which language it is can only be guessed, and with a few letters that goes wrong now and then. But the rest of the name is as it was.
        for (name, set) in [("中文资料.rar", CFStringEncodings.GB_18030_2000), ("機能表ソ.rar", .dosJapanese), ("사용설명서.rar", .dosKorean), ("Инструкция.rar", .windowsCyrillic)] {
            let made = FileNaming.dispositionName(raw("attachment; filename=\"\(name)\"", set)) ?? ""; XCTAssertTrue(made.hasSuffix(".rar") && made.count > 4, made)
        }
    }

    func testDangerousNames() {
        XCTAssertEqual(FileNaming.sanitize("../../etc/passwd"), "passwd")
        XCTAssertEqual(FileNaming.sanitize(#"C:\Users\me\file.txt"#), "file.txt")
        XCTAssertEqual(FileNaming.sanitize(".bashrc"), "bashrc")
        XCTAssertEqual(FileNaming.sanitize(".."), "download")
        XCTAssertEqual(FileNaming.sanitize("a:b\n.txt"), "a_b_.txt"); XCTAssertEqual(FileNaming.sanitize("a\u{92}b\u{7F}.txt\n"), "a_b_.txt")
        XCTAssertFalse(FileNaming.sanitize("exe.\u{202E}gpj").unicodeScalars.contains("\u{202E}"))
        let long = FileNaming.sanitize(String(repeating: "é", count: 400) + ".mp4")
        XCTAssertLessThanOrEqual(long.utf8.count, 220)
        XCTAssertTrue(long.hasSuffix(".mp4"))
    }

    func testNamesFromAddresses() {
        func name(_ s: String, _ mime: String? = nil) -> String { FileNaming.name(disposition: nil, url: URL(string: s)!, mime: mime) }
        XCTAssertEqual(name("https://x.com/a/My%20File.zip?token=1"), "My File.zip")
        XCTAssertEqual(name("https://x.com/download.php?id=4", "application/zip"), "download.zip")
        XCTAssertEqual(name("https://x.com/get/12345", "application/pdf; charset=binary"), "12345.pdf")
        XCTAssertEqual(name("https://x.com/", "text/html"), "x.com.html")
        XCTAssertEqual(name("https://x.com/app-1.2.3", "application/octet-stream"), "app-1.2.3")
    }

    /// Whatever unpacks a large archive looks for "big.7z.001", "big.7z.002" and so on. Many servers say what the whole of it is.
    func testPiecesOfAnArchiveKeepTheirNames() {
        func names(_ s: String, _ mime: String) -> [String] { [FileNaming.name(disposition: nil, url: URL(string: "https://x.com/" + s)!, mime: mime), FileNaming.name(disposition: s, url: URL(string: "https://x.com/get")!, mime: mime)] }
        for (name, mime) in [("big.7z.001", "application/x-7z-compressed"), ("big.7z.002", "text/plain"), ("big.zip.010", "application/zip"), ("film.mp4.001", "video/mp4"), ("disk.ISO.003", "application/x-iso9660-image"), ("big.part1.rar", "application/zip"), ("big.r00", "application/zip")] { XCTAssertEqual(names(name, mime), [name, name]) }
        // Three digits at the end can also be something else, and then the type is worth having.
        for (name, mime, full) in [("Show.Title.101", "video/mp4", "Show.Title.101.mp4"), ("report 12.2025", "application/pdf", "report 12.2025.pdf"), ("app-1.2.300", "application/zip", "app-1.2.300.zip"), ("download.php.001", "application/zip", "download.php.001.zip")] { XCTAssertEqual(names(name, mime), [full, full]) }
        // Somebody has typed another name for it, or this one for the whole of it.
        XCTAssertEqual(FileNaming.renaming(names("big.7z.001", "application/x-7z-compressed")[0], to: "other"), "other.7z.001"); XCTAssertEqual(FileNaming.renaming("big.zip", to: "big.zip.001"), "big.zip.001")
        // They belong where archives go, and are worth downloading like those.
        for (name, category) in [("big.7z.001", "compressed"), ("film.mp4.001", "video"), ("film.r00", "compressed"), ("film.z01", "compressed"), ("Show.Title.101", "other"), ("a.123", "other")] { XCTAssertEqual(Settings().category(for: name).id, category, name) }
        XCTAssertEqual(copied("https://x.com/big.7z.001\nhttps://x.com/big.7z.002\nhttps://x.com/film.r00\nhttps://x.com/v1.2.300"), 3)
    }

    /// Older sites write their addresses in the character set of their country, which `URL` can't read.
    func testNamesThatAreNotInUTF8() {
        func name(_ s: String, _ mime: String? = nil) -> String { FileNaming.name(disposition: nil, url: URL(string: "https://x.com/" + s)!, mime: mime) }
        // Which letters those are is for macOS to guess, and it goes by the language of the user. The rest of the name is certain.
        for (s, mime, like) in [("d/caf%E9.zip", nil, #"caf.\.zip"#), ("caf%E9.zip?a=1#b", "application/octet-stream", #"caf.\.zip"#), ("caf%E9", "application/zip", #"caf.\.zip"#), ("d%E9p/", nil, "d.p"), ("%D6%D0%CE%C4.rar", nil, #".+\.rar"#), ("%89J.rar", nil, #".+\.rar"#), ("%C4%EE%E6%E4%FC.rar", nil, #".+\.rar"#), ("%E9%00%0A.zip", nil, #".__\.zip"#)] as [(String, String?, String)] {
            XCTAssertNotNil(name(s, mime).range(of: "^\(like)$", options: .regularExpression), "\(s) is called \(name(s, mime))")
        }
        XCTAssertNotEqual(name("caf%E9.zip"), name("caf%E8.zip"), "two files that nobody can tell apart")
        XCTAssertEqual(copied("https://x.com/caf%E9.zip"), 1); XCTAssertEqual(ContentFinder.kind(of: URL(string: "https://x.com/caf%E9.zip")!), .archive, "on a page")
        // What was fine before, and what really has no name.
        XCTAssertEqual(name("caf%C3%A9.zip"), "café.zip"); XCTAssertEqual(name("d%E9p/file.zip"), "file.zip"); XCTAssertEqual(name(""), "x.com"); XCTAssertEqual(name("?a=%E9", "application/zip"), "x.com.zip"); XCTAssertEqual(name("//"), "x.com")
        // Nothing in it may lead to another folder.
        XCTAssertEqual(name("%E9%2F..%2F..%2Fetc%2Fpasswd"), "passwd")
    }

    func testEndingsThatDontSayWhatTheFileIs() {
        func name(_ s: String, _ mime: String?) -> String { FileNaming.name(disposition: nil, url: URL(string: "https://x.com/" + s)!, mime: mime) }
        // It only opens with an ending that somebody knows.
        for (s, mime, full) in [("Rain.2026.1080p", "video/mp4", "Rain.2026.1080p.mp4"), ("Meeting.Notes", "application/pdf", "Meeting.Notes.pdf"), ("rain-12.html", "application/pdf", "rain-12.pdf"), ("get.cfm?id=3", "application/pdf", "get.pdf"), ("Vol.%202.", "application/zip", "Vol. 2.zip"),
                                // These are fine, and so is what nobody here has heard of.
                                ("film.MKV", "video/mp4", "film.MKV"), ("song.mpga", "audio/mpeg", "song.mpga"), ("rain.htm", "text/html", "rain.htm"), ("rain.html", "text/plain", "rain.html"), ("rain.html", "application/octet-stream", "rain.html"), ("model.gguf", "application/zip", "model.gguf"), ("theme.skin", "application/zip", "theme.skin"), ("README", nil, "README"),
                                // What a server has for itself behind a name, and a line that ends in the middle of the address.
                                ("rain.zip;jsessionid=0A1B", "application/zip", "rain.zip"), ("photo.jpg;width=640;height=480", "image/jpeg", "photo.jpg"), ("Rain;songs=1", nil, "Rain;songs=1"), ("rain.zip%0A", "application/zip", "rain.zip")] as [(String, String?, String)] { XCTAssertEqual(name(s, mime), full) }
        XCTAssertEqual(ContentFinder.kind(of: URL(string: "https://x.com/rain.zip;jsessionid=0A1B")!), .archive); XCTAssertEqual(copied("https://x.com/rain.zip;jsessionid=0A1B"), 1)
        for (mime, ending) in [("application/x-rar", "rar"), ("application/x-gtar", "tar"), ("video/matroska", "mkv"), ("audio/x-flac", "flac"), ("application/x-debian-package", "deb")] { XCTAssertEqual(name("get/12", mime), "12." + ending) }
    }
    private func copied(_ text: String) -> Int { Links.copied(text: text, html: nil, settings: Settings(), desk: ServiceDesk()).count }

    /// Nobody has to know that the end of a name says what kind of file it is.
    func testNamesThatPeopleType() {
        func name(_ typed: String, for old: String = "export_2025-11(3).zip") -> String { FileNaming.renaming(old, to: typed) }
        for (typed, expected) in [("Lisbon with Eva", "Lisbon with Eva.zip"), ("Dr. Smith", "Dr. Smith.zip"), ("Tax form 12.2025", "Tax form 12.2025.zip"), ("Trip v2.final", "Trip v2.final.zip"), ("Trip 12/2025", "Trip 12-2025.zip"),
                                  ("Trip.", "Trip.zip"), ("Trip.ZIP", "Trip.ZIP"), ("Trip.zip", "Trip.zip"), (" Trip ", "Trip.zip"),
                                  // Another type is what somebody wants, whether macOS knows it or only the lists of types.
                                  ("notes.txt", "notes.txt"), ("Trip.vsix", "Trip.vsix"), ("Trip.cbz", "Trip.cbz"),
                                  // Words can end like one by chance.
                                  ("Intro to Node.js", "Intro to Node.js.zip"), ("Our trip to the U.S", "Our trip to the U.S.zip"),
                                  // Here, slashes are no folders.
                                  ("Trip\\Rome", "Trip-Rome.zip"), ("AC/DC 12/2026", "AC-DC 12-2026.zip"),
                                  // Only the ending is left, or not even that.
                                  ("", "export_2025-11(3).zip"), (".zip", "export_2025-11(3).zip"), (" . ", "export_2025-11(3).zip")] { XCTAssertEqual(name(typed), expected, typed) }
        for (old, typed, expected) in [("trip.mp4", "Intro to Node.js", "Intro to Node.js.mp4"), ("trip.mp4", "Our trip to the U.S", "Our trip to the U.S.mp4"), ("song.mp3", "R.E.M", "R.E.M.mp3"), ("trip.mp4", "The master.key", "The master.key.mp4"), ("talk.pdf", "Washington D.C", "Washington D.C.pdf"), ("photo.jpg", "Call at 9 a.m", "Call at 9 a.m.jpg"),
                                       ("trip.mp4", "trip.m4v", "trip.m4v"), ("trip.mp4", "trip.mp3", "trip.mp3"), ("photo.heic", "photo.jpg", "photo.jpg"), ("old.txt", "old.md", "old.md"), ("old.txt", "old.json", "old.json"), ("old.txt", "old.py", "old.py"), ("old.bin", "old.iso", "old.iso"), ("old.json", "old.txt", "old.txt"), ("old.html", "old.js", "old.js"), ("rain.c", "rain.h", "rain.h")] { XCTAssertEqual(name(typed, for: old), expected) }
        XCTAssertEqual(name("Trip", for: "photos.tar.gz"), "Trip.tar.gz")
        XCTAssertEqual(name("Trip.tar.gz", for: "photos.tar.gz"), "Trip.tar.gz")
        XCTAssertEqual(name("Trip", for: "photos.7z.001"), "Trip.7z.001")
        // A type that nobody knows here is still worth keeping.
        XCTAssertEqual(name("A small model", for: "tiny-1b.gguf"), "A small model.gguf")
        // These have none.
        for old in ["README", "report 12.2025", "download.php", "app-1.2.3"] { XCTAssertEqual(name("Trip", for: old), "Trip", old) }
        XCTAssertEqual(name("", for: "README"), "README")

        for (name, stem) in [("One window.dmg", "One window"), ("photos.tar.gz", "photos"), ("a.7z.001", "a"), ("report 12.2025", "report 12.2025"), ("README", "README"), (".zip", ".zip")] { XCTAssertEqual(FileNaming.stem(of: name), stem) }
    }

    func testNamesFromTitles() {
        for (title, expected) in [("How to use \\n in Python", "How to use -n in Python.mp4"), ("AC/DC Live 12/2026", "AC-DC Live 12-2026.mp4"), ("...", "download.mp4"), ("Rain.", "Rain.mp4")] { XCTAssertEqual(ContentFinder.file(title, "mp4"), expected) }
        XCTAssertEqual(Links.Copied(url: URL(string: "https://www.youtube.com/watch?v=aqz-KE-bpKQ")!, text: "Use \\n/\\t").offer.name, "Use -n--t.mp4")
        // What a server sends is another matter.
        XCTAssertEqual(FileNaming.sanitize("C:\\Users\\me\\rain.zip"), "rain.zip")
    }

    /// macOS takes a folder called “docs.example.app” for an app, and says that it is damaged.
    func testFoldersForWebsites() {
        for (host, folder) in [("docs.example.app", "docs.example.app website"), ("example.com", "example.com"), ("docs.example.dev", "docs.example.dev"), ("example.zip", "example.zip"), ("localhost", "localhost")] { XCTAssertEqual(FileNaming.folder(for: host), folder) }
        XCTAssertEqual(FileNaming.folder(for: nil), "Website")
    }

    func testUniqueNames() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in ["a.tar.gz", "b.txt", "b (1).txt", "c.7z.001"] { FileManager.default.createFile(atPath: dir.appendingPathComponent(n).path, contents: nil) }
        XCTAssertEqual(FileNaming.unique("a.tar.gz", in: dir).lastPathComponent, "a (1).tar.gz")
        XCTAssertEqual(FileNaming.unique("b.txt", in: dir).lastPathComponent, "b (2).txt")
        XCTAssertEqual(FileNaming.unique("c.txt", in: dir).lastPathComponent, "c.txt"); XCTAssertEqual(FileNaming.unique("c.7z.001", in: dir).lastPathComponent, "c (1).7z.001")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("example.com"), withIntermediateDirectories: true)
        XCTAssertEqual(FileNaming.unique("example.com", in: dir, isFolder: true).lastPathComponent, "example.com (1)")
    }

    func testContentRange() {
        XCTAssertEqual(ContentRange("bytes 5-9/100")?.start, 5)
        XCTAssertEqual(ContentRange("bytes 5-9/100")?.total, 100)
        XCTAssertNil(ContentRange("bytes 5-9/*")?.total)
        XCTAssertEqual(ContentRange("bytes */100")?.total, 100)
        XCTAssertNil(ContentRange("nonsense")); XCTAssertNil(ContentRange(nil))
    }

    func testPlaylistDetails() throws {
        let base = URL(string: "https://cdn.x/v/index.m3u8?t=1")!
        let p = try HLSPlaylist("""
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:7
        #EXT-X-KEY:METHOD=AES-128,URI="k,1.key",IV=0x0000000000000000000000000000002A
        #EXTINF:4.5,title, with comma
        #EXT-X-BYTERANGE:100@50
        a.ts
        #EXTINF:4,
        #EXT-X-BYTERANGE:200
        a.ts
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:1.5
        /root/b.ts
        #EXT-X-ENDLIST
        """, base: base)
        XCTAssertEqual(p.segments.map(\.range), [50..<150, 150..<350, nil])
        XCTAssertEqual(p.segments[0].key?.url.absoluteString, "https://cdn.x/v/k,1.key")
        XCTAssertEqual(p.segments[0].key?.iv?.last, 0x2A)
        XCTAssertNil(p.segments[2].key)
        XCTAssertEqual(p.segments[2].url.absoluteString, "https://cdn.x/root/b.ts")
        XCTAssertEqual(p.segments.map(\.sequence), [7, 8, 9])
        XCTAssertEqual(p.duration, 10)
        XCTAssertFalse(p.isLive); XCTAssertFalse(p.isProtected)
        XCTAssertThrowsError(try HLSPlaylist("<html>", base: base))
    }

    func testDRMIsRecognised() throws {
        let base = URL(string: "https://x/")!
        func isProtected(_ keys: String) throws -> Bool { try HLSPlaylist("#EXTM3U\n\(keys)\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST", base: base).isProtected }
        XCTAssertTrue(try isProtected(#"#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://x",KEYFORMAT="com.apple.streamingkeydelivery""#))
        XCTAssertTrue(try isProtected(#"#EXT-X-KEY:METHOD=AES-128,URI="data:x",KEYFORMAT="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed""#))
        XCTAssertFalse(try isProtected(#"#EXT-X-KEY:METHOD=AES-128,URI="k""#))
        let ours = ["AES-128", "AES-256", "AES-256-CTR", "AES-256-GCM", "SAMPLE-AES", "SAMPLE-AES-CTR"], fairPlay = #"#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://x",KEYFORMAT="com.apple.streamingkeydelivery""#, none = "#EXT-X-KEY:METHOD=NONE", piece = "\n#EXTINF:1,\nb.ts\n"
        for method in ours {
            for format in ["", ",KEYFORMAT=\"identity\"", ",KEYFORMAT=\"identity\",KEYFORMATVERSIONS=\"1\",IV=0x01"] { for address in ["k", "https://x/k", "data:text/plain;base64,AAECAwQFBgcICQoLDA0ODw=="] {
                let line = "#EXT-X-KEY:METHOD=\(method),URI=\"\(address)\"\(format)"
                XCTAssertFalse(try isProtected(line), line)
                // The same piece for several systems, in any order. Then the one that everybody can use has the same key.
                XCTAssertFalse(try isProtected(fairPlay + "\n" + line), line); XCTAssertFalse(try isProtected(line + "\n" + fairPlay), line)
                // Other pieces are only for the system: those before, or those after it.
                XCTAssertTrue(try isProtected(fairPlay + piece + line), line); XCTAssertTrue(try isProtected(line + piece + fairPlay), line)
                XCTAssertTrue(try isProtected(fairPlay + piece + none + piece + line), line)
            } }
            for system in ["com.apple.streamingkeydelivery", "urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed", "com.widevine", "com.microsoft.playready", "org.w3.clearkey", "com.huawei.wiseplay", "Identity", ""] { XCTAssertTrue(try isProtected("#EXT-X-KEY:METHOD=\(method),URI=\"k\",KEYFORMAT=\"\(system)\""), system) }
            for address in ["skd://x", "SKD://x", "file:///etc/passwd", "ftp://x/k", "urn:x"] { XCTAssertTrue(try isProtected("#EXT-X-KEY:METHOD=\(method),URI=\"\(address)\""), address) }
            XCTAssertTrue(try isProtected("#EXT-X-KEY:METHOD=\(method)"), "no address")
        }
        for method in ["SAMPLE-AES-CENC", "AES-192", "aes-128", "", "ISO-23001-7"] { XCTAssertTrue(try isProtected("#EXT-X-KEY:METHOD=\(method),URI=\"k\""), method) }
        XCTAssertTrue(try isProtected(none + piece + fairPlay)); XCTAssertFalse(try isProtected(none))
        // An overview can announce the keys. If there is one that everybody can use, the playlists behind it decide.
        func announces(_ keys: String...) throws -> Bool { try HLSPlaylist("#EXTM3U\n\(keys.joined(separator: "\n"))\n#EXT-X-STREAM-INF:BANDWIDTH=1\na.m3u8".replacingOccurrences(of: "X-KEY", with: "X-SESSION-KEY"), base: base).isProtected }
        XCTAssertTrue(try announces(fairPlay)); XCTAssertFalse(try announces(#"#EXT-X-KEY:METHOD=SAMPLE-AES,URI="k""#)); XCTAssertFalse(try announces(fairPlay, #"#EXT-X-KEY:METHOD=SAMPLE-AES,URI="k""#)); XCTAssertFalse(try announces())
    }

    func testKeysChangeInTheMiddle() throws {
        let p = try HLSPlaylist("""
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:7
        #EXT-X-MAP:URI="clear.mp4"
        #EXTINF:1,
        1.mp4
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://x",KEYFORMAT="com.apple.streamingkeydelivery"
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="a",IV=0x0A
        #EXT-X-MAP:URI="closed.mp4"
        #EXTINF:1,
        2.mp4
        #EXTINF:1,
        3.mp4
        #EXT-X-KEY:METHOD=AES-256,URI="data:text/plain,x"
        #EXT-X-MAP:URI="other.mp4"
        #EXTINF:1,
        4.mp4
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:1,
        5.mp4
        #EXT-X-ENDLIST
        """, base: URL(string: "https://x.com/v/i.m3u8")!)
        XCTAssertFalse(p.isProtected)
        XCTAssertEqual(p.segments.map { $0.key?.method }, [nil, .samples, .samples, .aes256, nil])
        XCTAssertEqual(p.segments.map { $0.key?.url.absoluteString }, [nil, "https://x.com/v/a", "https://x.com/v/a", "data:text/plain,x", nil])
        XCTAssertEqual(p.segments.map { $0.key?.iv?.last }, [nil, 10, 10, nil, nil])
        XCTAssertEqual(p.segments.map { $0.map?.url.lastPathComponent }, ["clear.mp4", "closed.mp4", "closed.mp4", "other.mp4", "other.mp4"])
        // What is only encrypted inside has a front that anybody can read.
        XCTAssertEqual(p.segments.map { $0.map?.key?.method }, [nil, nil, nil, .aes256, .aes256])
    }

    func testWhereSomethingElseBegins() throws {
        let p = try HLSPlaylist("""
        #EXTM3U
        #EXT-X-DISCONTINUITY-SEQUENCE:4
        #EXT-X-MAP:URI="film.mp4"
        #EXTINF:1,
        1.mp4
        #EXT-X-DISCONTINUITY
        #EXT-X-MAP:URI="advert.mp4"
        #EXTINF:1,
        2.mp4
        #EXTINF:1,
        3.mp4
        #EXT-X-DISCONTINUITY
        #EXT-X-DISCONTINUITY
        #EXTINF:1,
        4.mp4
        #EXT-X-ENDLIST
        """, base: URL(string: "https://x.com/v/i.m3u8")!)
        XCTAssertEqual(p.segments.map(\.isTurn), [false, true, false, true])
    }

    func testManifestTemplates() throws {
        let xml = """
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT1M0.5S"><BaseURL>media/</BaseURL><Period>
        <AdaptationSet mimeType="video/mp4"><SegmentTemplate timescale="10" startNumber="3" initialization="$RepresentationID$/i.mp4" media="$RepresentationID$/$Number%04d$.m4s">
        <SegmentTimeline><S t="0" d="200" r="1"/><S d="205"/></SegmentTimeline></SegmentTemplate>
        <Representation id="v1" bandwidth="100" width="1920" height="800"/></AdaptationSet>
        <AdaptationSet contentType="audio" mimeType="audio/mp4"><SegmentTemplate duration="20" startNumber="1" media="a-$Time$-$$.m4s"/><Representation id="a1" bandwidth="9"/></AdaptationSet>
        </Period></MPD>
        """
        let mpd = try DASHManifest(Data(xml.utf8), base: URL(string: "https://x/y/m.mpd")!)
        XCTAssertEqual(mpd.duration, 60.5)
        XCTAssertEqual(mpd.video[0].parts.map(\.url.absoluteString), ["i.mp4", "0003.m4s", "0004.m4s", "0005.m4s"].map { "https://x/y/media/v1/" + $0 })
        let audio = try XCTUnwrap(mpd.bestAudio(for: mpd.video[0]))
        XCTAssertEqual(audio.parts.map(\.url.lastPathComponent), ["a-0-$.m4s", "a-20-$.m4s", "a-40-$.m4s", "a-60-$.m4s"])
        XCTAssertEqual(MediaInspector.label(height: 800, width: 1920, fps: 23.9), "1080p")
        XCTAssertEqual(MediaInspector.label(height: 1920, width: 1080, fps: 60), "1080p60")
        XCTAssertEqual(MediaInspector.label(height: 2160, width: 3840, fps: nil), "4K")
    }

    /// A manifest can say how long the film is, and how long a piece, but not how many there are. For a computer, 18.018 / 2.002 is a little more than 9.
    func testHowManyPiecesThereAre() throws {
        func read(_ periods: [(seconds: String, template: String, timeline: String)]) throws -> [StreamPlan.Part] {
            let list = periods.map { "<Period duration='PT\($0.seconds)S'><AdaptationSet mimeType='video/mp4'><SegmentTemplate initialization='i' media='$Number$' \($0.template)>\($0.timeline)</SegmentTemplate><Representation id='v' bandwidth='9'/></AdaptationSet></Period>" }
            return try DASHManifest(Data("<MPD>\(list.joined())</MPD>".utf8), base: URL(string: "https://x.com/a.mpd")!).video[0].parts
        }
        func count(_ seconds: String, _ template: String, _ timeline: String = "") throws -> Int { try read([(seconds, template, timeline)]).count - 1 }
        for (seconds, length, expected) in [("6.006", 2002, 3), ("18.018", 2002, 9), ("600.6", 2002, 300), ("10", 2000, 5), ("10.5", 2000, 6), ("10.021", 2000, 6), ("0.5", 2000, 1), ("0.001", 2000, 1), ("0", 2000, 0)] {
            XCTAssertEqual(try count(seconds, "timescale='1000' duration='\(length)'"), expected, seconds)
            XCTAssertEqual(try count(seconds, "timescale='90000'", "<SegmentTimeline><S t='0' d='\(length * 90)' r='-1'/></SegmentTimeline>"), max(1, expected), "\(seconds), up to the end")
        }
        for n in 1...300 { XCTAssertEqual(try count(String(format: "%.3f", Double(n) * 2.002), "timescale='1000' duration='2002'"), n); XCTAssertEqual(try count(String(format: "%.3f", Double(n) * 2.002), "timescale='90000'", "<SegmentTimeline><S t='0' d='180180' r='-1'/></SegmentTimeline>"), n, "\(n), up to the end") }
        // The last one may not exist, unless somebody says so: a complete timeline, or the next period, which begins with it.
        func guesses(_ periods: (String, String, String)...) throws -> [String] { try read(periods.map { ($0.0, $0.1, $0.2) }).filter(\.isGuess).map(\.url.lastPathComponent) }
        XCTAssertEqual(try guesses(("10.5", "duration='2'", "")), ["6"]); XCTAssertEqual(try guesses(("10.5", "", "<SegmentTimeline><S t='0' d='2' r='-1'/></SegmentTimeline>")), ["6"]); XCTAssertEqual(try guesses(("10.5", "", "<SegmentTimeline><S t='0' d='2' r='5'/></SegmentTimeline>")), [])
        XCTAssertEqual(try guesses(("6.3", "timescale='10' duration='20'", ""), ("4.3", "timescale='10' duration='20' startNumber='4' presentationTimeOffset='63'", "")), ["6"])
        // If there has to be film in it, it is missed.
        for seconds in ["24", "24.7"] { XCTAssertEqual(try guesses((seconds, "duration='2'", "")), [], seconds); XCTAssertEqual(try guesses((seconds, "timescale='10' presentationTimeOffset='50'", "<SegmentTimeline><S t='50' d='20' r='-1'/></SegmentTimeline>")), [], seconds) }
    }

    /// What a DRM system protects is left out, wherever the manifest says so.
    func testProtectedManifests() async throws {
        let base = URL(string: "https://x.com/a.mpd")!, lock = "<ContentProtection schemeIdUri='urn:mpeg:dash:mp4protection:2011' value='cenc'/>", system = "<cp:ContentProtection xmlns:cp='urn:mpeg:dash:schema:mpd:2011' schemeIdUri='urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed'/>"
        func menu(_ top: String = "", _ period: String = "", _ set: String = "", _ one: String = "", sound: String = "") async throws -> [String] {
            let xml = "<MPD mediaPresentationDuration='PT60S'>\(top)<Period>\(period)<AdaptationSet mimeType='video/mp4'>\(set)<Representation id='v' bandwidth='9' height='720'>\(one)<BaseURL>v.mp4</BaseURL></Representation></AdaptationSet><AdaptationSet mimeType='audio/mp4'>\(sound)<Representation id='a' bandwidth='1'><BaseURL>a.mp4</BaseURL></Representation></AdaptationSet></Period></MPD>"
            return try await MediaInspector.stream(RequestSpec(url: base), proxy: nil, border: nil, known: (Data(xml.utf8), base)).offer.choices.map(\.label)
        }
        let clear = try await menu(), picture = try await menu("", "", lock), one = try await menu("", "", "", system), sound = try await menu(sound: lock)
        XCTAssertEqual(clear, ["720p", "Audio only"]); XCTAssertEqual(picture, ["Audio only"]); XCTAssertEqual(one, ["Audio only"]); XCTAssertEqual(sound, ["720p, no sound"])
        for (top, period, set, sound) in [(lock, "", "", ""), ("", system, "", ""), ("", "", lock, system)] {
            do { let made = try await menu(top, period, set, sound: sound); XCTFail("\(made)") } catch { XCTAssertEqual(error as? DownloadError, .protected) }
        }
    }

    func testVideosInSeveralPeriods() throws {
        /// - Parameter begin: by the clock of the video itself, in seconds. Every piece lasts two.
        func period(_ name: String, _ length: Int, from begin: Int, first: Int = 1) -> String {
            "<Period duration='PT\(length)S'><AdaptationSet mimeType='video/mp4'><SegmentTemplate timescale='10' presentationTimeOffset='\(begin * 10)' startNumber='\(first)' duration='20' initialization='\(name)/i' media='\(name)/$Number$'/><Representation id='v' bandwidth='9'/></AdaptationSet></Period>"
        }
        func read(_ periods: String...) throws -> (pieces: String, seconds: Double, isPartial: Bool) {
            let m = try DASHManifest(Data("<MPD>\(periods.joined())</MPD>".utf8), base: URL(string: "https://x.com/a.mpd")!)
            return (m.video[0].parts.map { $0.url.pathComponents.suffix(2).joined() }.joined(separator: " "), m.duration, m.isPartial)
        }
        // Adverts in front of it and in between. Whoever cut it up has listed the fourth piece on both sides of a cut.
        XCTAssertTrue(try read(period("ad", 1, from: 0), period("film", 7, from: 0), period("ad", 1, from: 0), period("film", 9, from: 7, first: 4), period("film", 4, from: 16, first: 9)) == ("filmi film1 film2 film3 film4 film5 film6 film7 film8 film9 film10", 20, false))
        // Something is cut out, so the clock jumps. Another opening. And one that has to do with nothing.
        for other in [period("film", 6, from: 40, first: 21), period("credits", 6, from: 8), period("ad", 6, from: 0)] { XCTAssertTrue(try read(period("film", 8, from: 0), other) == ("filmi film1 film2 film3 film4", 8, true)) }
        XCTAssertTrue(try read(period("film", 4, from: 0)) == ("filmi film1 film2", 4, false))
        // Far too much of everything.
        let long = "<AdaptationSet mimeType='video/mp4'><SegmentTemplate duration='1' media='$Number$'/>\((0..<9).map { "<Representation id='\($0)'/>" }.joined())</AdaptationSet>"
        let many = try DASHManifest(Data("<MPD>\(String(repeating: "<Period duration='PT99999S'>\(long)</Period>", count: 50))</MPD>".utf8), base: URL(string: "https://x.com/")!)
        XCTAssertLessThan(many.representations.reduce(0) { $0 + $1.parts.count }, 1_200_000)
    }

    /// Without ffmpeg, a WebM picture and MP4 sound can't be joined. That must be clear before everything has been fetched.
    func testSoundThatDoesntFit() async throws {
        setenv("DOWNPOUR_NO_TOOLS", "1", 1)
        defer { unsetenv("DOWNPOUR_NO_TOOLS") }
        func menu(_ list: (String, Int)...) async throws -> [MediaChoice] {
            let sets = list.enumerated().map { n, r in "<AdaptationSet mimeType='\(r.0)'><Representation id='\(n)' bandwidth='1000' \(r.1 > 0 ? "height='\(r.1)'" : "")><BaseURL>\(n)</BaseURL></Representation></AdaptationSet>" }, base = URL(string: "https://x.com/a.mpd")!
            return try await MediaInspector.stream(RequestSpec(url: base), proxy: nil, border: nil, known: (Data("<MPD mediaPresentationDuration='PT60S'><Period>\(sets.joined())</Period></MPD>".utf8), base)).offer.choices
        }
        let mixed = try await menu(("video/webm", 1080), ("video/mp4", 720), ("audio/mp4", 0)), twice = try await menu(("video/mp4", 720), ("video/webm", 720), ("audio/webm", 0)), inside = try await menu(("video/mp4", 720))
        XCTAssertEqual(mixed.map(\.label), ["1080p, no sound", "720p", "Audio only"])
        XCTAssertEqual(mixed.map(\.source), [("0", nil), ("1", "2"), (nil, "2")].map { .dash(manifest: mixed[0].url, video: $0, audio: $1) })
        XCTAssertEqual(twice.map(\.label), ["720p", "Audio only"])
        XCTAssertEqual(twice[0].source, .dash(manifest: twice[0].url, video: "1", audio: "2"))
        XCTAssertEqual(inside.map(\.label), ["720p"], "the sound may be in the same file")
    }

    /// The same quality can be there as H.264 and as AV1, which Macs before the M3 can't show. The one with more bits isn't always the better one.
    func testWhatThisMacCanShowComesFirst() async throws {
        let own = PageFormat.hasAV1
        defer { PageFormat.hasAV1 = own }
        let list = PageServer.Reply(type: "application/vnd.apple.mpegurl", body: Data("#EXTM3U\n#EXTINF:4,\na.ts\n#EXT-X-ENDLIST\n".utf8)), server = try PageServer(["/high": list, "/newer": list]), address = server.base.appendingPathComponent("all")
        func offer(_ list: [(id: String, height: Int, bandwidth: Int, codecs: String?)], isHLS: Bool) async throws -> MediaOffer {
            let lines = list.map { "#EXT-X-STREAM-INF:BANDWIDTH=\($0.bandwidth),RESOLUTION=\($0.height * 16 / 9)x\($0.height)\($0.codecs.map { ",CODECS=\"\($0),mp4a.40.2\"" } ?? "")\n\($0.id)" }
            let sets = list.map { "<Representation id='\($0.id)' bandwidth='\($0.bandwidth)' height='\($0.height)'\($0.codecs.map { " codecs='\($0)'" } ?? "")><BaseURL>\($0.id)</BaseURL></Representation>" }
            let text = isHLS ? "#EXTM3U\n" + lines.joined(separator: "\n") : "<MPD mediaPresentationDuration='PT60S'><Period><AdaptationSet mimeType='video/mp4'>\(sets.joined())</AdaptationSet></Period></MPD>"
            return try await MediaInspector.stream(RequestSpec(url: address), proxy: nil, border: nil, known: (Data(text.utf8), address)).offer
        }
        func source(_ id: String, _ isHLS: Bool) -> MediaSource { isHLS ? .hls(playlist: server.base.appendingPathComponent(id), audio: nil) : .dash(manifest: address, video: id, audio: nil) }
        for isHLS in [false, true] {
            for hasChip in [false, true] {
                PageFormat.hasAV1 = hasChip
                let both = try await offer([("older", 720, 1_500_000, "avc1.64001f"), ("newer", 720, 1_900_000, "av01.0.05M.08")], isHLS: isHLS)
                XCTAssertEqual(both.choices.map(\.source), [source(hasChip ? "newer" : "older", isHLS)])
                XCTAssertNil(both.note)
                // What isn't there in any other way is still on offer, but not without a word.
                let high = try await offer([("older", 720, 1_500_000, "avc1.64001f"), ("high", 2160, 9_000_000, "av01.0.12M.08")], isHLS: isHLS)
                XCTAssertEqual(high.choices.map(\.source), [source("high", isHLS), source("older", isHLS)])
                XCTAssertEqual(high.note, hasChip ? nil : "4K needs a player such as IINA or VLC.")
            }
            // Nobody has said what it is.
            let plain = try await offer([("older", 720, 1_500_000, nil), ("newer", 720, 1_900_000, nil)], isHLS: isHLS)
            XCTAssertEqual(plain.choices.map(\.source), [source("newer", isHLS)]); XCTAssertNil(plain.note)
        }
    }

    /// A film with several sounds. Each has a bitrate of its own by chance, and that of a dub, or of somebody who describes the pictures, can be the highest.
    func testTheSoundThatBelongsToTheFilm() async throws {
        setenv("DOWNPOUR_NO_TOOLS", "1", 1)
        defer { unsetenv("DOWNPOUR_NO_TOOLS") }
        func set(_ id: String, _ bandwidth: Int, _ language: String? = nil, role: String? = nil, help: String? = nil, channels: String? = nil, _ more: String = "") -> String {
            "<AdaptationSet mimeType='audio/mp4'\(language.map { " lang='\($0)'" } ?? "")>\(help.map { "<Accessibility schemeIdUri='urn:tva:metadata:cs:AudioPurposeCS:2007' value='\($0)'/>" } ?? "")\(role.map { "<Role schemeIdUri='urn:mpeg:dash:role:2011' value='\($0)'/>" } ?? "")\(channels.map { "<AudioChannelConfiguration schemeIdUri='urn:mpeg:dash:23003:3:audio_channel_configuration:2011' value='\($0)'/>" } ?? "")<Representation id='\(id)' bandwidth='\(bandwidth)'><BaseURL>\(id)</BaseURL></Representation>\(more)</AdaptationSet>"
        }
        let base = URL(string: "https://x.com/a.mpd")!, low = "<Representation id='low' bandwidth='64000'><BaseURL>low</BaseURL></Representation>"
        for (name, sets) in [
            ("a dub and a description", [set("film", 128_000, "en", role: "main"), set("dub", 128_900, "de", role: "dub"), set("described", 129_400, "en", role: "description")]),
            ("only the order tells", [set("film", 128_000, "en"), set("other", 129_000, "de")]), ("the main one isn’t the first", [set("other", 129_000, "de"), set("film", 128_000, "en", role: "main")]),
            ("all of them are main ones", [set("film", 128_000, "en", role: "main"), set("other", 129_000, "de", role: "main")]), ("another way to say that it is a description", [set("film", 128_000, "en", role: "main"), set("described", 129_400, "en", role: "main", help: "1")]),
            ("the better of two qualities", [set("film", 128_000, "en", role: "main", low), set("other", 192_000, "de", role: "alternate")]), ("the better one in a set of its own", [set("low", 64_000, "en", role: "main"), set("dub", 130_000, "de", role: "dub"), set("film", 128_000, "en", role: "main")]),
            ("nothing is said at all", [set("low", 64_000), set("film", 128_000)]), ("a dub with more loudspeakers", [set("film", 192_000, "en"), set("dub", 384_000, "de", channels: "6")]),
            ("more loudspeakers than most people have", [set("film", 128_000, "en", channels: "2"), set("many", 384_000, "en", channels: "6"), set("dolby", 640_000, "en", channels: "F801")]), ("only the dub is in stereo", [set("film", 384_000, "en", role: "main", channels: "F801"), set("dub", 128_000, "de", role: "dub", channels: "2")]),
            ("nothing but extras", [set("film", 96_000, "en", role: "commentary"), set("other", 128_000, "de", role: "dub")]), ("the main one is protected", [set("locked", 128_000, "en", role: "main", "<ContentProtection schemeIdUri='urn:mpeg:dash:mp4protection:2011' value='cenc'/>"), set("film", 129_000, "de", role: "dub")]),
        ] {
            let xml = "<MPD mediaPresentationDuration='PT60S'><Period><AdaptationSet mimeType='video/mp4'><Representation id='v' bandwidth='9' height='720'><BaseURL>v</BaseURL></Representation></AdaptationSet>\(sets.joined())</Period></MPD>"
            let menu = try await MediaInspector.stream(RequestSpec(url: base), proxy: nil, border: nil, known: (Data(xml.utf8), base)).offer.choices
            XCTAssertEqual(menu.map(\.source), ["v", nil].map { .dash(manifest: base, video: $0, audio: "film") }, name)
        }
    }

    /// Only the qualities say how good a sound is, and the worst is often listed first. Which language it is, the playlist says itself.
    func testTheBestSoundOfAPlaylist() async throws {
        func sound(_ url: String?, _ group: String, _ name: String, isDefault: Bool = false, language: String = "en", channels: String? = nil) -> String { "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"\(group)\",NAME=\"\(name)\",LANGUAGE=\"\(language)\",DEFAULT=\(isDefault ? "YES" : "NO")\(channels.map { ",CHANNELS=\"\($0)\"" } ?? "")\(url.map { ",URI=\"\($0)\"" } ?? "")" }
        func quality(_ url: String, _ bandwidth: Int, _ codecs: String = "avc1.4d401f,mp4a.40.2", group: String? = nil, height: Int? = nil) -> String { "#EXT-X-STREAM-INF:BANDWIDTH=\(bandwidth),CODECS=\"\(codecs)\"\(height.map { ",RESOLUTION=640x\($0)" } ?? "")\(group.map { ",AUDIO=\"\($0)\"" } ?? "")\n\(url)" }
        let list = PageServer.Reply(type: "application/vnd.apple.mpegurl", body: Data("#EXTM3U\n#EXTINF:4,\na.ts\n#EXT-X-ENDLIST\n".utf8)), server = try PageServer(Dictionary(uniqueKeysWithValues: ["best", "v1", "v2", "v3"].map { ("/\($0)", list) })), base = server.base.appendingPathComponent("all.m3u8"), best = server.base.appendingPathComponent("best")
        for (name, lines) in [
            ("a radio", [quality("low", 48_000, "mp4a.40.5"), quality("best", 320_000, "mp4a.40.2"), quality("middle", 128_000, "mp4a.40.2")]),
            ("groups", [sound("low", "a", "English", isDefault: true), sound("fr", "b", "Français"), sound("best", "b", "English", isDefault: true), quality("v1", 500_000, group: "a", height: 360), quality("v2", 3_000_000, group: "b", height: 720)]),
            ("its own sound has no address", [sound(nil, "a", "English", isDefault: true), sound("de", "a", "Deutsch"), quality("v1", 500_000, group: "a", height: 360), quality("low", 64_000, "mp4a.40.2", group: "a"), quality("best", 128_000, "mp4a.40.2", group: "a")]),
            ("more loudspeakers than most people have", [sound("best", "a", "English", isDefault: true, channels: "2"), sound("many", "b", "English", isDefault: true, channels: "6"), sound("atmos", "c", "English", isDefault: true, channels: "16/JOC"), quality("v1", 3_000_000, group: "a", height: 720), quality("v2", 3_300_000, "avc1.4d401f,ac-3", group: "b", height: 720), quality("v3", 3_500_000, "avc1.4d401f,ec-3", group: "c", height: 720)]),
            ("nobody names the group", [sound("de", "a", "Deutsch"), sound("best", "a", "English", isDefault: true), quality("v1", 3_000_000, height: 720)]),
            ("the same sound again, in another group", [sound(nil, "a", "English", isDefault: true), sound("de", "a", "Deutsch"), sound("fr", "b", "Français"), sound("best", "b", "English"), quality("v1", 3_000_000, group: "a", height: 720)]),
        ] {
            let menu = try await MediaInspector.stream(RequestSpec(url: base), proxy: nil, border: nil, known: (Data((["#EXTM3U"] + lines).joined(separator: "\n").utf8), base)).offer.choices
            XCTAssertEqual(menu.last?.label, "Audio only", name)
            XCTAssertEqual(menu.last?.source, MediaSource.hls(playlist: best, audio: nil), name)
        }
        // The film's own sound is only in the stream of the picture. None at all is better than that in another language, or with somebody who describes the pictures.
        let lines = ["#EXTM3U", sound(nil, "a", "English", isDefault: true), sound("de", "a", "Deutsch", language: "de"), sound("described", "a", "English, described"), quality("v1", 3_000_000, group: "a", height: 720)]
        let menu = try await MediaInspector.stream(RequestSpec(url: base), proxy: nil, border: nil, known: (Data(lines.joined(separator: "\n").utf8), base)).offer.choices
        XCTAssertEqual(menu.map(\.id), [server.base.appendingPathComponent("v1").absoluteString])
    }

    func testLinks() {
        XCTAssertEqual(Links.expand("http://x/a[08-11].jpg").map(\.lastPathComponent), ["a08.jpg", "a09.jpg", "a10.jpg", "a11.jpg"])
        XCTAssertEqual(Links.expand("http://x/[a-c][1-2]").count, 6)
        XCTAssertEqual(Links.find(in: "see https://a.b/c.zip and\n<https://d.e/f>, mailto:a@b.c file:///etc/passwd https://a.b/c.zip").count, 2)
        XCTAssertEqual(Links.find(in: "ftp://files.example.com/pub/a.iso").first?.host, "files.example.com")
    }

    /// Browsers leave "[" and "|" in an address as they are, also next to "%20". Here it has to lead to the same file.
    func testAddressesAsBrowsersWriteThem() {
        for (written, address) in [("https://x.com/My%20File%20[1].zip", "https://x.com/My%20File%20%5B1%5D.zip"), ("https://x.com/get?name=My%20File&ids[]=3", "https://x.com/get?name=My%20File&ids%5B%5D=3"), ("https://x.com/get?sig=a%2Fb|c", "https://x.com/get?sig=a%2Fb%7Cc"), ("ftp://x.com/a%20[1].zip", "ftp://x.com/a%20%5B1%5D.zip"),
                                   ("https://x.com/Gr%C3%B6ße.zip", "https://x.com/Gr%C3%B6%C3%9Fe.zip"), ("https://x.com/файл%20[1].zip?a=%7B^%7D", "https://x.com/%D1%84%D0%B0%D0%B9%D0%BB%20%5B1%5D.zip?a=%7B%5E%7D"),
                                   // Nothing has to be done for these.
                                   ("https://x.com/a%2Fb/c%5B1%5D?d=%25&e=(f)", "https://x.com/a%2Fb/c%5B1%5D?d=%25&e=(f)"), ("https://x.com/a[1].zip", "https://x.com/a%5B1%5D.zip"), ("https://u:p%40q@x.com:81/a%20b", "https://u:p%40q@x.com:81/a%20b"),
                                   // The name of a server has rules of its own.
                                   ("https://müller.test/a%20[1].zip", "https://xn--mller-kva.test/a%20%5B1%5D.zip"), ("http://[::1]:8080/a%20[1].zip", "http://[::1]:8080/a%20%5B1%5D.zip"), ("https://x.com?a=%20[1]", "https://x.com?a=%20%5B1%5D"),
                                   // A percent sign that only stands for itself.
                                   ("https://x.com/100%/My%20File.zip", "https://x.com/100%25/My%20File.zip"), ("https://x.com/50%zz%20%4.zip", "https://x.com/50%25zz%20%254.zip")] {
            XCTAssertEqual(Links.find(in: written).map(\.absoluteString), [address]); XCTAssertEqual(Links.entered(written).map(\.absoluteString), [address]); XCTAssertEqual(Links.url(written)?.absoluteString, address)
            if written.hasPrefix("http") { XCTAssertEqual(Links.offers(in: Data("<a href='\(written)'>x</a>".utf8)).map(\.request.url.absoluteString), [address], "in a page") }
        }
        XCTAssertEqual(Links.entered("x.com/My%20File%20[1].zip").map(\.absoluteString), ["https://x.com/My%20File%20%5B1%5D.zip"])
        // On a page, most are only a part of an address.
        let here = URL(string: "https://x.com/files/list.html?all=1")!
        for (written, address) in [("My%20File%20[1].zip", "https://x.com/files/My%20File%20%5B1%5D.zip"), ("/a%20|b.zip#c%20|", "https://x.com/a%20%7Cb.zip"), ("?a=%20[1]", "https://x.com/files/list.html?a=%20%5B1%5D"), ("//cdn.x.com/a%20[1].zip", "https://cdn.x.com/a%20%5B1%5D.zip"), ("../a b%20c.zip", "https://x.com/a%20b%20c.zip"),
                                   // Somebody has written the page by hand, perhaps on Windows.
                                   ("a\n  b%20c.zip", "https://x.com/files/a%20%20b%20c.zip"), ("old\\new%20[1].zip?a=\\", "https://x.com/files/old/new%20%5B1%5D.zip?a=%5C"), ("https://", nil), ("%", "https://x.com/files/%25")] as [(String, String?)] { XCTAssertEqual(PageScan.resolve(written, here)?.absoluteString, address) }
        // The part after the "#" can hold the key to a file, and a magnet link the addresses of its trackers.
        XCTAssertEqual(Links.find(in: "https://x.com/file/a%20b#k%20|#l").map(\.absoluteString), ["https://x.com/file/a%20b#k%20%7C%23l"])
        let magnet = Links.find(in: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=[Marsh]%20Rain%20[01-12]&tr=udp%3A%2F%2Ft.test%3A80").first
        XCTAssertEqual(magnet?.magnetName, "[Marsh] Rain [01-12]"); XCTAssertEqual(magnet?.absoluteString.hasSuffix("&tr=udp%3A%2F%2Ft.test%3A80"), true)
        XCTAssertEqual(Links.expand("https://x.com/My%20[x]%20[09-10].zip").map(\.absoluteString), ["https://x.com/My%20%5Bx%5D%2009.zip", "https://x.com/My%20%5Bx%5D%2010.zip"])
    }

    func testToolErrorsAreReadable() {
        XCTAssertEqual(EngineRoom.explain("WARNING: x\nERROR: [youtube] dQw4w9WgXcQ: Private video. Sign in").text, "The site says: Private video. Sign in")
        XCTAssertEqual(EngineRoom.explain("ERROR: Unsupported URL: https://x").text, "No downloadable video was found on this page.")
        XCTAssertTrue(EngineRoom.explain("ERROR: Unsupported URL: https://x").isUnknownPage)
        XCTAssertEqual(EngineRoom.explain("ERROR: [youtube] a-b_c1: Sign in to confirm your age. Use --cookies-from-browser or --cookies. See  https://x").text, "The site says: Sign in to confirm your age")
        // The reason, and not what follows from it. In the middle of these lines, it goes back to the beginning.
        func trouble(_ why: String, _ rest: String) -> EngineRoom.Problem { EngineRoom.explain("ERROR: \r[download] Got error: \(why). Giving up after 10 retries\nERROR: \(rest)\n") }
        let gone = trouble("HTTP Error 404: Not Found", "fragment 11 not found, unable to continue")
        XCTAssertEqual(gone.text, "The site says: HTTP Error 404: Not Found")
        XCTAssertEqual(gone.code, 404)
        XCTAssertFalse(gone.isTemporary)
        for why in ["('Connection aborted.', RemoteDisconnected('Remote end closed connection without response'))", "50000 bytes read, 100000 more expected", "HTTPConnection(host='x', port=80): Failed to establish a new connection: [Errno 65] No route to host", "HTTP Error 503: Service Unavailable", "HTTP Error 429: Too Many Requests"] {
            XCTAssertTrue(trouble(why, "Unable to download video: [Errno 2] No such file or directory: '/x/video.0.mp4.part-Frag9'").isTemporary, why)
        }
        XCTAssertFalse(EngineRoom.explain("ERROR: unable to download video data: HTTP Error 403: Forbidden").isTemporary)
    }

    func testReadingWhatYtDlpFound() throws {
        let page = URL(string: "https://site.example/watch")!
        func offer(_ json: String) throws -> MediaOffer { MediaInspector.offer(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]), page: page) }
        // A plain file: nothing is known about it, which JSON writes as null.
        XCTAssertEqual(try offer(#"{"title":"Clip","formats":[{"format_id":"0","ext":"mp4","height":null,"vcodec":null,"acodec":null}]}"#).choices.map(\.label), ["Best quality"])
        let full = try offer(#"{"title":"Film","duration":125,"formats":[{"format_id":"a","ext":"m4a","vcodec":"none","acodec":"mp4a","filesize":1000},{"format_id":"v","ext":"mp4","vcodec":"avc1.4d","acodec":"none","height":720,"fps":30,"filesize":5000},{"format_id":"w","ext":"mp4","vcodec":"avc1.64","acodec":"none","height":1080,"fps":60,"filesize":9000},{"vcodec":"none","acodec":"none","height":90,"ext":"mhtml"}]}"#)
        XCTAssertEqual(full.choices.map(\.label), ["1080p60", "720p", "Audio only"])
        XCTAssertEqual(full.choices.map(\.size), [10000, 6000, 1000])
        XCTAssertEqual(full.choices[0].detail, "2:05")
        XCTAssertNotNil(try offer(#"{"title":"Live","is_live":true,"formats":[{"vcodec":"avc1","height":720}]}"#).problem)
        XCTAssertEqual(full.choices.map(\.source), [.tool(page: page, format: "w+a", quality: "p1080", ext: "mp4"), .tool(page: page, format: "v+a", quality: "p720", ext: "mp4"), .tool(page: page, format: "a", quality: "audio", ext: "m4a")])
        XCTAssertNotNil(try offer(#"{"formats":[]}"#).problem)
        // A photo on Wikimedia is described like a video. That is no DRM.
        XCTAssertEqual(try offer(#"{"formats":[{"format_id":"source","ext":"jpg","url":"https://x/a.jpg","vcodec":null,"acodec":null}]}"#).problem, "No downloadable video was found on this page.")
        XCTAssertEqual(try offer(#"{"formats":[{"format_id":"1","ext":"mp4","url":"https://x/a.mpd","has_drm":true}]}"#).problem, DownloadError.protected.message)
        // The browser compares these with what it has seen itself.
        let behind = try offer(#"{"formats":[{"format_id":"0","ext":"mp4","url":"https://x/720.m3u8","manifest_url":"https://x/all.m3u8"},{"format_id":"1","ext":"mp4","url":"https://x/a.mp4"}]}"#).addresses
        XCTAssertEqual(behind.map(Set.init), ["https://x/720.m3u8", "https://x/all.m3u8", "https://x/a.mp4"])
    }

    /// One of the files on a page, as yt-dlp describes it.
    private func f(_ id: String, _ ext: String, _ v: String?, _ a: String?, _ height: Int? = nil, fps: Int? = nil, way: String = "https", size: Int? = nil, also more: [String: Any] = [:]) -> [String: Any] {
        ["format_id": id, "ext": ext, "vcodec": v ?? NSNull(), "acodec": a ?? NSNull(), "height": height ?? NSNull(), "fps": fps ?? NSNull(), "protocol": way, "filesize": size ?? NSNull(), "url": "https://cdn.example/\(id)"].merging(more) { $1 }
    }
    private func asked(_ o: MediaOffer) -> [String] { o.choices.map { c in if case .tool(_, let format, _, _) = c.source { format } else { "" } } }
    private func menu(_ formats: [[String: Any]]) -> MediaOffer { MediaInspector.offer(["title": "Film", "duration": 60, "formats": formats], page: URL(string: "https://www.youtube.com/watch?v=1")!) }

    func testChoosingFormatsAsYouTubeHasThem() throws {
        let stereo = ["audio_channels": 2], formats = [
            f("sb0", "mhtml", "none", "none", 180), f("234", "mp4", "none", nil, way: "m3u8_native"), f("251-drc", "webm", "none", "opus", size: 99, also: stereo), f("140-drc", "m4a", "none", "mp4a.40.2", size: 99, also: stereo),
            f("140", "m4a", "none", "mp4a.40.2", size: 100, also: stereo), f("251", "webm", "none", "opus", size: 90, also: stereo), f("258", "m4a", "none", "mp4a.40.2", size: 300, also: ["audio_channels": 6]), f("773", "m4a", nil, nil, size: 400),
            f("18", "mp4", "avc1.42", "mp4a.40.2", 360, size: 500), f("312", "mp4", "avc1.64", "none", 1080, fps: 60, way: "m3u8_native"), f("299", "mp4", "avc1.64", "none", 1080, fps: 60, size: 3000), f("303", "webm", "vp9", "none", 1080, fps: 60, size: 2800), f("399", "mp4", "av01.0", "none", 1080, fps: 60, size: 1400),
            f("308", "webm", "vp9", "none", 1440, fps: 60, size: 5000), f("628", "mp4", "vp09.00", "none", 2160, fps: 60, way: "m3u8_native"), f("315", "webm", "vp9", "none", 2160, fps: 60, size: 9000)]
        let offer = menu(formats)
        XCTAssertEqual(offer.choices.map(\.label), ["4K60", "1440p60", "1080p60", "360p", "Audio only"])
        // H.264 where there is any, because it plays everywhere. Stereo rather than surround, and never without sound.
        XCTAssertEqual(asked(offer), ["315+251", "308+251", "299+140", "18", "140"])
        XCTAssertEqual(offer.choices.map(\.ext), ["webm", "webm", "mp4", "mp4", "m4a"])
        XCTAssertEqual(offer.choices.map(\.size), [9090, 5090, 3100, 500, 100])
        XCTAssertEqual(offer.note, "4K60 and 1440p60 need a player such as IINA or VLC.")
        // Newer Macs have a chip for AV1. On the others, a player has more trouble with that than with VP9. On neither is it a
        // reason to pass over what plays everywhere.
        let own = PageFormat.hasAV1
        defer { PageFormat.hasAV1 = own }
        for hasChip in [true, false] {
            PageFormat.hasAV1 = hasChip
            let both = menu(formats + [f("401", "mp4", "av01.0", "none", 2160, fps: 60, size: 5000)])
            XCTAssertEqual(asked(both), [hasChip ? "401+140" : "315+251", "308+251", "299+140", "18", "140"], "\(hasChip)")
        }
        // Sites that don't say what is in their files: MP4 rather than what only other players can show.
        XCTAssertEqual(menu([["format_id": "0", "ext": "mp4"], ["format_id": "1", "ext": "webm"], ["format_id": "2", "ext": "ogv"]]).choices.map(\.ext), ["mp4"])
        // Protected, or only pictures.
        XCTAssertEqual(menu([f("1", "mp4", "avc1", "mp4a", 720, also: ["has_drm": true])]).problem, DownloadError.protected.message)
    }

    func testChoosingFormatsElsewhere() {
        // Neither heights nor bitrates: the engine puts the best last.
        XCTAssertEqual(asked(menu([f("sd", "mp4", nil, nil), f("hd", "mp4", nil, nil)])), ["hd"])
        // The original with six channels, and a translation with two.
        let german = f("de", "m4a", "none", "mp4a", also: ["audio_channels": 2, "language_preference": -1]), english = f("en", "m4a", "none", "mp4a", also: ["audio_channels": 6, "language_preference": 10])
        XCTAssertEqual(asked(menu([german, english, f("v", "mp4", "avc1", "none", 720), german.merging(["format_id": "fr"]) { $1 }])), ["v+en", "en"])
        // Brighter colours only if there is nothing else, and then it says so.
        let hdr = f("701", "mp4", "avc1", "mp4a", 2160, also: ["dynamic_range": "HDR10", "tbr": 9000]), sdr = f("401", "mp4", "avc1", "mp4a", 2160, also: ["dynamic_range": "SDR", "tbr": 5000])
        XCTAssertEqual(asked(menu([sdr, hdr]))[0], "401")
        XCTAssertEqual(menu([hdr]).choices.map(\.label), ["4K HDR", "Audio only"])
        // Portrait and wide videos go by the standard they belong to, once each.
        let tall = menu([f("a", "mp4", "avc1", "mp4a", 1280, also: ["width": 720]), f("b", "mp4", "avc1", "mp4a", 1920, also: ["width": 1080])]), wide = menu([f("a", "webm", "vp9", "opus", 804, also: ["width": 1920]), f("b", "mp4", "avc1", "mp4a", 800, also: ["width": 1920])])
        XCTAssertEqual(tall.choices.map(\.label), ["1080p", "720p", "Audio only"])
        XCTAssertEqual(asked(wide), ["b", "b"])
        // What can't be joined isn't kept quiet. Matroska stays what it is.
        XCTAssertEqual(menu([f("s", "ogg", "none", "vorbis"), f("v", "mp4", "avc1", "none", 720)]).choices.map(\.label), Tool.find("ffmpeg") == nil ? ["720p, no sound", "Audio only"] : ["720p", "Audio only"])
        XCTAssertEqual(menu([f("v", "mkv", "h264", "aac", 720)]).choices.map(\.ext), ["mkv"])
        // One that could be better than those with a height.
        XCTAssertEqual(menu([f("source", "mp4", nil, nil, also: ["tbr": 9000]), f("preview", "mp4", "avc1", "mp4a", 180, also: ["tbr": 100])]).choices.map(\.label), ["Best quality", "180p", "Audio only"])
    }

    func testTheSameQualityAgain() {
        func pick(_ ids: String, _ quality: String, _ formats: [[String: Any]]) -> String? { MediaInspector.option(ids.split(separator: "+").map(String.init), quality, in: ["formats": formats])?.files.map(\.id).joined(separator: "+") }
        let sound = f("140", "m4a", "none", "mp4a"), film = [f("134", "mp4", "avc1", "none", 360), f("136", "mp4", "avc1", "none", 720), f("137", "mp4", "avc1", "none", 1080)]
        XCTAssertEqual(pick("136+140", "p720", [sound] + film), "136+140")
        // The sound has another name now.
        XCTAssertEqual(pick("136+140", "p720", [sound.merging(["format_id": "140-1"]) { $1 }] + film), "136+140-1")
        XCTAssertNil(pick("136+140", "p720", [sound, film[0], film[2]]), "never another quality")
        XCTAssertNil(pick("1", "p720", [f("0", "mp4", nil, nil, 360), f("1", "mp4", nil, nil, 480)]), "the same number for something else")
        XCTAssertEqual(pick("", "max", [sound] + film), "137+140")
        XCTAssertEqual(pick("", "max720", [sound] + film), "136+140")
        XCTAssertEqual(pick("", "max240", [sound] + film), "134+140", "the next best")
        XCTAssertEqual(pick("", "audio", [sound] + film), "140")
        XCTAssertEqual(pick("", "max", [sound]), "140", "there is nothing but sound")
        XCTAssertEqual(MediaInspector.standardChoices(for: URL(string: "https://x.com/1")!, seconds: 61, soundOnly: false).map(\.label), ["Best quality", "1080p", "720p", "480p", "Audio only"])
    }

    func testDrawingSeveralAsOne() {
        func part(_ received: Int64, _ total: Int64?, exact: Bool = true, _ spans: [Stretch] = []) -> JobSnapshot { var s = JobSnapshot(); s.received = received; s.total = total; s.totalIsExact = exact; s.spans = spans; return s }
        let s = JobSnapshot.together([part(150, 300, [Stretch(start: 0, filled: 0.5, end: 1, active: true)]), part(100, 100)])
        XCTAssertEqual(s.received, 250)
        XCTAssertEqual(s.total, 400)
        XCTAssertEqual(s.spans, [Stretch(start: 0, filled: 0.375, end: 0.75, active: true), Stretch(start: 0.75, filled: 1, end: 1, active: false)])
        XCTAssertFalse(JobSnapshot.together([part(1, 2, exact: false), part(1, 2)]).totalIsExact)
        XCTAssertNil(JobSnapshot.together([part(1, nil), part(1, 2)]).total)
    }

    func testVimeosOwnPlaylists() throws {
        let json = #"{"clip_id":"c","base_url":"../../range/","video":[{"id":"v1","base_url":"","mime_type":"video/mp4","codecs":"avc1.64","bitrate":900000,"duration":12,"framerate":30,"width":1920,"height":1080,"init_segment":"AAAB","segments":[{"start":0,"end":6,"url":"a/1.mp4?sig=x&r=1","size":600000},{"start":6,"end":12,"url":"a/2.mp4","size":600000}]},{"id":"v2","mime_type":"video/mp4","codecs":"avc1.64","height":240,"width":426,"duration":12,"init_segment":"AAAB","segments":[{"start":0,"end":12,"url":"b/1.mp4","size":1}]}],"audio":[{"id":"s1","mime_type":"audio/mp4","codecs":"mp4a.40.2","duration":12,"init_segment":"AAAB","segments":[{"start":0,"end":12,"url":"c/1.mp4","size":150000}]}]}"#
        let mpd = try DASHManifest(Data(json.utf8), base: URL(string: "https://vod.vimeocdn.com/exp=1/id/v2/playlist/av/playlist.json?omit=1")!)
        XCTAssertEqual(mpd.duration, 12)
        XCTAssertEqual(mpd.video.map(\.height), [1080, 240])
        XCTAssertEqual(mpd.video[0].parts.map(\.bytes), [Data([0, 0, 1]), nil, nil])
        XCTAssertEqual(mpd.video[0].parts[1].url.absoluteString, "https://vod.vimeocdn.com/exp=1/id/v2/range/a/1.mp4?sig=x&r=1")
        XCTAssertEqual(mpd.video[0].bandwidth, 800_000)
        XCTAssertEqual(mpd.bestAudio(for: mpd.video[0])?.id, "s1")
        for bad in ["{}", "{\"video\":[]}", "{\"video\":[{\"id\":1}]}", "{\"video\":7}", "{"] { XCTAssertThrowsError(try DASHManifest(Data(bad.utf8), base: URL(string: "https://x.com/")!)) }
        XCTAssertEqual(EngineRoom.explain("ERROR: [vimeo] 1: Got HTTP Error 403 when using impersonate target \"chrome-152:windows-10\". If you").text, "This site only lets browsers in. Play the video in your browser, and click Download there.")
        XCTAssertEqual(EngineRoom.explain("ERROR: [vimeo] 76979871: The web client only works when logged-in. Use --cookies, --cookies-from-browser, --username and --password, --netrc-cmd, or --netrc (vimeo) to provide account credentials. See  https://x").text, "This site only lets browsers in. Play the video in your browser, and click Download there.")
    }

    /// If a page comes in place of a file, the link has been used up. Shops have links that lead to nothing but a question.
    func testLinksToPages() {
        for page in ["https://x.com", "https://x.com/", "https://x.com/?", "https://x.com/about.html?a=1", "https://x.com/a/b.XHTML", "https://x.com/caf%E9.html"] { XCTAssertTrue(URL(string: page)!.isPageItself, page) }
        for file in ["https://x.com/?download_file=12&key=a", "https://x.com?wpdmdl=7", "https://x.com/get", "https://x.com/a.zip", "https://x.com/html/a", "https://x.com/caf%E9.zip"] { XCTAssertFalse(URL(string: file)!.isPageItself, file) }
    }

    func testPiecesThatLookWrong() {
        func box(_ type: String, _ size: Int, _ said: UInt32? = nil) -> Data { withUnsafeBytes(of: (said ?? UInt32(size)).bigEndian) { Data($0) } + Data(type.utf8) + Data(repeating: 9, count: size - 8) }
        let stream = Data((0..<20 * 188).map { $0 % 188 == 0 ? 0x47 : 1 }), piece = box("styp", 24) + box("moof", 900) + box("mdat", 70_000)
        var late = stream
        late.insert(1, at: 1000)
        for good in [stream, piece, box("moof", 90, 0), box("moof", 40) + box("mdat", 30, 0), box("mdat", 50, 7), Data("OggS".utf8) + Data(count: 500), Data()] { XCTAssertFalse(PieceCheck.isUneven(good), "\(good.prefix(12))") }
        for bad in [stream.dropLast(3), stream + [0x47], late.dropLast(), piece.dropLast(), piece + [0], piece + box("mdat", 20, .max), piece + box("mdat", 20, 7), box("moof", 12, 1), box("sidx", 40, 1)] { XCTAssertTrue(PieceCheck.isUneven(bad), "\(bad.prefix(12))") }
        // The first 64 KB once more, header included.
        XCTAssertFalse(PieceCheck.isRepeated(piece))
        XCTAssertTrue(PieceCheck.isRepeated(piece.prefix(65_400) + Data("HTTP/1.1 206 Partial Content\r\nContent-Length: 70924\r\n\r\n".utf8) + piece.prefix(5000)))
        for text in ["{\"error\":\"expired\"}", "Forbidden", "<?xml version=\"1.0\"?><Error/>", "<!DOCTYPE html>" + String(repeating: "x", count: 2 << 20), "Доступ запрещён", "ok"] { XCTAssertTrue(PieceCheck.isMessage(Data(text.utf8)), text.prefix(20).description) }
        for media in [stream, piece, Data([0x1F, 0x43, 0xB6, 0x75, 0x01]), Data("ID3".utf8) + Data([4, 0, 0]), Data([0xFF, 0xF1, 0x4C, 0x80]), Data([0xC3, 0x28, 0xA0, 0xA1, 0xE2, 0x28])] { XCTAssertFalse(PieceCheck.isMessage(media), "\(media.prefix(6))") }
    }

    func testCookiesForAndFromTheEngine() {
        let list = StreamPlan.cookies(#"a=1; Domain=.example.com; Path=/v; Secure; Expires=99; b="x y"; Domain=cdn.example.com; Path=/; c="{\"n\":\"1\054\303\251\"}"; Domain=x.com; Path=/"#)
        XCTAssertEqual(list, [BrowserCookie(name: "a", value: "1", domain: ".example.com", path: "/v", secure: true, hostOnly: false), BrowserCookie(name: "b", value: "x y", domain: "cdn.example.com", path: "/"), BrowserCookie(name: "c", value: #"{"n":"1,é"}"#, domain: "x.com", path: "/")])
        let file = EngineRoom.cookieFile(list + [BrowserCookie(name: "evil", value: "x\n.bank.example\tTRUE\t/\tFALSE\t9\tb\tc", domain: "example.com")])
        let lines = file.split(separator: "\n")
        XCTAssertEqual(lines.count, 4, "a cookie can't add a line of its own")
        XCTAssertTrue(lines[1].hasPrefix(".example.com\tTRUE\t/v\tTRUE\t") && lines[1].hasSuffix("\ta\t1"))
    }

    func testOldSettingsFilesStillLoad() throws {
        let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"connections":8,"askBeforeDownload":"nonsense","unknown":1}"#.utf8))
        XCTAssertEqual(s.connections, 8)
        XCTAssertTrue(s.askBeforeDownload)
        XCTAssertTrue(s.staysAwake && !s.staysAwakeClosed && !s.sleepsWhenDone)
        XCTAssertEqual(s.category(for: "x.MKV").id, "video")
        XCTAssertEqual(s.category(for: "noext").id, "other")
    }

    /// People's types are saved with their symbols, so a better one has to find its way into what they have.
    func testAnOldSymbolIsReplaced() throws {
        func symbols(_ json: String) throws -> [String] { try JSONDecoder().decode(Settings.self, from: Data(json.utf8)).categories.map(\.symbol) }
        XCTAssertEqual(try symbols(#"{"categories":[{"id":"programs","name":"Apps","symbol":"app.badge","extensions":["dmg"]},{"id":"mine","name":"Mine","symbol":"app.badge","extensions":["x"]}]}"#), ["macwindow", "app.badge", "doc"], "only that of the programs")
        XCTAssertEqual(try symbols(#"{"categories":[{"id":"programs","name":"Programs","symbol":"star","extensions":["dmg"]}]}"#), ["star", "doc"])
        XCTAssertFalse(Category.defaults.contains { $0.symbol == "app.badge" })
    }

    func testSchedules() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        func at(_ day: Int, _ h: Int, _ m: Int = 0) -> Date { calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: h, minute: m))! } // 1 March 2026 is a Sunday
        var s = Schedule()
        s.start = 120; s.stop = 420
        func starts(_ last: Date, _ now: Date) -> Bool { s.start(after: last, until: now, calendar: calendar) != nil }
        func stops(_ last: Date, _ now: Date) -> Bool { s.stop(after: last, until: now, calendar: calendar) != nil }
        XCTAssertFalse(starts(at(2, 1, 59), at(2, 2)), "switched off")
        s.isOn = true
        XCTAssertTrue(starts(at(2, 1, 59), at(2, 2)))
        XCTAssertFalse(starts(at(2, 2), at(2, 2, 1)), "only once")
        XCTAssertTrue(starts(at(1, 23), at(2, 5)), "the Mac was asleep at two")
        XCTAssertTrue(stops(at(2, 6, 59), at(2, 7)))
        s.days = [2] // Mondays
        XCTAssertFalse(starts(at(3, 1, 59), at(3, 2)))

        func next(_ now: Date) -> Date? { s.next(after: now, calendar: calendar) }
        XCTAssertEqual(next(at(2, 1)), at(2, 2))
        XCTAssertEqual(next(at(1, 23)), at(2, 2), "tomorrow")
        XCTAssertNil(next(at(2, 2)), "not before next Monday")

        // From Monday evening until Tuesday morning.
        s.start = 23 * 60; s.stop = 6 * 60
        XCTAssertTrue(starts(at(2, 22, 59), at(2, 23)))
        XCTAssertTrue(stops(at(3, 5, 59), at(3, 6)))
        XCTAssertFalse(stops(at(2, 5, 59), at(2, 6)), "that run would have begun on Sunday")

        // Around the clock.
        s.start = 7 * 60; s.stop = 7 * 60
        XCTAssertTrue(starts(at(2, 6, 59), at(2, 7)))
        s.stop = 6 * 60

        // Every two hours between 8 and 14.
        s.start = 8 * 60; s.stop = 14 * 60; s.every = 120
        let runs = (0..<24 * 60).filter { starts(at(2, 0).addingTimeInterval(Double($0 - 1) * 60), at(2, 0).addingTimeInterval(Double($0) * 60)) }
        XCTAssertEqual(runs, [480, 600, 720])
        XCTAssertEqual([7, 8, 9, 11].map { next(at(2, $0)) }, [at(2, 8), at(2, 10), at(2, 10), at(2, 12)])
        XCTAssertNil(next(at(2, 12)), "the next one would begin when it is over")
        s.stop = nil
        XCTAssertEqual(next(at(2, 21, 30)), at(2, 22))
        XCTAssertNil(next(at(2, 22)), "Tuesday")

        // Asleep the whole time: the run is over, so it must not begin at nine.
        s.every = nil; s.start = 120; s.stop = 420
        let start = s.start(after: at(1, 23), until: at(2, 9), calendar: calendar), stop = s.stop(after: at(1, 23), until: at(2, 9), calendar: calendar)
        XCTAssertEqual(start, at(2, 2))
        XCTAssertEqual(stop, at(2, 7))
    }

    /// Nobody can choose these in the settings. But the file can be changed by hand, and then the app has to open all the same.
    func testNumbersInTheSettingsFileThatNobodyMeans() throws {
        XCTAssertEqual(RateLimiter(bytesPerSecond: .max).limit, .max)
        var s = Schedule(); s.isOn = true; s.start = 0; s.stop = nil; s.every = .max
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNotNil(s.start(after: .distantPast, until: now)); _ = s.next(after: now)
    }

    /// Runs that begin in the evening, and Macs that are only looked at again after midnight.
    func testSchedulesAcrossMidnight() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        func at(_ day: Int, _ h: Int, _ m: Int = 0) -> Date { calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: h, minute: m))! } // 1 March 2026 is a Sunday
        var s = Schedule()
        s.isOn = true; s.start = 23 * 60; s.stop = 7 * 60
        func start(_ last: Date, _ now: Date) -> Date? { s.start(after: last, until: now, calendar: calendar) }
        func stop(_ last: Date, _ now: Date) -> Date? { s.stop(after: last, until: now, calendar: calendar) }
        func next(_ now: Date) -> Date? { s.next(after: now, calendar: calendar) }
        XCTAssertEqual(start(at(2, 22, 30), at(3, 0, 30)), at(2, 23), "asleep when it was due")
        XCTAssertNil(start(at(2, 23), at(3, 0, 30)), "only once")
        XCTAssertEqual(start(at(2, 22, 30), at(3, 9)), at(2, 23)); XCTAssertEqual(stop(at(2, 22, 30), at(3, 9)), at(3, 7), "the later one counts")
        XCTAssertEqual(stop(at(2, 23, 30), at(4, 9)), at(4, 7), "the last one")
        s.stop = nil
        XCTAssertEqual(start(at(2, 22, 30), at(3, 8)), at(2, 23))
        s.start = 20 * 60; s.stop = 23 * 60
        XCTAssertEqual(stop(at(2, 22), at(3, 9)), at(2, 23))
        XCTAssertNil(start(at(2, 22), at(3, 9)))
        // Over a weekend without runs: 6 March is a Friday.
        s.days = [2, 3, 4, 5, 6]
        XCTAssertEqual(stop(at(6, 22), at(9, 9)), at(6, 23))
        XCTAssertNil(stop(at(7, 22), at(9, 9)))
        s.days = []
        XCTAssertNil(start(at(1, 0), at(9, 9))); XCTAssertNil(stop(at(1, 0), at(9, 9))); XCTAssertNil(next(at(1, 0)))

        // Every hour, from Monday evening until Tuesday morning.
        s.days = [2]; s.start = 22 * 60; s.stop = 6 * 60; s.every = 60
        let from = at(1, 12), runs = (1...48 * 60).compactMap { start(from.addingTimeInterval(Double($0 - 1) * 60), from.addingTimeInterval(Double($0) * 60)) }
        XCTAssertEqual(runs, [at(2, 22), at(2, 23)] + (0...5).map { at(3, $0) })
        XCTAssertEqual([at(2, 21), at(2, 22), at(2, 23, 30), at(3, 4, 59)].map(next), [at(2, 22), at(2, 23), at(3, 0), at(3, 5)])
        XCTAssertNil(next(at(3, 5)), "over at six, and not before next Monday")
        XCTAssertEqual(start(at(2, 12), at(3, 3, 30)), at(3, 3))
        XCTAssertNil(start(at(3, 5, 59), at(3, 6)))
        // Around the clock.
        s.days = [1, 2, 3, 4, 5, 6, 7]; s.start = 7 * 60; s.stop = 7 * 60; s.every = 8 * 60
        XCTAssertEqual([at(2, 8), at(2, 16), at(2, 23), at(3, 6)].map(next), [at(2, 15), at(2, 23), at(3, 7), at(3, 7)])
        XCTAssertEqual(start(at(2, 20), at(3, 2)), at(2, 23))
        // In the night of 29 March, there is no half past two.
        s.every = nil; s.start = 150; s.stop = 420
        XCTAssertNotNil(start(at(29, 1, 59), at(29, 3, 30))); XCTAssertNil(start(at(29, 3, 30), at(29, 6)))
    }

    func testSiteRules() {
        var s = Settings()
        s.connections = 16
        s.sites = [SiteRule(host: "example.com", connections: 4), SiteRule(host: "slow.example.com", connections: 1), SiteRule(host: "", connections: 9)]
        XCTAssertEqual(s.connections(for: "example.com"), 4)
        XCTAssertEqual(s.connections(for: "dl.example.com"), 4)
        XCTAssertEqual(s.connections(for: "a.slow.EXAMPLE.com"), 1)
        XCTAssertEqual(s.connections(for: "notexample.com"), 16)
        XCTAssertEqual(s.connections(for: nil), 16)
    }

    /// The browser only knows "example.com" and "zip", but people write that in many ways.
    func testWebsitesAndTypesThatSomebodyHasWritten() throws {
        for (text, sites) in [("bank.com", ["bank.com"]), ("https://www.Bank.com/login?a=1#b", ["bank.com"]), ("*.bank.com, .shop.example;intranet\nhttp://kim:key@192.168.1.5:8080/", ["bank.com", "shop.example", "intranet", "192.168.1.5"]),
                              ("müller.de", ["xn--mller-kva.de"]), ("http://[::1]:3000/", ["[::1]"]), ("bank.com. www.bank.com bank.com", ["bank.com"]), ("*bank* * . https://", []), ("", [])] {
            XCTAssertEqual(Settings.websites(in: text), sites, text)
        }
        XCTAssertEqual(Settings.types(in: "zip .RAR *.7z,iso;zip"), ["zip", "rar", "7z", "iso"])
        // Older versions have kept it the way it was written. A name that has worked until now still means the same.
        let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"skipHosts":["https://bank.com/","*.shop.example","www.rain.example","*bank*"],"skipExtensions":[".zip","*.iso","rar"],"sites":[{"id":"6B29FC40-CA47-1067-B31D-00DD010662DA","host":"https://Example.com/","connections":2}]}"#.utf8))
        XCTAssertEqual(old.skipHosts, ["bank.com", "shop.example", "www.rain.example"])
        XCTAssertEqual(old.skipExtensions, ["zip", "iso", "rar"])
        XCTAssertEqual(old.connections(for: "dl.example.com"), 2)
    }

    func testImportingAndExportingLists() {
        let ef2 = "<\r\nhttps://example.com/one.zip\r\nreferer: https://example.com/page?a=1\r\nUser-Agent: Old Browser/1.0\r\ncookie: a=1; b=x=y; c=\r\n>\r\n<\r\nhttps://example.com/two.iso\r\n>\r\n"
        for data in [Data(ef2.utf8), ef2.data(using: .utf16)!] {
            let offers = Links.offers(in: data)
            XCTAssertEqual(offers.map(\.request.url.lastPathComponent), ["one.zip", "two.iso"])
            XCTAssertEqual(offers[0].request.referrer, "https://example.com/page?a=1")
            XCTAssertEqual(offers[0].request.userAgent, "Old Browser/1.0")
            XCTAssertEqual(offers[0].request.cookies.map { "\($0.name)=\($0.value)" }, ["a=1", "b=x=y", "c="])
        }
        XCTAssertEqual(Links.offers(in: Data("https://a.com/1.zip\nhttps://a.com/1.zip\n nonsense ftp\nhttp://b.com/2.zip".utf8)).count, 2)
        XCTAssertEqual(Links.offers(in: Data("<a href='https://a.com/x?a=1&amp;b=2'>x</a>".utf8)).map(\.request.url.absoluteString), ["https://a.com/x?a=1&b=2"])

        let offer = Links.offers(in: Data(ef2.utf8))[0]
        let record = Record(request: offer.request, page: offer.page, name: "one.zip", folder: URL(fileURLWithPath: "/tmp"), category: "other", part: URL(fileURLWithPath: "/tmp/x"))
        XCTAssertEqual(String(decoding: Links.export([record], forIDM: false), as: UTF8.self), "https://example.com/one.zip\n")
        XCTAssertEqual(Links.offers(in: Links.export([record], forIDM: true)).first?.request.referrer, "https://example.com/page?a=1")
        // In such a list, every address is exactly what it says. Nobody has written a pattern there.
        let named = "<\r\nhttps://example.com/Show%20[01-12].rar\r\n>\r\n<\r\nmagnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain\r\n>\r\n<\r\nfile:///etc/passwd\r\n>\r\n"
        XCTAssertEqual(Links.offers(in: Data(named.utf8)).map(\.request.url.absoluteString), ["https://example.com/Show%20%5B01-12%5D.rar", "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain"])
        // Links to FTP servers on a saved page, and in a piece of one that was copied.
        let old = "<html><a href='ftp://example.com/pub/one.zip'>One</a> <a href='https://example.com/two.zip'>two</a> <a href='/three.zip'>three</a> <a href='mailto:a@example.com'>mail</a></html>"
        XCTAssertEqual(Set(Links.offers(in: Data(old.utf8)).map(\.request.url.absoluteString)), ["ftp://example.com/pub/one.zip", "https://example.com/two.zip"])
        XCTAssertEqual(Set(Links.copied(text: nil, html: Data(old.utf8), settings: Settings(), desk: ServiceDesk()).map(\.url.absoluteString)), ["ftp://example.com/pub/one.zip", "https://example.com/two.zip"])
    }

    func testPagesWithVideos() {
        for s in ["https://www.youtube.com/watch?v=1", "https://youtu.be/abc", "https://vimeo.com/123", "https://x.com/a/status/1"] { XCTAssertTrue(MediaInspector.isVideoPage(URL(string: s)!), s) }
        for s in ["https://www.youtube.com/", "https://notyoutube.com/watch", "https://files.example.com/a.zip", "https://www.reddit.com/a/file.zip"] { XCTAssertFalse(MediaInspector.isVideoPage(URL(string: s)!), s) }
    }

    func testLoginsStayWithTheirServer() {
        let spec = RequestSpec(url: URL(string: "https://example.com/a")!, headers: ["Authorization": "Bearer x", "X-Site": "1"], cookies: [.init(name: "s", value: "1", domain: "example.com")], username: "u", password: "p")
        let near = spec.aimed(at: URL(string: "https://EXAMPLE.com/b.zip")!, from: URL(string: "https://example.com/page")!)
        XCTAssertEqual(near.headers.count, 2)
        XCTAssertEqual(near.login?.password, "p")
        XCTAssertEqual(near.referrer, "https://example.com/page")
        let far = spec.aimed(at: URL(string: "https://cdn.other.net/b.zip")!)
        XCTAssertTrue(far.headers.isEmpty && far.login == nil)
        XCTAssertEqual(far.aimed(at: spec.url).login?.user, "u", "back at the first server it is right again")
        XCTAssertEqual(far.cookies.count, 1, "the jar decides who sees it")
    }

    func testPatternsCannotExplode() {
        XCTAssertEqual(Links.expand("https://x.com/[1-3]-[a-b].jpg").count, 6)
        XCTAssertEqual(Links.expand("https://x.com/[1-2][1-2][1-2][1-2].jpg").count, 16)
        XCTAssertEqual(Links.expand("https://x.com/[1-9999]/[1-9999]/[1-9999].jpg").count, 0)
        XCTAssertEqual(Links.expand("https://x.com/[0-9223372036854775807].jpg").count, 0)
    }

    func testChecksums() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let sums: [(Checksum, String)] = [(.md5, "900150983cd24fb0d6963f7d28e17f72"), (.sha1, "a9993e364706816aba3e25717850c26c9cd0d89d"),
                                          (.sha256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")]
        for (kind, sum) in sums {
            let real = try await kind.compute(file)
            XCTAssertEqual(real, sum)
            for text in ["SHA256 (thing.iso) = \(sum.uppercased())  thing.iso", sum, " \(sum).\n", "sha256:\(sum)", "\\\(sum) *thing.iso", "校验码：\(sum)，", "https://example.com/thing.iso?sum=\(sum)"] {
                let found = Checksum.find(in: text, for: "thing.iso")
                XCTAssertEqual(found?.kind, kind, text)
                XCTAssertEqual(found?.values, [sum], text)
            }
        }
        XCTAssertNil(Checksum.find(in: "no sums here, deadbeef", for: "thing.iso"))
    }

    /// Websites have one list for all their files, and people copy the whole of it.
    func testChecksumsOfSeveralFiles() {
        let own = String(repeating: "ba7816bf", count: 8), fog = String(repeating: "a1b2c3d4", count: 8), hail = String(repeating: "0f1e2d3c", count: 8), md5 = "900150983cd24fb0d6963f7d28e17f72"
        for text in ["\(fog)  fog.iso\n\(own)  rain.iso\n\(hail)  rain.iso.zsync\n", "\(fog) *big-rain.iso\n\(own) *./RAIN.iso\n", "SHA256 (fog.iso) = \(fog)\nSHA256 (rain.iso) = \(own)\n", "rain.iso: \(own)\r\nfog.iso: \(fog)",
                     // What belongs to an address or to a name is none.
                     "https://example.com/d41d8cd98f00b204e9800998ecf8427e/rain.iso sha256 \(own)", "rain-\(hail).iso \(own)", "\(hail).iso\n\(own)",
                     // Of several for one file, the one that says most.
                     "MD5: \(md5)\nSHA-256: \(own)", "\(md5)  fog.iso\n\(md5)  rain.iso\n\(fog)  fog.iso\n\(own)  rain.iso"] {
            let found = Checksum.find(in: text, for: "rain.iso")
            XCTAssertEqual(found?.kind, .sha256, text); XCTAssertEqual(found?.values, [own], text)
        }
        // Nobody can say which one is meant.
        for text in ["\(fog)  fog.iso\n\(own)  drizzle.iso", "fog.iso\n\(fog)\nrain.iso\n\(own)", "\(own)  rain.iso\n\(fog)  rain.iso"] { XCTAssertEqual(Checksum.find(in: text, for: "rain.iso")?.values, [own, fog], text) }
        XCTAssertNil(Checksum.find(in: "https://example.com/d41d8cd98f00b204e9800998ecf8427e/rain.iso", for: "rain.iso"))
    }

    /// Apple's parsers call themselves for every level. With a few thousand of them, a page could end the whole app, and every download with it.
    func testWhatIsNestedTooDeeply() async throws {
        let base = URL(string: "https://x.com/a.mpd")!, inside = "<Period><AdaptationSet mimeType='video/mp4'><Representation id='v' bandwidth='9' height='720'><BaseURL>v.mp4</BaseURL></Representation></AdaptationSet></Period>"
        func manifest(_ front: String = "", _ more: String = "") -> Data { Data("\(front)<MPD mediaPresentationDuration='PT60S'>\(inside)\(more)</MPD>".utf8) }
        func nested(_ n: Int) -> String { String(repeating: "<a b='>'>", count: n) + String(repeating: "</a>", count: n) }
        func list(_ more: String) -> Data { Data(#"{"clip_id":"c","base_url":"../","video":[{"id":"v","base_url":"v/","mime_type":"video/mp4","bitrate":9,"duration":4,"init_segment":"AAAB","segments":[{"start":0,"end":4,"url":"1.m4s"}]}],"x":\#(more)}"#.utf8) }
        func page(_ notes: String) -> [String] { let it = PageScan.html("<html><script type='application/ld+json'>\(notes)</script><a href='/b.zip'>b</a></html>", at: base); return (it.extras + it.references).map(\.url.lastPathComponent) }
        // What is allowed: a lot of everything, one after the other, and brackets that don't mean anything.
        for (front, more) in [("", ""), ("\u{FEFF}<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<!-- <a><a> -->", nested(60)), ("<?xml version='1.0' encoding='us-ascii'?>", String(repeating: "<a/><b c='/'></b>", count: 5000)), ("", "<![CDATA[" + String(repeating: "<a>", count: 5000) + "]]><?x <a> ?><!--" + String(repeating: "<a>", count: 5000) + "-->")] {
            XCTAssertEqual(try DASHManifest(manifest(front, more), base: base).representations.map(\.id), ["v"], String((front + more).prefix(60)))
        }
        for more in ["1", String(repeating: "[", count: 60) + String(repeating: "]", count: 60), "[" + String(repeating: "[{}],", count: 5000) + "1]", "\"" + String(repeating: "[{\\\"", count: 5000) + "\""] { XCTAssertEqual(try DASHManifest(list(more), base: base).representations.map(\.id), ["v"], String(more.prefix(60))) }
        XCTAssertEqual(page("{\"@graph\":[{\"@type\":\"VideoObject\",\"name\":\"\(String(repeating: "[", count: 5000))\",\"contentUrl\":\"/film.mp4\"}]}"), ["film.mp4", "b.zip"])

        // And what isn't. None of this may even reach the parsers.
        let deep = 20_000, utf7 = "<?xml version='1.0' encoding='UTF-7'?>"
        for (front, more) in [("", nested(deep)), ("", nested(200)), (utf7, ""), ("<?xml version='1.0' encoding='utf-8' encoding = \"UTF-16\"?>", ""), ("<!DOCTYPE MPD [<!ENTITY a 'aaaaaaaaaa'><!ENTITY b '&a;&a;&a;&a;&a;'>]>", ""), ("<?xml version='1.0'?><!DOCTYPE MPD>", ""), ("", "<!ENTITY a 'b'>"), ("x", "")] {
            XCTAssertThrowsError(try DASHManifest(manifest(front, more), base: base), String((front + more).prefix(60)))
        }
        XCTAssertThrowsError(try DASHManifest(String(decoding: manifest("", nested(deep)), as: UTF8.self).data(using: .utf16)!, base: base))
        for more in [String(repeating: "{\"a\":", count: deep) + "1" + String(repeating: "}", count: deep), String(repeating: "[", count: deep), "\"a\\\\\"," + "\"b\":" + String(repeating: "[", count: 200) + String(repeating: "]", count: 200)] { XCTAssertThrowsError(try DASHManifest(list(more), base: base), String(more.prefix(60))) }
        XCTAssertThrowsError(try DASHManifest(String(decoding: list("[\"\u{225B}\"," + String(repeating: "[", count: deep) + String(repeating: "]", count: deep) + "]"), as: UTF8.self).data(using: .utf16LittleEndian)!, base: base))
        XCTAssertEqual(page(String(repeating: "{\"a\":", count: deep) + "1" + String(repeating: "}", count: deep)), ["b.zip"], "the rest of the page is read")
    }

    func testHostilePlaylists() async {
        let base = URL(string: "https://example.com/v/list.m3u8")!
        let numbers = ["-1", "0", "1", "1e300", "-1e300", "inf", "nan", "9223372036854775807", "-9223372036854775808", "99999999999999999999", "0x10", ""]
        for n in numbers {
            for line in ["#EXTINF:\(n),", "#EXT-X-BYTERANGE:\(n)", "#EXT-X-BYTERANGE:\(n)@10", "#EXT-X-BYTERANGE:10@\(n)", "#EXT-X-MEDIA-SEQUENCE:\(n)", "#EXT-X-MAP:URI=\"i.mp4\",BYTERANGE=\"\(n)@\(n)\""] {
                guard let list = try? HLSPlaylist("#EXTM3U\n#EXT-X-TARGETDURATION:9\n\(line)\na.ts\n#EXTINF:4,\nb.ts\n#EXT-X-ENDLIST", base: base) else { continue }
                _ = MediaInspector.clock(list.duration)
                XCTAssertTrue(list.segments.allSatisfy { $0.sequence >= 0 && $0.duration.isFinite && $0.duration >= 0 }, line)
            }
            if let master = try? HLSPlaylist("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=\(n),RESOLUTION=\(n)x\(n),FRAME-RATE=\(n)\nv.m3u8", base: base), let v = master.variants.first {
                _ = MediaInspector.label(height: v.height, width: v.width, fps: v.frameRate)
            }
            for (duration, attributes, timeline) in [("PT\(n)S", "timescale=\"1\" duration=\"2\"", ""), ("PT9H", "timescale=\"\(n)\" duration=\"2\"", ""), ("PT9H", "timescale=\"1\" duration=\"\(n)\"", ""), ("PT9H", "startNumber=\"\(n)\" duration=\"2\"", ""),
                                                     ("PT9H", "presentationTimeOffset=\"\(n)\"", "<SegmentTimeline><S t=\"\(n)\" d=\"5\" r=\"-1\"/></SegmentTimeline>"), ("PT9H", "", "<SegmentTimeline><S d=\"\(n)\" r=\"\(n)\"/><S d=\"\(n)\" r=\"3\"/></SegmentTimeline>")] {
                let mpd = """
                <MPD mediaPresentationDuration="\(duration)"><Period><AdaptationSet mimeType="video/mp4"><SegmentTemplate media="$Number%0\(n)d$-$Time$.m4s" initialization="i.mp4" \(attributes)>\(timeline)</SegmentTemplate>
                <Representation id="1" bandwidth="\(n)" width="\(n)" height="\(n)" frameRate="\(n)/\(n)"/></AdaptationSet></Period></MPD>
                """
                if let d = try? DASHManifest(Data(mpd.utf8), base: base) {
                    XCTAssertTrue(d.duration.isFinite && d.duration >= 0)
                    XCTAssertLessThanOrEqual(d.representations.first?.parts.count ?? 0, 200_002)
                }
            }
        }
        let info: [String: Any] = ["duration": 1e300, "formats": [["vcodec": "avc1", "acodec": "none", "ext": "mp4", "height": 1e300, "filesize": 1e300, "fps": 1e300], ["vcodec": "none", "acodec": "aac", "ext": "m4a", "filesize": 1e300]]]
        _ = MediaInspector.offer(info, page: base)
    }

    func testReferrers() {
        func from(_ page: String, _ target: String) -> String? { RequestSpec.referrer(from: URL(string: page)!, to: URL(string: target)!) }
        XCTAssertEqual(from("https://a.com/reset?token=1#x", "https://a.com/f.zip"), "https://a.com/reset?token=1")
        XCTAssertEqual(from("https://a.com/reset?token=1", "https://b.com/f.zip"), "https://a.com/")
        XCTAssertEqual(from("https://a.com:8443/x", "https://a.com/f.zip"), "https://a.com:8443/")
        XCTAssertNil(from("https://a.com/reset?token=1", "http://a.com/f.zip"), "nothing over an insecure line")
        XCTAssertEqual(from("http://u:p@a.com/x", "http://a.com/f.zip"), "http://a.com/x")

        let spec = RequestSpec(url: URL(string: "https://a.com/f.zip")!, referrer: "https://a.com/page?token=1", headers: ["X-Api-Key": "k", "Authorization": "Bearer x", "Accept-Language": "de"])
        for empty in [nil, ""] as [String?] {
            var direct = spec
            direct.referrer = empty
            XCTAssertNil(direct.urlRequest().allHTTPHeaderFields?["Referer"], "an empty one is not the same as none")
        }
        let player = RequestSpec(url: URL(string: "https://a.com/list.m3u8")!, headers: ["Origin": "https://site.com"])
        XCTAssertEqual(player.urlRequest(to: URL(string: "https://cdn.net/1.ts")!).value(forHTTPHeaderField: "Origin"), "https://site.com")
        XCTAssertNil(player.urlRequest(to: URL(string: "http://cdn.net/1.ts")!).value(forHTTPHeaderField: "Origin"))
        let home = spec.urlRequest(), away = spec.urlRequest(to: URL(string: "https://cdn.net/f.zip")!), port = spec.urlRequest(to: URL(string: "https://a.com:444/f.zip")!)
        XCTAssertEqual(home.value(forHTTPHeaderField: "X-Api-Key"), "k")
        XCTAssertEqual(home.value(forHTTPHeaderField: "Referer"), "https://a.com/page?token=1")
        for r in [away, port] {
            XCTAssertNil(r.value(forHTTPHeaderField: "X-Api-Key"))
            XCTAssertNil(r.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(r.value(forHTTPHeaderField: "Accept-Language"), "de")
            XCTAssertEqual(r.value(forHTTPHeaderField: "Referer"), "https://a.com/")
        }
    }

    func testChangedFilesAreNoticed() {
        func info(_ date: String?, _ etag: String?) -> ResourceInfo { ResourceInfo(finalURL: URL(string: "https://a.com/f")!, total: 1, etag: etag, lastModified: date) }
        XCTAssertTrue(info("Mon", nil).differs(from: info("Tue", nil)))
        XCTAssertFalse(info("Mon", nil).differs(from: info("Tue", nil), lenient: true))
        XCTAssertFalse(info("Mon", "1").differs(from: info("Tue", "1")))
        XCTAssertTrue(info("Mon", "1").differs(from: info("Tue", "2")))
        XCTAssertFalse(info("Mon", "1").differs(from: info("Mon", "2")), "mirrors")
        XCTAssertTrue(info(nil, "1").differs(from: info(nil, "2")))
        XCTAssertFalse(info(nil, nil).differs(from: info("Mon", "1")))
        XCTAssertNil(ContentRange("bytes 0-5/-5")?.total)
    }

    /// The same rule for files that a queue keeps up to date.
    func testNewVersionsAreNoticed() {
        func version(_ date: String?, _ etag: String?, _ size: Int64? = 5) -> FileVersion { FileVersion(etag: etag, lastModified: date, size: size) }
        XCTAssertFalse(version("Mon", "1").differs(from: version("Tue", "1")), "a server that always says “just now”")
        XCTAssertFalse(version("Mon", "1").differs(from: version("Mon", "2")), "mirrors")
        XCTAssertTrue(version("Mon", "1").differs(from: version("Tue", "2")))
        XCTAssertTrue(version("Mon", "1").differs(from: version("Mon", "1", 6)))
        XCTAssertTrue(version("Mon", nil).differs(from: version("Tue", nil))); XCTAssertTrue(version("Mon", "1").differs(from: version("Tue", nil)))
        XCTAssertTrue(version(nil, "1").differs(from: version("Tue", "2"))); XCTAssertFalse(version(nil, "1").differs(from: version(nil, "1")))
        XCTAssertFalse(version("Mon", "1").differs(from: version(nil, nil, nil)))
    }

    func testOddLinksInLists() {
        XCTAssertEqual(Links.find(in: "(see https://a.com/x.zip), and https://a.com/Don't%20Stop.mp3. Or https://en.example/Foo_(bar)!").map(\.absoluteString), ["https://a.com/x.zip", "https://a.com/Don't%20Stop.mp3", "https://en.example/Foo_(bar)"])
        XCTAssertEqual(Links.offers(in: Data("https://a.com/Don't%20Stop.mp3\n".utf8)).count, 1)
        XCTAssertEqual(Links.offers(in: Data("<html><a href='https://a.com/x?a=1&amp;b=2'>x</a><a href=/local.zip>y</a></html>".utf8)).map(\.request.url.absoluteString), ["https://a.com/x?a=1&b=2"])
        XCTAssertNil(Links.offers(in: Data("<\nhttps://a.com/1.zip\nreferer: file:///System/Applications/Utilities/Terminal.app\n>\n".utf8))[0].page)
        XCTAssertEqual(Links.expand("https://x.com/" + String(repeating: "[1-1]", count: 50_000)).count, 0)
    }

    func testCancellingADownloadFromGitHub() async throws {
        let server = try MiniServer(size: 4_000_000)
        server.speed = 50_000
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), digest = "sha256:" + String(repeating: "0", count: 64), url = server.url
        let task = Task { try await GitHubRelease.Asset(name: "x", size: 4_000_000, url: url, digest: digest).fetch(to: file) { _ in } }
        try await Task.sleep(for: .milliseconds(500))
        let began = Date()
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        for e in ["part", "state"] { try? FileManager.default.removeItem(at: file.appendingPathExtension(e)) }
    }
}
