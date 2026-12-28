import Foundation

/// What was found on a page, the way the window shows it: by type, with what the user has ticked and which quality
/// they want of each video.
public struct FinderList: Sendable {
    public typealias Found = ContentFinder.Found
    public typealias Kind = ContentFinder.Kind

    private var finds: [Int: Found] = [:]
    /// The numbers of the finds of each type. They count up, so sorting by them is the order of discovery.
    private var order: [Kind: [Int]] = [:]
    /// Where the user wants something else than the usual quality.
    private var wishes: [Int: MediaChoice] = [:]
    public private(set) var ticked = Set<Int>()
    /// What is among the user's downloads already.
    public private(set) var taken = Set<Int>()
    /// The user hasn't ticked or unticked anything yet.
    private var isUntouched = true

    public init() {}

    public subscript(id: Int) -> Found? { finds[id] }
    public var count: Int { finds.count }
    public func count(of kind: Kind) -> Int { order[kind]?.count ?? 0 }

    // MARK: Finding

    /// Returns true if something has come or gone. Otherwise, only more is known about what was there.
    @discardableResult
    public mutating func add(_ news: [Found]) -> Bool {
        var hasMoved = false
        for f in news {
            let old = finds[f.id]?.kind, new = f.isGone ? nil : f.kind
            if old != new {
                if let old, let i = order[old]?.firstIndex(of: f.id) { order[old]?.remove(at: i) }
                if let new { order[new, default: []].insert(f.id, at: order[new]?.lastIndex { $0 < f.id }.map { $0 + 1 } ?? 0) }
                hasMoved = true
            }
            finds[f.id] = f.isGone ? nil : f
        }
        for f in news where f.isGone {
            if let heir = f.heir, finds[heir] != nil { pass(f.id, on: heir) }
            ticked.remove(f.id)
            taken.remove(f.id)
            wishes[f.id] = nil
        }
        // On a page with one video, that is what the user came for.
        if isUntouched, hasMoved { ticked = count(of: .video) == 1 ? Set(order[.video]!).subtracting(taken) : [] }
        return hasMoved
    }

    /// Something else has taken its place in the list. The user wants the same with that.
    private mutating func pass(_ id: Int, on heir: Int) {
        if taken.contains(id) { setTaken([heir]) } else if ticked.contains(id), !taken.contains(heir) { ticked.insert(heir) }
        guard let wish = wishes[id], wishes[heir] == nil else { return }
        if let quality = Quality(wish) { choose(quality, for: [heir]) } else { wishes[heir] = wish }
    }

    // MARK: Showing

    /// What to show, type by type.
    /// - Parameters:
    ///   - kind: only this type.
    ///   - words: only what has all of these in its name, title or address.
    public func groups(_ kind: Kind? = nil, matching words: String = "") -> [(kind: Kind, ids: [Int])] {
        let words = words.split(whereSeparator: \.isWhitespace)
        return (kind.map { [$0] } ?? Kind.allCases).compactMap { k in
            var ids = order[k] ?? []
            if !words.isEmpty {
                ids = ids.filter { id in
                    guard let f = finds[id] else { return false }
                    let places = [f.name, f.title ?? "", f.url.path]
                    return words.allSatisfy { word in places.contains { $0.localizedStandardContains(word) } }
                }
            }
            return ids.isEmpty ? nil : (k, ids)
        }
    }

