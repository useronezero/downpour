import Foundation

/// The video engine's part in looking through a page: what it is asked, and what its answers mean for the list.
extension ContentSearch {
    private struct Reply: @unchecked Sendable { var info: [String: Any] }

    func ask(_ q: Question) async {
        defer {
            if q.isMain, !Task.isCancelled {
                lock.withLock {
                    if let others, !others.isEmpty { put(.offer(others), .sorting) }
                    others = nil
                }
            }
        }
        // The address of a player often says which video it has. That can be in the list without an answer, just like a link to it.
        let isPlayer = !q.isMain && q.find == nil, id = isPlayer ? ContentFinder.video(at: q.address) : nil, key = ContentFinder.key(q.address), player = Tip(url: q.address, way: .media, page: q.page, isForeign: q.isForeign)
        var isKnown = false
        let mayAsk = lock.withLock { () -> Bool in
            // It is in the list already, or being asked about. That mustn't use up one of the questions.
            if isPlayer, id.map(videos.contains) ?? false || finds.place(of: key) != nil || players[key] != nil { isKnown = true; return false }
            guard q.isMain || (q.find == nil ? spend("questions", Most.questions) : !isEngineBusy && spend("names", Most.names)) else { return false }
            if let id { videos.insert(id) }
            if isPlayer { players[key] = {} }
            return true
        }
        guard mayAsk else { return id == nil || isKnown ? () : offer(player) }
        defer { if isPlayer { lock.withLock { players[key] = nil } } }
        /// It hasn't got anywhere, so whoever else has named the video counts again. The player does too, if that wasn't because
        /// of the video.
        func giveBack(_ isThere: Bool = false) {
            let other = lock.withLock { () -> (() -> Void)? in
                if let id {
                    videos.remove(id)
                    if let tip = spares.removeValue(forKey: id) ?? (isThere ? player : nil) { put(.offer([tip]), .sorting) }
                }
                return isPlayer ? players.removeValue(forKey: key) : nil
            }
            if !Task.isCancelled { other?() }
        }
        guard await border.mayPass(q.address), !Task.isCancelled else { return giveBack() }
        // The endless list that YouTube makes up around a video isn't on the page.
        let isMix = q.address.query?.contains("list=RD") == true
        // One more than is shown, to know whether a list goes on.
        let options = ["--flat-playlist", "--playlist-end", "\(Most.videos + 1)"] + (q.isOnlyVideo || isMix ? ["--no-playlist"] : []) + border.options(isRead: q.isRead)
        for attempt in 0..<2 {
            do {
                let reply = try await within(q.isMain ? 120 : 60) { [reader, who = visitor(isForeign: q.isForeign)] in Reply(info: try await reader(q.address, who.aimed(at: q.address), options)) }
                return Task.isCancelled ? giveBack() : take(reply.info, q)
            } catch var problem as EngineRoom.Problem {
                guard !Task.isCancelled else { return giveBack() }
                // "Sign in to confirm you're not a bot" is about whoever asks, and no word against the video.
                if ["not a bot", "robot", "captcha", "rate-limit"].contains(where: problem.text.localizedCaseInsensitiveContains) { problem.isTemporary = true }
                if attempt == 0, q.isMain, !problem.isUnknownPage, let renew, await renew() { continue }
                let isFinal = !problem.isUnknownPage && !problem.isTemporary
                lock.withLock {
                    // The engine knows the site, and says that nobody can have this one.
                    if isFinal { if let find = q.find { finds.lose(find) } else if isPlayer { videos.insert(key) } }
                    if problem.isTemporary { isEngineBusy = true }
                    if !problem.isUnknownPage { if q.isMain, isAtVideoSite { progress.note = progress.note ?? problem.text } else { remark(problem.text) } }
                }
                return isFinal ? () : giveBack(problem.isTemporary)
            } catch { return giveBack(!Task.isCancelled) }
        }
    }

