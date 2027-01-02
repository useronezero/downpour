import Foundation

/// An address that has turned up on a page, with everything that is known about it.
struct Tip: Sendable {
    var url: URL
    var way: ContentFinder.Lead.Way
    var text: String?
    /// What the browser said when it asked for this itself, and to which server. No other gets to hear that, also when it
    /// turns out that this stands for an address somewhere else.
    var headers: [String: String] = [:]
    var listener: Site?
    /// The name and password in its address, for the server that it is on.
    var login: Login?
    /// The page it is on, which can be one inside the main page.
    var page: URL
    /// What addresses on that page are relative to, if that isn't the page itself.
    var base: URL?
    var picture: URL?
    /// What the page wants it to be called, and says about it.
    var name: String?
    var type: String?
    var size: Int64?
    var seconds: Double?
    var width: Int?
    var height: Int?
    var full: PageScan.Size?
    /// Comes from a script or from data, where it may be an example or long gone. It is only listed once the server
    /// has confirmed it.
    var isDoubtful = false
    /// How many files there are between the page and this: none for what the page itself says, one for what a script says.
    var distance = 0
    /// The same for pages inside pages.
    var depth = 0
    /// Another address to try if this one leads nowhere.
    var spare: URL?
    /// Named by somebody else than the searched website, such as an advert in a frame. That must not have anything fetched
    /// there with the user's login.
    var isForeign = false
    /// The order on the page, for what can only be listed once its server has answered. Zero for what is in the list at once.
    var turn = 0
}

/// What has been found on a page: everything once, the best version of it, and under a name of its own.
///
/// Often there are several ways to the same thing: a stream and its qualities, a video that the engine knows as well, a
/// picture and the small one that links to it. Only one of them is in the list, and stands for the others. They are kept
/// here, and come back if it turns out not to be there.
struct Finds {
    typealias Found = ContentFinder.Found

    /// What nobody but the search needs to know about a find.
    struct Note {
        enum Origin { case file, stream, engine }
        var tip: Tip
        var origin = Origin.file
        /// Of a stream: the playlists in its overview.
        var inner: Set<String> = []
        /// By these it is recognised on another server: some of its pieces, and the ends of those playlists' addresses.
        var marks: Set<String> = []
        var doors: Set<String> = []
        /// Where its pieces come from, for the cookies.
        var sources: [URL] = []
        /// From the engine: for each of its files, the addresses it can have. The best comes last.
        var files: [[String]] = []
        /// The engine has found no other video on that page.
        var isOnly = false
        var version: ContentFinder.Version?
        /// The server has been asked about it, will be, or had better not be.
        var isAsked = false
        /// The name was made up from a title, so several can have the same.
        var hasTitle = false

        fileprivate(set) var name = ""
        /// The server doesn't have it. `isRefused` if it wouldn't say, which can change.
        fileprivate(set) var isMissing = false
        fileprivate(set) var isRefused = false
        /// Of a picture: the smaller ones that it stands for, the largest last. They have to do if it isn't there.
        fileprivate(set) var smaller: [(rank: Int, url: URL)] = []
        /// The find that leads to the very same file, and the one that offers the same and more.
        fileprivate(set) var twin: Int?
        fileprivate(set) var keeper: Int?
    }

    private(set) var list: [Found] = []
    private(set) var notes: [Note] = []
    private let most: Int
    /// What has changed since somebody asked, and what has ever been in the list.
    private var changed = Set<Int>()
    private var shown = Set<Int>()
    /// Which find has an address.
    private var places: [String: Int] = [:]
    private var twins: [Int: [Int]] = [:]
    /// Those that need a look at how they belong together: streams, what the engine has found, and what those consist of.
    private var clips: [Int] = []
    private var parts = Set<String>()
    private var inner = Set<String>()
    private var kept = Set<Int>()
    private var isUnsettled = false
    /// Pictures on the page by what they show, links to pictures by the same, and links by the small picture on them.
    private var pictures: [String: Int] = [:]
    private var links: [String: [Int]] = [:]
    private var stands: [String: Int] = [:]
    private var smalls: [Int: Set<String>] = [:]
    /// Who has which name, in the order in which they were found.
    private var seats: [String: [Int]] = [:]
    private var untidy = Set<String>()
    /// Those that have come back and haven't been asked about.
    private var back: [Int] = []

