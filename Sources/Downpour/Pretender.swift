#if DEBUG
import DownpourCore
import Foundation

/// Takes the place of a search through a page, for pictures and tests. It has found everything at once.
final class Pretender: PageSearch {
    private let progress: ContentFinder.Progress
    private var finds: [ContentFinder.Found]

    init(_ finds: [ContentFinder.Found], doing: String? = nil, problem: String? = nil, note: String? = nil) {
        var p = ContentFinder.Progress()
        (p.doing, p.isDone, p.problem, p.note) = (doing ?? "", doing == nil, problem, note)
        (progress, self.finds) = (p, finds)
    }

    func start() {}
    func stop() {}
    func add(_ leads: [ContentFinder.Lead], cookies: [BrowserCookie]) {}
    func add(_ more: [ContentFinder.Found]) { finds += more }
    func news() -> (ContentFinder.Progress, [ContentFinder.Found]) { defer { finds = [] }; return (progress, finds) }
}

/// Finds exactly what the browser has come across, for the test that speaks to the app the way the browser does.
/// `DOWNPOUR_FINDER=leads` puts it to work.
final class Echo: PageSearch {
    static let isWanted = ProcessInfo.processInfo.environment["DOWNPOUR_FINDER"] == "leads"
    private let page: URL
    private var visitor: RequestSpec
    private var count = 0, finds: [ContentFinder.Found] = []

    init(_ page: URL, _ leads: [ContentFinder.Lead], _ visitor: RequestSpec) {
        (self.page, self.visitor) = (page, visitor)
        add(leads, cookies: [])
    }

    func start() {}
    func stop() {}
    func add(_ leads: [ContentFinder.Lead], cookies: [BrowserCookie]) {
        visitor.cookies += cookies.filter { !visitor.cookies.contains($0) }
        for l in leads {
            let page = l.page ?? page
            var request = visitor.aimed(at: l.url, from: page)
            request.headers.merge(l.headers) { $1 }
            finds.append(.init(pretending: count, l.way == .picture ? .picture : l.way == .media ? .video : .other, l.url.lastPathComponent, l.text, l.url, on: page, size: nil, detail: nil, picture: l.picture, choices: [], request: request))
            count += 1
        }
    }
    func news() -> (ContentFinder.Progress, [ContentFinder.Found]) {
        var p = ContentFinder.Progress()
        p.isDone = true
        defer { finds = [] }
        return (p, finds)
    }
}
#endif