    /// Whether a video isn't in the list yet. If somebody else is being asked about it, that has to be all there is to say
    /// about it. With the lock.
    private func isNews(_ e: Entry, _ q: Question) -> Bool {
        guard let video = e.id else { return true }
        let isNew = videos.insert(video).inserted
        guard let find = finds.place(of: video) else { return isNew || e.hasFormats || !q.isMain && video == ContentFinder.video(at: q.address) }
        // Two players with the same video.
        if !q.isMain { finds.alias(ContentFinder.key(q.address), of: find) }
        return false
    }

    /// The find for a video of which nobody has said yet what qualities it has. With the lock.
    private func rough(_ e: Entry) -> Int? {
        guard let find = e.id.flatMap(finds.place), case .tool(_, "", _, _)? = finds.list[find].choices.first?.source else { return nil }
        return find
    }

    /// Lists what the engine has found on a page.
    private func take(_ info: [String: Any], _ q: Question) {
        var q = q
        // It is that page's word, and not the searched one's.
        q.isForeign = q.isForeign || !isInside(q.address)
        var entries = Self.entries(info)
        let isList = info["entries"] != nil, watched = ContentFinder.video(at: q.address)
        if q.find == nil, Self.goesOn(info) { lock.withLock { sayThereIsMore() } }
        if let watched, isList, let i = entries.firstIndex(where: { $0.id == watched }) {
            entries.insert(entries.remove(at: i), at: 0)
            // Its exact qualities are worth a second question.
            lock.withLock { _ = videos.remove(watched) }
        }
        for e in entries {
            if Task.isCancelled { return }
            if let find = q.find { return improve(find, e, q) }
            let isOwn = e.address != nil && e.address != q.address && e.address.map(ContentFinder.key) != (info["webpage_url"] as? String).flatMap({ Links.url($0) }).map(ContentFinder.key)
            if e.hasFormats, e.isGuess || isList && !isOwn { suggest(e, q); continue }
            guard let address = isList ? e.address : q.address, border.isOpen(address), e.address.map({ border.isOpen($0) }) ?? true else { continue }
            if e.hasFormats {
                if let find = lock.withLock({ rough(e) }) { improve(find, e, q); continue }
                let offer = MediaInspector.offer(e.info, page: address)
                if offer.choices.isEmpty { lock.withLock { remark(offer.problem) } } else { list(e, offer.choices, address, q, isOnly: !isList) }
            } else if e.isList { lock.withLock { if isNews(e, q) { put(.ask(Question(address: address, page: q.page, isForeign: q.isForeign)), .asking, 1) } } }
            else if e.isGuess { consider(Tip(url: Self.plain(address), way: .media, text: e.title, page: q.page, picture: e.picture, isForeign: q.isForeign)) }
            else {
                let id = list(e, MediaInspector.standardChoices(for: address, seconds: e.seconds, soundOnly: e.isMusic), address, q)
                // A few can be asked about one by one. For the rest of a long list, that would take minutes.
                if let id, entries.count <= 6 || e.id != nil && e.id == watched || e.title == nil { lock.withLock { put(.ask(Question(address: address, page: q.page, isOnlyVideo: true, find: id, isForeign: q.isForeign)), .asking, 1) } }
            }
        }
    }

    /// A link to a video on a site that the engine knows. It says what it is, so there is no need to ask about it.
    func offer(_ tip: Tip) {
        guard border.isOpen(tip.url), let id = ContentFinder.video(at: tip.url), lock.withLock({
            if videos.insert(id).inserted { return true }
            spares[id] = spares[id] ?? tip
            return false
        }) else { return }
        let video = id.split(separator: ":", maxSplits: 1).map(String.init)
        let e = Entry(info: ["ie_key": video.first as Any, "id": video.last as Any, "title": name(for: tip) as Any, "thumbnail": tip.picture?.absoluteString as Any]), q = Question(address: tip.url, page: tip.page, isForeign: tip.isForeign)
        // A link says what it leads to. A player doesn't, so it needs a title, and before anybody asks about those that may have
        // nothing to play.
        if let find = list(e, MediaInspector.standardChoices(for: tip.url, seconds: e.seconds, soundOnly: e.isMusic), tip.url, q, named: video.joined(separator: " ")), tip.way != .link || e.title == nil { lock.withLock { put(.ask(Question(address: tip.url, page: tip.page, isOnlyVideo: true, find: find, isForeign: tip.isForeign)), .asking, 1) } }
    }