    init(most: Int) { self.most = most }

    var isEmpty: Bool { list.allSatisfy(\.isGone) }
    var isFull: Bool { list.count >= most }
    func place(of key: String) -> Int? { places[key] }
    /// Whether this is the playlist of one quality of a stream that is in here.
    func isInner(_ key: String) -> Bool { inner.contains(key) }

    // MARK: Adding

    /// Returns nil if this address is in here already, or if there is no more room.
    /// - Parameter other: a name to use if somebody else has the first.
    @discardableResult
    mutating func add(_ find: Found, _ note: Note, or other: String? = nil) -> Int? {
        let key = ContentFinder.key(find.url), id = list.count
        guard places[key] == nil, !isFull else { return nil }
        var find = find, note = note
        find.id = id
        // The qualities of a stream make room for it, and that goes for the name as well.
        if let other, seats[find.name]?.contains(where: { note.inner.isEmpty || !note.inner.contains(ContentFinder.key(list[$0].url)) }) == true, seats[other]?.isEmpty != false { find.name = other }
        note.name = find.name
        list.append(find)
        notes.append(note)
        places[key] = id
        if find.kind == .picture, note.origin == .file { place(picture: id) }
        if note.origin != .file {
            clips.append(id)
            inner.formUnion(note.inner)
            parts.formUnion(note.inner)
            parts.formUnion(note.files.joined())
        }
        if note.origin != .file || parts.contains(key) { isUnsettled = true }
        if notes[id].keeper == nil { shown.insert(id); changed.insert(id); sit(id) } else { list[id].isGone = true }
        return id
    }

    /// Another address of something in here.
    mutating func alias(_ key: String, of id: Int) { if places[key] == nil { places[key] = id; if parts.contains(key) { isUnsettled = true } } }

    mutating func change(_ id: Int, _ body: (inout Found) -> Void) {
        let hadNumber = isNumbered(id)
        body(&list[id])
        changed.insert(id)
        // It has turned out to be a video, for instance.
        if !hadNumber, isNumbered(id), !list[id].isGone { sit(id) }
    }
    mutating func note(_ id: Int, _ body: (inout Note) -> Void) { body(&notes[id]) }

    mutating func rename(_ id: Int, _ name: String) {
        guard name != notes[id].name else { return }
        let isSitting = !list[id].isGone
        if isSitting { stand(up: id) }
        notes[id].name = name
        change(id) { $0.name = name }
        if isSitting { sit(id) }
    }

    /// A larger version of a picture takes the place of a smaller one.
    mutating func replace(_ id: Int, with find: Found, _ note: Note) {
        let old = list[id]
        rename(id, find.name)
        change(id) {
            $0.url = find.url; $0.request = find.request; $0.detail = find.detail
            $0.size = nil
            $0.picture = old.picture ?? old.url
            $0.title = old.title ?? find.title
        }
        for url in [notes[id].tip.spare, old.url] { if let url { keep(url, rank: notes[id].version?.rank ?? 0, behind: id) } }
        notes[id].tip = note.tip
        notes[id].version = note.version
        notes[id].isAsked = false
        places[ContentFinder.key(find.url)] = id
        settle(picture: id)
    }

    /// A smaller version of a picture that is in here. With twenty of them, one will be there.
    mutating func keep(_ url: URL, rank: Int, behind id: Int) {
        guard notes[id].smaller.count < 20 else { return }
        notes[id].smaller.insert((rank, url), at: notes[id].smaller.firstIndex { $0.rank > rank } ?? notes[id].smaller.count)
    }

    /// Goes back to another address for a picture that isn't where it should be. From then on, it is no larger than that.
    mutating func fallBack(_ id: Int) -> URL? {
        guard let url = notes[id].tip.spare ?? notes[id].smaller.popLast()?.url else { return nil }
        notes[id].tip.spare = nil
        notes[id].tip.url = url
        notes[id].version = ContentFinder.version(of: url)
        return url
    }

    /// The page has a link to it as well, so it counts for itself.
    /// - Parameter small: the picture on that link.
    mutating func offer(_ id: Int, _ small: URL?) {
        if notes[id].tip.way != .link {
            notes[id].tip.way = .link
            if list[id].kind == .picture { notes[id].keeper = nil; place(picture: id); update(id) }
            if parts.contains(ContentFinder.key(list[id].url)) { isUnsettled = true }
        }
        if list[id].kind == .picture, let small { place(small, on: id) }
    }

