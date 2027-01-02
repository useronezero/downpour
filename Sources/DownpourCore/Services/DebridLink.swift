import Foundation

/// Nearly all of its links are ready at once, and so are the files of a torrent, one after the other, without any further question.
/// It never says that a torrent has failed, and whoever asks too much is shut out for an hour. https://debrid-link.com/api_doc/v2
struct DebridLink: LinkService {
    let id = ServiceID.debridLink
    private let line: ServiceLine
    /// Seconds between two questions about the same thing. It names no number, only the punishment.
    var pace = 10.0
    init(_ line: ServiceLine) { self.line = line }

    func account() async throws -> ServiceAccount {
        let a = try await ask("GET", "/account/infos")
        // The key works then, but no download does.
        if a["serverDetected"].flag == true { throw ServiceProblem(.place) }
        // 0 is free, 1 is paid for, and 2 is for life.
        let type = a["accountType"].whole, left = a["premiumLeft"].number
        guard let isPremium = type.map({ $0 > 0 }) ?? left.map({ $0 > 0 }) else { throw ServiceProblem(.later) }
        return ServiceAccount(name: a["username"].text ?? a["email"].text, isPremium: isPremium, until: left.flatMap { type != 2 && (1...1e10).contains($0) ? Date(timeIntervalSinceNow: $0.rounded()) : nil })
    }

    func hosts() async throws -> [ServiceHost] {
        let hosts = try await ask("GET", "/downloader/hosts", signsIn: false).list.compactMap { h -> ServiceHost? in
            let domains = HostPatterns.domains(h["domains"].list.compactMap(\.text))
            guard !domains.isEmpty, ["host", nil].contains(h["type"].text) else { return nil }
            return ServiceHost(name: h["name"].text ?? domains[0], domains: domains, patterns: HostPatterns.patterns(h["regexs"].list.compactMap(\.text)), isUp: h["status"].number.map { $0 >= 1 } ?? true)
        }
        guard !hosts.isEmpty else { throw ServiceProblem(.later) }
        return hosts
    }

    // MARK: Links

    func open(_ link: URL, password: String?) async throws -> ServiceAnswer { try await add(ServiceTicket(["url": link.absoluteString, "password": password])) }

    private func add(_ ticket: ServiceTicket) async throws -> ServiceAnswer {
        guard let link = ticket["url"] else { throw ServiceProblem(.gone) }
        var question = ["url": link]
        question["password"] = ticket["password"]
        // A folder comes as a list, and a single file as it is.
        return try answer(await ask("POST", "/downloader/add", .json(question)).list, ticket)
    }
    private func answer(_ all: [Loose], _ ticket: ServiceTicket) throws -> ServiceAnswer {
        let items = all.filter { $0["id"].isThere || $0["downloadUrl"].isThere }, files = items.map { file($0, ticket) }
        guard !items.isEmpty else { throw ServiceProblem(.gone) }
        if !items.contains(where: { $0["isProcessing"].flag == true }), files.contains(where: { $0.address != nil }) { return .ready(ticket: ticket.text, files) }
        var ticket = ticket
        ticket["ids"] = items.compactMap { $0["id"].text }.joined(separator: ",")
        return .working(ticket: ticket.text, .init(stage: .finishing, name: items.count == 1 ? items[0]["name"].name : nil, size: items.count == 1 ? items[0]["size"].size : nil, pause: pace))
    }
    private func file(_ item: Loose, _ ticket: ServiceTicket) -> RemoteFile {
        // In a folder, each file has a link of its own. The size can be an estimate, but what the file's server says counts anyway.
        let link = item["url"].text ?? ticket["url"], address = line.address(item["downloadUrl"].text), size = item["size"].size
        let name = address.map { FileNaming.name(disposition: item["name"].text, url: $0, mime: nil) } ?? RemoteFile.path(item["name"].text) ?? "download"
        return RemoteFile(id: item["id"].text ?? link ?? name, path: name, size: size, ticket: ServiceTicket(["url": link, "password": ticket["password"]]).text,
                          address: address.map { DirectAddress(url: $0, name: name, size: size, connections: item["chunk"].size.map { Int($0.clamped(to: 1...64)) }) })
    }

    func look(atLink ticket: String) async throws -> ServiceAnswer {
        let t = ServiceTicket(ticket)
        guard let ids = t["ids"]?.split(separator: ","), !ids.isEmpty else { throw ServiceProblem(.gone) }
        // Of a large folder it only shows the first hundred, unless it is asked for the others as well.
        var all: [Loose] = []
        for n in stride(from: 0, to: ids.count, by: 100) { all += try await ask("GET", "/downloader/list", query: ["ids": ids[n..<min(n + 100, ids.count)].joined(separator: ",")]).list }
        return try answer(all, t)
    }

