import DownpourCore
import Foundation

// downpour-cli <url> -o <file> [-n connections] [-l bytes/s] [--header k=v] [--cookie n=v@domain]
//   [--stop-after bytes] [--wake-after bytes] [--user u:p] [--timeline]
// Prints one line of JSON when done. Used by the test suite.

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    defer { args.removeSubrange(i...(i + 1)) }
    return args[i + 1]
}
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

var options = EngineOptions()
options.isListed = true
if let n = option("-n").flatMap(Int.init) { options.connections = n }
if let n = option("--stall").flatMap(Double.init) { options.stallTimeout = n }
if let n = option("--pause").flatMap(Double.init) { options.longestPause = n }
if let n = option("--attempts").flatMap(Int.init) { options.maxAttempts = n }
if let n = option("--patience").flatMap(Double.init) { options.patience = n }
let limit = option("-l").flatMap(Int64.init) ?? 0
let stopAfter = option("--stop-after").flatMap(Int64.init)
var wakeAfter = option("--wake-after").flatMap(Int64.init) // from then on, it is as if the Mac had just woken up
let output = URL(fileURLWithPath: option("-o") ?? "download.out")
let timeline = flag("--timeline")
var headers: [String: String] = [:]
while let h = option("--header") { let p = h.split(separator: "=", maxSplits: 1); headers[String(p[0])] = String(p[1]) }
var cookies: [BrowserCookie] = []
while let c = option("--cookie") {
    let at = c.split(separator: "@"), p = at[0].split(separator: "=", maxSplits: 1)
    cookies.append(BrowserCookie(name: String(p[0]), value: String(p[1]), domain: String(at[1])))
}
let user = option("--user")?.split(separator: ":", maxSplits: 1).map(String.init)
guard let raw = args.first, let url = Links.url(raw) else { print("usage: downpour-cli <url> -o <file>"); exit(2) }

let referrer = headers.removeValue(forKey: "Referer")
let spec = RequestSpec(url: url, referrer: referrer, headers: headers, cookies: cookies, username: user?.first, password: user?.last)

// "--grab <links deep>" lists the files that a website links to. "--types zip,pdf" looks for those only.
if let depth = option("--grab").flatMap(Int.init) {
    var plan = GrabPlan(start: url)
    plan.depth = depth
    plan.types = Set(option("--types")?.split(separator: ",").map(String.init) ?? [])
    let grabber = SiteGrabber(plan: plan), begun = Date()
    var files: [Int: SiteGrabber.Found] = [:]
    grabber.start()
    while true {
        let (progress, news) = grabber.news()
        news.forEach { files[$0.id] = $0 }
        if progress.isDone {
            files = files.filter { !$0.value.isPage }
            files.values.sorted { $0.id < $1.id }.forEach { print("\($0.name) | \($0.size ?? -1) | \($0.text ?? "-") | \($0.url)") }
            print("\(progress.pagesRead) pages, \(files.count) files, title: \(progress.title ?? "-")" + (progress.pagesMissing > 0 ? ", \(progress.pagesMissing) pages didn’t answer" : "") + (progress.problem.map { ", problem: \($0)" } ?? ""))
            exit(0)
        }
        if timeline { FileHandle.standardError.write(Data(String(format: "%5.1fs %d of %d pages, %d files, %d sizes\n", Date().timeIntervalSince(begun), progress.pagesRead, progress.pagesKnown, files.count, files.values.filter { $0.size != nil }.count).utf8)) }
        try? await Task.sleep(for: .milliseconds(timeline ? 2000 : 100))
    }
}

// "--find" lists everything on a page that can be downloaded, and says on standard error what it is doing.
// "--seconds 60" stops it after that time. "--timeline" also lists what was taken off again.
if flag("--find") {
    let limit = option("--seconds").flatMap(Double.init) ?? .infinity, finder = ContentFinder(page: url, visitor: spec), begun = Date()
    var finds: [Int: ContentFinder.Found] = [:], doing = ""
    func note(_ text: String) { FileHandle.standardError.write(Data(String(format: "%6.1fs  %@\n", Date().timeIntervalSince(begun), text).utf8)) }
    finder.start()
    while true {
        let (progress, news) = finder.news()
        news.forEach { finds[$0.id] = $0 }
        let left = finds.values.filter { !$0.isGone }
        if progress.doing != doing { doing = progress.doing; note("\(doing), \(left.count) found") }
        if progress.isDone || Date().timeIntervalSince(begun) > limit {
            finder.stop()
            for f in finds.values.sorted(by: { $0.id < $1.id }) where !f.isGone || timeline { print((f.isGone ? "GONE " : "") + "\(f.kind.rawValue) | \(f.name) | \(f.size ?? -1) | \(f.detail ?? "-") | \(f.choices.count) | \(f.url)") }
            note((progress.isDone ? "done" : "out of time") + ", \(left.count) found, \(finds.count - left.count) taken off again" + (progress.problem.map { ", problem: \($0)" } ?? "") + (progress.note.map { ", note: \($0)" } ?? ""))
            exit(0)
        }
        try? await Task.sleep(for: .milliseconds(100))
    }
}