    // MARK: Coming and going

    /// The server doesn't have it.
    mutating func lose(_ id: Int, isRefused: Bool = false) {
        notes[id].isRefused = isRefused
        guard !notes[id].isMissing else { return }
        notes[id].isMissing = true
        followUp(id)
    }

    /// It is something else than it seemed, and will be added as that. So its addresses have to be free, and it never comes back.
    mutating func giveUp(_ id: Int) {
        lose(id)
        places = places.filter { $0.value != id }
    }

    /// It is there after all.
    mutating func regain(_ id: Int) {
        guard notes[id].isMissing else { return }
        notes[id].isMissing = false
        notes[id].isRefused = false
        followUp(id)
    }

    /// This address leads to a file. If another one in here does as well, only one of the two stays, and who was answered first has no
    /// say in it: it is the one whose own address that is, then the page's own, then the one that has been in the list for longer. Two
    /// that nobody could list before they were answered go by their order on the page.
    mutating func arrive(_ id: Int, at key: String) {
        guard let other = places[key].map({ standing(for: $0) }), other != id else { return alias(key, of: id) }
        let (a, b) = (notes[other].tip, notes[id].tip)
        let stays = notes[other].origin != .file || ContentFinder.key(list[other].url) == key || (a.isForeign != b.isForeign ? b.isForeign : a.turn > 0 && b.turn > 0 ? a.turn < b.turn : other < id)
        if stays { return join(id, to: other) }
        join(other, to: id)
        isUnsettled = true // the other one can have been part of a video
    }

    /// The one that is in the list for it, if that is another address of the same file.
    func standing(for id: Int) -> Int {
        var id = id
        while let twin = notes[id].twin, !notes[twin].isMissing { id = twin }
        return id
    }

    /// Two addresses have led to the very same file.
    mutating func join(_ id: Int, to other: Int) {
        var other = other
        while let next = notes[other].twin, next != id { other = next }
        guard id != other, notes[other].twin == nil, !notes[other].isMissing else { return }
        notes[id].twin = other
        twins[other, default: []].append(id)
        if notes[id].tip.way == .link { offer(other, nil) }
        // What one of them says and shows is right for the other as well.
        let (find, text) = (list[other], notes[id].tip.text)
        if find.title.map(ContentFinder.isPhrase) ?? true, let text, !ContentFinder.isPhrase(text) || find.title == nil { change(other) { $0.title = text } }
        if find.picture == nil, let picture = list[id].picture, picture != find.url { change(other) { $0.picture = picture } }
        update(id)
    }

    private mutating func followUp(_ id: Int) {
        update(id)
        twins[id]?.forEach { update($0) }
        if list[id].kind == .picture {
            if notes[id].tip.way == .link { for p in [pictures[same(id)]] + (smalls[id] ?? []).map({ places[$0] }) { if let p, p != id { settle(picture: p) } } }
        } else if notes[id].origin != .file || kept.contains(id) || parts.contains(ContentFinder.key(list[id].url)) { isUnsettled = true }
    }

    /// Whether it is in the list follows from what is known about it and about its like.
    private mutating func update(_ id: Int) {
        let n = notes[id], isGone = n.isMissing || n.keeper != nil || n.twin.map { !notes[$0].isMissing } ?? false
        guard isGone != list[id].isGone else { return }
        list[id].isGone = isGone
        changed.insert(id)
        if isGone { stand(up: id) } else {
            shown.insert(id)
            sit(id)
            if !n.isAsked { back.append(id) }
        }
    }

    // MARK: Pictures

    /// A link to a picture counts for itself. What the page only shows is the same picture if it is the small one on such a
    /// link, or another size of it.
    private mutating func place(picture id: Int) {
        let same = same(id)
        if notes[id].tip.way == .link {
            links[same, default: []].append(id)
            if let small = notes[id].tip.picture { place(small, on: id) }
            if let p = pictures[same], p != id { settle(picture: p) }
        } else {
            if pictures[same].map({ notes[$0].isMissing }) ?? true { pictures[same] = id }
            settle(picture: id)
        }
    }