    func address(of file: RemoteFile) async throws -> DirectAddress {
        let ticket = ServiceTicket(file.ticket)
        if let torrent = ticket["torrent"] {
            guard let all = try await self.torrent(torrent), let found = self.files(in: all["files"], file.ticket).first(where: { $0.id == file.id }) else { throw ServiceProblem(.gone) }
            guard let address = found.address else { throw ServiceProblem(.later, pause: pace) }
            return address
        }
        // An address that still works costs nothing. A new one counts, so that is only for when it has expired.
        let old = try await known(file.id)
        if let old, old["expired"].flag != true, old["isProcessing"].flag != true, let address = self.file(old, ticket).address { return address }
        let files = try await wait(for: add(ticket)) { try await look(atLink: $0) }
        // It must not be another one from the same folder.
        guard let address = (files.count == 1 ? files[0] : files.first { $0.path == file.path && $0.size == file.size })?.address else { throw ServiceProblem(.later) }
        return address
    }
    private func known(_ number: String) async throws -> Loose? {
        guard ServiceTicket(["id": number]).number("id") != nil else { return nil }
        return try await unlessGone { try await ask("GET", "/downloader/list", query: ["ids": number]) }?.list.first { $0["id"].text == number }
    }

    // MARK: Torrents

    func add(_ torrent: TorrentSource) async throws -> String {
        // It begins at once with all files. Downpour picks what it wants of them, because each can be fetched by itself.
        var ticket = ServiceTicket.new
        let t: Loose = switch torrent {
        case .magnet(let url): try await ask("POST", "/seedbox/add", .json(["url": url.absoluteString]))
        case .file(let data, let name): try await ask("POST", "/seedbox/add", .parts([.init(name: "file", value: data, file: name, type: "application/x-bittorrent")]))
        }
        guard let number = t.list.first?["id"].text else { throw ServiceProblem(.later) }
        (ticket["torrent"], ticket["name"]) = (number, t.list.first?["name"].title)
        return ticket.text
    }

    func remove(_ ticket: String) async throws {
        let ticket = ServiceTicket(ticket)
        guard let number = ticket.number("torrent"), let t = try await torrent(number), isOurs(ticket, since: t["created"].date) else { return }
        _ = try await unlessGone { try await ask("DELETE", "/seedbox/\(number)/remove") }
    }

    /// There is a short answer for asking often, which has neither names nor addresses. The long one is for the end.
    func look(atTorrent ticket: String) async throws -> ServiceAnswer {
        var t = ServiceTicket(ticket)
        guard let number = t["torrent"] else { throw ServiceProblem(.gone) }
        if t["name"] != nil {
            let short = try await ask("GET", "/seedbox/activity", query: ["ids": number]), state = short[number].isThere ? short[number] : short.list.first { $0["id"].text == number } ?? Loose(nil)
            if state.isThere, !isDone(state), state["wait"].flag != true { return .working(ticket: ticket, work(state, t["name"])) }
        }
        guard let all = try await torrent(number) else { return try missing(t, .init(stage: .looking, name: t["name"], pause: pace)) }
        t = t.found
        t["name"] = all["name"].title ?? t["name"]
        let files = RemoteFile.inFolder(t["name"], self.files(in: all["files"], ServiceTicket(["torrent": number, "added": t["added"]]).text))
        // Only if somebody has added it with the wish to choose first.
        if all["wait"].flag == true, !files.isEmpty { return .choice(ticket: t.text, files) }
        if isDone(all) {
            let ready = files.filter { $0.address != nil }
            // One that stays at 0 isn't missing.
            if !ready.isEmpty { return .ready(ticket: t.text, ready, of: ready.count == files.count || shares(all["files"]).contains(0) ? [] : files) }
            guard let later = patience(t.text, has: 0) else { throw noFiles }
            return .working(ticket: later, work(all, t["name"]))
        }
        return .working(ticket: t.text, work(all, t["name"]))
    }