    /// What the page calls it, if that says more than its name does.
    public static func caption(of f: Found) -> String? {
        guard let title = f.title?.prefix(1000).split(whereSeparator: \.isWhitespace).joined(separator: " "), !title.lowercased().hasPrefix("http") else { return nil }
        func bare(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber } }
        let words = bare(title)
        return words.count < 2 || empty.contains(words) || bare(f.name).contains(words) ? nil : String(title.prefix(200))
    }
    /// What links say when they don't say anything.
    private static let empty: Set<String> = ["download", "downloadnow", "downloadhere", "here", "clickhere", "link", "directlink", "open", "view", "image", "picture", "photo", "video", "audio", "file", "play", "more", "untitled"]

    // MARK: Ticking

    public mutating func tick(_ ids: some Sequence<Int>, _ on: Bool) {
        isUntouched = false
        if on { ticked.formUnion(ids.filter { finds[$0] != nil }) } else { ticked.subtract(ids) }
    }

    /// These are among the user's downloads now, so they have been dealt with. Or they aren't any more.
    public mutating func setTaken(_ ids: some Sequence<Int>, _ on: Bool = true) {
        guard on else { return taken.subtract(ids) }
        taken.formUnion(ids)
        ticked.subtract(ids)
    }

    /// What "Select all" is about: everything the user doesn't have yet. Once they have it all, they must want it again.
    public func selectable(of ids: [Int]) -> [Int] {
        let new = ids.filter { !taken.contains($0) }
        return new.isEmpty ? ids : new
    }

    // MARK: Qualities

    /// A quality that several videos can have in common, whatever each of them calls it.
    public enum Quality: Hashable, Sendable {
        case height(Int), sound

        /// Nil if the label doesn't say, such as "Best quality".
        public init?(_ c: MediaChoice) {
            if Self.sounds.contains(c.ext.lowercased()) { self = .sound; return }
            let digits = c.label.prefix { $0.isASCII && $0.isNumber }
            switch c.label.dropFirst(digits.count).first {
            case "p": if let h = Int(digits) { self = .height(h) } else { return nil }
            case "K": if digits == "8" { self = .height(4320) } else if digits == "4" { self = .height(2160) } else { return nil }
            default: return nil
            }
        }
        private static let sounds = Set(Category.defaults.first { $0.id == "music" }?.extensions ?? [])

        public var name: String { switch self { case .height(4320): "8K"; case .height(2160): "4K"; case .height(let h): "\(h)p"; case .sound: "Audio only" } }
    }

    /// The quality to fetch: the user's own choice, or else 1080p, because that plays everywhere, or else the best.
    public func choice(for id: Int) -> MediaChoice? {
        guard let all = finds[id]?.choices, !all.isEmpty else { return nil }
        if let wish = wishes[id], let found = all.first(where: { $0.id == wish.id }) ?? all.first(where: { $0.label == wish.label }) { return found }
        return all.first { Quality($0) == .height(1080) } ?? all[0]
    }

    public mutating func choose(_ choice: MediaChoice, for id: Int) { wishes[id] = choice }

    /// What can be chosen for several videos at once, best first.
    public func qualities(of ids: some Sequence<Int>) -> [Quality] {
        Set(ids.flatMap { finds[$0]?.choices ?? [] }.compactMap(Quality.init)).sorted { a, b in
            switch (a, b) { case (.height(let x), .height(let y)): x > y; case (.height, .sound): true; default: false }
        }
    }

    /// Each gets the best it has up to this height. If everything it has is larger, the smallest of that.
    /// Those that can't be had without their picture stay as they are.
    public mutating func choose(_ quality: Quality, for ids: some Sequence<Int>) {
        for id in ids {
            let all = finds[id]?.choices ?? []
            switch quality {
            case .sound: if let c = all.first(where: { Quality($0) == .sound }) { wishes[id] = c }
            case .height(let most):
                let sized = all.compactMap { c in if case .height(let h)? = Quality(c) { (c, h) } else { nil } }
                if let c = sized.first(where: { $0.1 <= most }) ?? sized.last { wishes[id] = c.0 }
            }
        }
    }

    // MARK: Downloading

    /// Nil as long as nobody knows.
    public func size(of id: Int) -> Int64? {
        guard let f = finds[id] else { return nil }
        return f.choices.isEmpty ? f.size : choice(for: id)?.size
    }

    /// What is known of the size of several. False if some of them don't say.
    public func size(of ids: some Sequence<Int>) -> (bytes: Int64, isAll: Bool) {
        ids.reduce((0, true)) { sum, id in size(of: id).map { (sum.0.plus(max(0, $0)), sum.1) } ?? (sum.0, false) }
    }

    /// - Parameter folder: where to save it, if not in the folder for its type.
    public func offer(for id: Int, in folder: URL? = nil) -> DownloadCenter.Offer? {
        guard let f = finds[id] else { return nil }
        let choice = choice(for: id), url = choice?.url ?? f.url
        // What the browser said when it asked for this very address is right as it is.
        let request = f.request.url == url ? f.request : f.request.aimed(at: url, from: f.page)
        let name = choice.map { (f.name as NSString).deletingPathExtension + "." + $0.ext } ?? f.name
        return .init(request: request, name: name, size: size(of: id), source: choice?.source, page: f.page, folder: folder, needsTitle: f.needsTitle)
    }
}

#if DEBUG
extension ContentFinder.Found {
    /// For pictures and tests of the window, which show finds that nobody has looked for.
    public init(pretending id: Int, _ kind: ContentFinder.Kind, _ name: String, _ title: String?, _ url: URL, on page: URL, size: Int64?, detail: String?, picture: URL?, choices: [MediaChoice], request: RequestSpec) {
        self.init(id: id, kind: kind, name: name, title: title, url: url, page: page, size: size, detail: detail, picture: picture, choices: choices, request: request)
    }
}
#endif