    private mutating func place(_ small: URL, on link: Int) {
        let key = ContentFinder.key(small)
        guard stands[key] == nil else { return }
        stands[key] = link
        smalls[link, default: []].insert(key)
        if let p = places[key], p != link { settle(picture: p) }
    }

    /// What a picture shows, whatever its size.
    private func same(_ id: Int) -> String { (notes[id].version ?? ContentFinder.version(of: list[id].url)).same }

    private mutating func settle(picture id: Int) {
        guard list[id].kind == .picture, notes[id].tip.way != .link else { return }
        let version = notes[id].version ?? ContentFinder.version(of: list[id].url)
        var better = (links[version.same] ?? []).filter { (notes[$0].version?.rank ?? 10_000) >= version.rank }
        for url in [list[id].url, notes[id].tip.spare] { if let url, let link = stands[ContentFinder.key(url)] { better.append(link) } }
        notes[id].keeper = better.first { !notes[$0].isMissing }
        update(id)
    }

    /// The picture that this is another size of, unless it is one that a link leads to.
    func picture(like version: ContentFinder.Version) -> Int? { pictures[version.same].flatMap { notes[$0].isMissing ? nil : $0 } }

    // MARK: Videos

    /// Works out which of several ways to the same video is the one for the list. Starts from the beginning every time,
    /// because anything can turn out not to be there.
    mutating func settle() {
        guard isUnsettled else { return }
        isUnsettled = false
        var keepers: [Int: Int] = [:]
        func top(_ id: Int) -> Int { var id = id; while let next = keepers[id] { id = next }; return id }
        /// The file or stream with this address, or the one that stands for it.
        func holder(_ key: String) -> Int? {
            guard let x = places[key].map({ standing(for: $0) }) else { return nil }
            return notes[x].origin == .engine || notes[x].isMissing || list[x].kind == .picture ? nil : x
        }
        let streams = clips.filter { notes[$0].origin == .stream && !notes[$0].isMissing }, videos = clips.filter { notes[$0].origin == .engine && !notes[$0].isMissing }

        // A player loads the overview, and then the playlist of one quality.
        var overviews: [String: Int] = [:]
        for s in streams { for key in notes[s].inner {
            overviews[key] = overviews[key] ?? s
            if let x = holder(key), x != s, notes[x].inner.isEmpty, keepers[x] == nil { keepers[x] = s }
        } }
        // One video on several servers.
        for (i, a) in streams.enumerated() { for b in streams.dropFirst(i + 1) where keepers[a] == nil && keepers[b] == nil && isSame(a, b) {
            if list[b].choices.count > list[a].choices.count { keepers[a] = b } else { keepers[b] = a }
        } }

        var owners: [String: Int] = [:]
        for v in videos {
            let files = notes[v].files
            if let key = files.joined().first(where: { owners[$0] != nil }) { keepers[v] = owners[key]; continue }
            // What else in here has its files.
            let holders = files.map { file in file.compactMap { holder($0) }.first ?? file.compactMap { overviews[$0] }.first }
            // One that is just as long is probably the same. Of several, nobody knows which.
            let alike = streams.filter { keepers[$0] == nil && isAsLong($0, v) }, others = Set(holders.compactMap { $0.map(top) }).union(alike.count == 1 ? alike : [])
            // The engine's find goes only if everything it has is here already. Plain files are quicker to have, and don't run out.
            if !holders.contains(where: { $0 == nil }), let best = holders.last.flatMap({ $0 }) { keepers[v] = top(best) }
            else {
                for key in files.joined() { owners[key] = v }
                // What the page has a link to is a download of its own, even if it is also one of the qualities of a video.
                for x in others where keepers[x] == nil && !(notes[x].origin == .file && notes[x].tip.way == .link) && height(x) <= height(v) { keepers[x] = v }
            }
            for x in others { share(v, x) }
        }

        let all = kept.union(keepers.keys)
        kept = Set(keepers.keys)
        for id in all where notes[id].keeper != keepers[id] {
            notes[id].keeper = keepers[id]
            update(id)
        }
    }

    private func height(_ id: Int) -> Int { list[id].choices.compactMap { ContentFinder.height($0.label) }.max() ?? 0 }