    /// What counts are the files. A finished torrent can have some that nobody wanted, and those stay at 0.
    private func isDone(_ state: Loose) -> Bool {
        let shares = self.shares(state["files"]), isFinished = [8, 100].contains(state["status"].whole) || (state["downloadPercent"].number ?? 0) >= 100
        return !shares.isEmpty && shares.allSatisfy { $0 >= 100 } || isFinished && !shares.contains { $0 > 0 && $0 < 100 }
    }
    /// In the short answer, the files are nothing but numbers.
    private func shares(_ files: Loose, depth: Int = 0) -> [Double] {
        files.list.flatMap { f in f["files"].isThere && depth < 60 ? shares(f["files"], depth: depth + 1) : [f["downloadPercent"].number ?? f.number].compactMap { $0 } }
    }
    private func work(_ state: Loose, _ name: String?) -> ServiceAnswer.Work {
        var work = ServiceAnswer.Work(stage: .fetching, share: state["downloadPercent"].share(of: 100), bytesPerSecond: state["downloadSpeed"].speed, name: name, size: state["totalSize"].size ?? state["size"].size, pause: pace)
        if isDone(state) { (work.stage, work.share) = (.finishing, nil) } else {
            switch state["status"].whole {
            case 0, 1: work.stage = .queued
            case 2: work.stage = .looking
            default: if work.bytesPerSecond == 0, state["peersConnected"].number == 0 { work.stage = .stalled }
            }
        }
        return work
    }

    /// Everything about a torrent. Asked for by its number, it lists each file even if there are many, and as a tree they keep their folders.
    private func torrent(_ number: String) async throws -> Loose? {
        func ask(_ query: [String: String]) async throws -> Loose? {
            try await unlessGone { try await self.ask("GET", "/seedbox/list", query: query.merging(["ids": number]) { a, _ in a }) }?.list.first { $0["id"].text == number }
        }
        let tree = try await ask(["structureType": "tree"])
        guard let tree, !tree["files"].list.isEmpty, files(in: tree["files"], "").isEmpty else { return tree }
        return try await ask([:])
    }
    private func files(in tree: Loose, _ ticket: String, below folder: String = "", depth: Int = 0) -> [RemoteFile] {
        guard depth < 60 else { return [] }
        return tree.list.flatMap { entry -> [RemoteFile] in
            let path = folder + "/" + (entry["name"].text ?? "")
            if entry["files"].isThere { return files(in: entry["files"], ticket, below: path, depth: depth + 1) }
            guard let number = entry["id"].text else { return [] }
            // It can be fetched as soon as it is complete, even if others aren't.
            let isComplete = (entry["downloadPercent"].number ?? 100) >= 100
            return [RemoteFile(id: number, path: RemoteFile.path(path) ?? "File", size: entry["size"].size, ticket: ticket, address: isComplete ? line.address(entry["downloadUrl"].text).map { DirectAddress(url: $0, size: entry["size"].size) } : nil)]
        }
    }

    /// Only for a torrent that waits for it. It wants to know which files to leave out.
    func choose(_ files: [String], of ticket: String) async throws {
        guard let number = ServiceTicket(ticket).number("torrent"), let all = try await torrent(number), all["wait"].flag == true else { return }
        let others = files.isEmpty ? [] : self.files(in: all["files"], ticket).map(\.id).filter { !files.contains($0) }
        _ = try await ask("POST", "/seedbox/\(number)/config", .json(["files-unwanted": others]))
    }

    // MARK: Its language

    private func ask(_ method: String, _ path: String, query: [String: String] = [:], _ body: ServiceLine.Body = .none, signsIn: Bool = true) async throws -> Loose {
        let reply = try await line.ask(method, path, query: query, body, signsIn: signsIn), answer = Loose(json: reply.data)
        if (200..<300).contains(reply.status), answer["success"].flag == true { return answer["value"] }
        let code = answer["error"].text, kind = code.map { Self.kinds[$0] ?? (reply.status == 429 ? .tooFast : .later) }
        // There is nothing wrong with the key then.
        let said = answer["error_description"].text ?? (code == "unverifiedEmail" ? "Your email address isn’t confirmed there yet." : nil)
        throw line.problem(kind, said, reply, patience: 3600)
    }
    private static let kinds = ServiceProblem.Kind.table([
        .key: ["badToken", "expired_token", "access_denied", "unverifiedEmail", "accountLocked"], .premium: ["notFreeHost", "freeServerOverload"], .unsupported: ["hostNotValid", "badFileUrl", "badArguments", "unknowR"],
        .hostDown: ["maintenanceHost", "noServerHost", "disabledHost"], .gone: ["fileNotFound", "badId", "notAddTorrent", "torrentTooBig", "badTorrentFile"], .hostLimit: ["maxLinkHost", "maxDataHost"],
        .limit: ["maxLink", "maxData", "maxTorrent"], .tooFast: ["floodDetected"], .tooMany: ["maxTransfer", "maxSimultaneousFilesHost"], .later: ["fileNotAvailable", "notDebrid", "internalError", "captchaRequired", "maxAttempts"],
        .password: ["badFilePassword"], .blocked: ["infringingFile"], .place: ["serverDetected", "serverNotAllowed", "disabledServerHost"],
    ])
}