// "--inspect" lists the qualities of a stream; "--pick <label>" downloads one of them.
let inspecting = flag("--inspect"), pick = option("--pick"), viaTool = flag("--page")
var job: any DownloadJob = url.scheme?.hasPrefix("ftp") == true ? FTPDownload(spec: spec, part: output.appendingPathExtension("part"), state: output.appendingPathExtension("state"), options: options, limiters: [RateLimiter(bytesPerSecond: limit)]) : SegmentedDownload(spec: spec, part: output.appendingPathExtension("part"), state: output.appendingPathExtension("state"),
                                             options: options, limiters: [RateLimiter(bytesPerSecond: limit)])
if inspecting || pick != nil {
    let offer = await (viaTool ? MediaInspector.inspectPage(url, as: spec) : MediaInspector.inspect(spec))
    if inspecting || offer.choices.isEmpty {
        for c in offer.choices { print("\(c.label) | \(c.detail ?? "-") | \(c.size ?? 0)") }
        if let problem = offer.problem { print("problem: \(problem)") }
        if let note = offer.note { print("note: \(note)") }
        exit(0)
    }
    guard let choice = offer.choices.first(where: { $0.label == pick }), let source = choice.source else { print("no such choice"); exit(1) }
    let work = output.appendingPathExtension("work")
    let limiters = [RateLimiter(bytesPerSecond: limit)]
    options.isListed = false // as in the app, where the files of a video are nobody else's business
    job = StreamDownload(spec: spec, source: source, work: work, options: options, limiters: limiters)
}
let started = Date()
var name = ""
var peak = 0

func report(_ result: String) -> Never {
    let s = job.snapshot()
    let fields: [String: Any] = ["result": result, "name": name, "seconds": Date().timeIntervalSince(started),
                                 "received": s.received, "total": s.total ?? -1, "resumable": s.resumable as Any? ?? "unknown", "peak": peak, "repairs": (job as? SegmentedDownload)?.repairs ?? 0, "wires": (job as? SegmentedDownload)?.overWires ?? 0, "note": s.note ?? ""]
    print(String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: .sortedKeys), as: UTF8.self))
    exit(result == "finished" || result == "stopped" ? 0 : 1)
}

job.onEvent = { event in
    switch event {
    case .ready(let info): name = info.suggestedName
    case .finished(let file):
        for old in [output, output.appendingPathExtension("state")] { try? FileManager.default.removeItem(at: old) }
        try! FileManager.default.moveItem(at: file, to: output)
        report("finished")
    case .failed(let error): report("failed: \(error)")
    }
}
job.start()

let timer = DispatchSource.makeTimerSource(queue: .global())
var ticks = 0, before: [Int: Int64] = [:]
timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
timer.setEventHandler {
    let s = job.snapshot()
    peak = max(peak, s.connections.filter { $0.status == .receiving }.count)
    ticks += 1
    if timeline, ticks % 10 == 0 {
        // One letter for each connection: R gets something, r got nothing in the last half second, c waits for an answer.
        let each = s.connections.map { c in c.status == .connecting ? "c" : c.status == .idle ? "." : c.status == .waiting ? "w" : c.received > (before[c.id] ?? 0) ? "R" : "r" }.joined()
        before = Dictionary(s.connections.map { ($0.id, $0.received) }) { $1 }
        FileHandle.standardError.write(Data(String(format: "%5.1fs %9lld %8.0f KB/s  %@  %@\n", Date().timeIntervalSince(started), s.received, s.speed / 1000, each, "\(s.phase)").utf8))
    }
    if let at = wakeAfter, s.received >= at { wakeAfter = nil; job.reconnect() }
    if let stopAfter, s.received >= stopAfter { timer.cancel(); job.stop { report("stopped") } }
}
timer.resume()
while true { try? await Task.sleep(for: .seconds(3600)) }