    /// The engine knows what a video is called, how long it is and what it looks like. All that is right for its files too.
    private mutating func share(_ video: Int, _ other: Int) {
        let v = list[video], o = list[other], own = notes[other].name as NSString, rest = ContentFinder.remains(of: own.deletingPathExtension)
        if o.picture == nil, let picture = v.picture { change(other) { $0.picture = picture } }
        if v.picture == nil, let picture = o.picture { change(video) { $0.picture = picture } }
        if o.detail == nil, let length = v.detail { change(other) { $0.detail = length } }
        guard let title = v.title, title != o.title else { return }
        if notes[other].origin == .stream {
            change(other) { $0.title = title }
            rename(other, ContentFinder.file(title, own.pathExtension))
        } else if let rest, notes[other].tip.name == nil, !notes[other].hasTitle {
            notes[other].hasTitle = true
            rename(other, ContentFinder.file(title + (rest.isEmpty ? "" : " " + rest), own.pathExtension))
        }
    }

    /// Whether two streams are made of the same pieces, or have a quality in common.
    private func isSame(_ a: Int, _ b: Int) -> Bool {
        guard isAsLong(a, b, always: true) else { return false }
        if !notes[a].marks.isEmpty, notes[a].marks == notes[b].marks || !notes[a].doors.isDisjoint(with: notes[b].doors) { return true }
        // The same video for two kinds of player: ".../8123/master.m3u8" and ".../8123/manifest.mpd"
        let (x, y) = (list[a].url, list[b].url), stems = [x, y].map { $0.deletingPathExtension().lastPathComponent.lowercased() }
        return x.host == y.host && x.pathExtension.lowercased() != y.pathExtension.lowercased() && x.deletingLastPathComponent().path == y.deletingLastPathComponent().path && (stems[0] == stems[1] || stems.allSatisfy { ContentFinder.remains(of: $0) == "" })
    }

    /// - Parameter always: or else only if one of them is the only video that the engine has found on the page.
    private func isAsLong(_ a: Int, _ b: Int, always: Bool = false) -> Bool {
        guard always || notes[a].isOnly || notes[b].isOnly, let x = list[a].detail.flatMap(PageScan.seconds), let y = list[b].detail.flatMap(PageScan.seconds) else { return false }
        return abs(x - y) <= 1 && (always || x > 10)
    }

    // MARK: Names

    /// Several videos on a page would otherwise all be called the same.
    private func isNumbered(_ id: Int) -> Bool { notes[id].hasTitle || list[id].kind == .video || list[id].kind == .audio }

    private mutating func sit(_ id: Int) {
        guard isNumbered(id) else { return }
        let name = notes[id].name, seat = seats[name]?.lastIndex { $0 < id }.map { $0 + 1 } ?? 0
        seats[name, default: []].insert(id, at: seat)
        untidy.insert(name)
    }

    private mutating func stand(up id: Int) {
        let name = notes[id].name
        guard let seat = seats[name]?.firstIndex(of: id) else { return }
        seats[name]?.remove(at: seat)
        untidy.insert(name)
    }

    /// The first has the name as it is, and the others get a number. Whenever one goes, those after it move up.
    private mutating func tidy() {
        for name in untidy {
            for (n, id) in (seats[name] ?? []).enumerated() {
                let new = n == 0 ? name : FileNaming.numbered(name, n + 1)
                if list[id].name != new { change(id) { $0.name = new } }
            }
        }
        untidy = []
    }

    // MARK: Asking

    /// Those that have come back to the list since the last call, and nobody has asked about yet.
    mutating func takeBack() -> [Int] {
        defer { back = [] }
        return back.filter { !notes[$0].isAsked && !list[$0].isGone }
    }

    /// What is new or has changed since the last call. What has never been in the list isn't mentioned.
    mutating func news() -> [Found] {
        settle()
        tidy()
        defer { changed = [] }
        return changed.sorted().filter(shown.contains).map { id in
            var find = list[id]
            find.heir = heir(of: id)
            return find
        }
    }

    /// Who stands for one that has gone. That can have been replaced in its turn.
    private func heir(of id: Int) -> Int? {
        var heir = id, steps = 0
        while list[heir].isGone {
            guard let next = notes[heir].keeper ?? notes[heir].twin, steps < 100 else { return nil }
            heir = next
            steps += 1
        }
        return heir == id ? nil : heir
    }
}