    /// A video as yt-dlp describes it, briefly in a list or with everything about it.
    private struct Entry {
        var info: [String: Any]
        private func text(_ key: String) -> String? { (info[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        private var site: String { text("ie_key") ?? text("extractor_key") ?? "" }
        var hasFormats: Bool { (info["formats"] as? [Any])?.isEmpty == false }
        /// "youtube:dQw4w9WgXcQ". Of the players on a page, the engine often only says where they are.
        var id: String? { isGuess || site.isEmpty ? nil : text("id").map { site.lowercased() + ":" + $0 } ?? address.flatMap(ContentFinder.video) }
        /// Not from a site that it knows, but from looking around on the page, as this search does too.
        var isGuess: Bool { ["", "Generic", "HTML5MediaEmbed"].contains(site) }
        /// Leads to more than one video.
        var isList: Bool { ["Tab", "Playlist", "Album", "Channel", "User", "Show", "Series", "Set", "Season", "Artist", "Collection"].contains { site.hasSuffix($0) } }
        var isMusic: Bool { ["Soundcloud", "Bandcamp", "Mixcloud", "Audio", "Podcast", "Music", "Radio", "Audiomack", "Spreaker", "Simplecast", "Libsyn"].contains { site.contains($0) } }
        var address: URL? { (hasFormats ? text("webpage_url") : text("url") ?? text("webpage_url")).flatMap { Links.url($0) } }
        var title: String? { text("title").map(FileNaming.visible) }
        var seconds: Double? { (info["duration"] as? NSNumber)?.doubleValue }
        /// Large enough to look good in a list, and no larger.
        var picture: URL? {
            let all = (info["thumbnails"] as? [[String: Any]] ?? []).map { (url: $0["url"] as? String, width: ($0["width"] as? NSNumber)?.doubleValue ?? 0) }
            return ((all.filter { $0.width >= 300 }.min { $0.width < $1.width })?.url ?? text("thumbnail") ?? all.last?.url).flatMap { Links.url($0) }
        }
        var formats: [[String: Any]] { info["formats"] as? [[String: Any]] ?? [] }
        /// Each of its files with all the addresses it can be known by: its own, and the overview that it is in.
        var files: [[String]] {
            formats.filter { PageFormat($0, duration: seconds) != nil }.prefix(500).map { f in [f["url"], f["manifest_url"]].compactMap { ($0 as? String).flatMap { Links.url($0) }.map(ContentFinder.key) } }.filter { !$0.isEmpty }
        }
    }

    /// Channels come as lists of lists. Videos that are no longer there come as nothing.
    private static func entries(_ info: [String: Any], _ depth: Int = 0) -> [Entry] {
        guard let entries = info["entries"] as? [Any] else { return [Entry(info: info)] }
        return depth > 3 ? [] : entries.compactMap { $0 as? [String: Any] }.flatMap { Self.entries($0, depth + 1) }
    }

    /// Whether one of its lists is longer than what is shown. Videos that are no longer there count, as they have taken the place of others.
    private static func goesOn(_ info: [String: Any], _ depth: Int = 0) -> Bool {
        guard depth <= 3, let entries = info["entries"] as? [Any] else { return false }
        return entries.count > Most.videos || entries.contains { ($0 as? [String: Any]).map { goesOn($0, depth + 1) } ?? false }
    }

    /// Without what yt-dlp has attached to it for itself.
    private static func plain(_ address: URL) -> URL { address.absoluteString.range(of: "#__youtubedl_smuggle").flatMap { URL(string: String(address.absoluteString[..<$0.lowerBound])) } ?? address }

    /// - Parameter named: what to call it without a title.
    @discardableResult
    private func list(_ e: Entry, _ choices: [MediaChoice], _ address: URL, _ q: Question, isOnly: Bool = false, named: String? = nil) -> Int? {
        let own = e.hasFormats ? e.address.map(Self.plain) ?? address : Self.plain(address)
        // The page's title belongs to the page's own video, not to one that it has a link to.
        let title = e.title ?? (named == nil ? lock.withLock { self.title } : nil), ext = choices.first?.ext ?? "mp4"
        let find = Found(id: 0, kind: choices.allSatisfy { $0.id == "audio" || $0.ext == "m4a" || $0.ext == "mp3" } ? .audio : .video, name: ContentFinder.file(title ?? named ?? own.host ?? "Video", ext), title: title, needsTitle: named != nil || e.title == nil, url: own, page: q.page,
                         size: choices.first?.size, detail: e.seconds.flatMap(MediaInspector.clock), picture: e.picture.flatMap { border.isOpen($0) ? $0 : nil }, choices: choices, request: visitor(isForeign: q.isForeign).aimed(at: own, from: q.page))
        var note = Finds.Note(tip: Tip(url: own, way: .media, page: q.page, isForeign: q.isForeign), origin: .engine, files: e.files, isOnly: isOnly)
        note.isAsked = true
        return lock.withLock {
            // If there is an answer about this very player, it says more.
            let key = ContentFinder.key(own), asked = ContentFinder.key(q.address)
            if key != asked, players[key] != nil { players[key] = { [self] in list(e, choices, address, q, isOnly: isOnly, named: named) }; return nil }
            guard !videos.contains(key), isNews(e, q) else { return nil }
            guard !finds.isFull, spend("videos", Most.videos) else { sayThereIsMore(); return nil }
            guard let id = finds.add(find, note) else { return nil }
            if let video = e.id { finds.alias(video, of: id) }
            if !q.isMain { finds.alias(asked, of: id) }
            return id
        }
    }

    /// Exact qualities for something that is in the list with the usual ones.
    private func improve(_ id: Int, _ e: Entry, _ q: Question) {
        let offer = MediaInspector.offer(e.info, page: q.address)
        lock.withLock {
            guard !offer.choices.isEmpty else { finds.lose(id); return remark(offer.problem) }
            // Only now is it clear which video this is. It can be in the list under another address.
            if let video = e.id {
                if let other = finds.place(of: video), other != id, !finds.notes[other].isMissing { return finds.join(id, to: other) }
                videos.insert(video)
                finds.alias(video, of: id)
            }
            finds.change(id) {
                $0.choices = offer.choices
                $0.size = offer.choices[0].size
                $0.detail = e.seconds.flatMap(MediaInspector.clock) ?? $0.detail
                $0.picture = $0.picture ?? e.picture.flatMap { border.isOpen($0) ? $0 : nil }
                if let title = e.title { $0.title = title; $0.needsTitle = false }
            }
            if let title = e.title { finds.rename(id, ContentFinder.file(title, offer.choices[0].ext)) }
            finds.regain(id)
        }
    }

    /// Plain files and streams that the engine has come across. Downpour gets those by itself, which is quicker.
    private func suggest(_ e: Entry, _ q: Question) {
        func address(_ value: Any?) -> URL? { (value as? String).flatMap { Links.url($0) } }
        let streams = Set(e.formats.compactMap { f -> URL? in
            let how = f["protocol"] as? String ?? ""
            return how.contains("m3u8") || how.contains("dash") ? address(f["manifest_url"]) ?? (how.contains("m3u8") ? address(f["url"]) : nil) : nil
        })
        for url in streams { consider(Tip(url: url, way: .stream, text: e.title, page: q.page, picture: e.picture, seconds: e.seconds, isForeign: q.isForeign)) }
        // The last is the best. But it may be a picture that has its sound somewhere else, and here, nobody would put the two together.
        let best = e.formats.last { $0["vcodec"] as? String != "none" && $0["acodec"] as? String != "none" } ?? e.formats.last
        if streams.isEmpty, let url = best.flatMap({ address($0["url"]) }) { consider(Tip(url: url, way: .media, text: e.title, page: q.page, picture: e.picture, seconds: e.seconds, isForeign: q.isForeign)) }
    }
}
