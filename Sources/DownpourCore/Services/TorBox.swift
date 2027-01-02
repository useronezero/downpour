import Foundation

/// It opens nothing, it fetches: a file has to arrive there completely before anybody can have it, from a link as well as from a
/// torrent. Unless somebody else has wanted it before. https://api-docs.torbox.app
struct TorBox: LinkService {
    let id = ServiceID.torBox
    private let line: ServiceLine
    init(_ line: ServiceLine) { self.line = line }

    /// Links and torrents go the same way under different names. One and the same number has a new one in nearly every call.
    private enum Kind: String, CaseIterable {
        case web, torrent
        var place: String { self == .web ? "/webdl" : "/torrents" }
        var numberWhenAdded: String { self == .web ? "webdownload_id" : "torrent_id" }
        var numberInQuestions: String { self == .web ? "web_id" : "torrent_id" }
        var queue: String { self == .web ? "webdl" : "torrent" }
        /// It has news about a link every 5 seconds. For torrents, it only asks not to do this too often.
        var pace: Double { self == .web ? 5 : 10 }
    }

    func account() async throws -> ServiceAccount {
        do {
            let user = try await ask("GET", "/user/me"), until = user["premium_expires_at"].date
            guard let isPremium = user["plan"].number.map({ $0 > 0 }) ?? until.map({ $0 > Date() }) else { throw ServiceProblem(.later) }
            return ServiceAccount(name: user["email"].text, isPremium: isPremium, until: until)
        } catch let problem as ServiceProblem where problem.kind == .premium { return ServiceAccount(name: nil, isPremium: false, until: nil) }
    }

    /// The patterns only look at the domain. Video sites are left out, because Downpour knows its way around those without help.
    func hosts() async throws -> [ServiceHost] {
        let hosts = try await ask("GET", "/webdl/hosters", signsIn: false).list.compactMap { h -> ServiceHost? in
            let domains = HostPatterns.domains(h["domains"].list.compactMap(\.text))
            guard !domains.isEmpty, h["type"].text != "stream" else { return nil }
            return ServiceHost(name: h["name"].text ?? domains[0], domains: domains, patterns: HostPatterns.patterns(h["regex"].list.compactMap(\.text)), isUp: h["status"].flag ?? true)
        }
        guard !hosts.isEmpty else { throw ServiceProblem(.later) }
        return hosts
    }

    // MARK: Links and torrents

    func open(_ link: URL, password: String?) async throws -> ServiceAnswer {
        var form = ["link": link.absoluteString, "details": "true"]
        form["password"] = password
        let a = try await ask("POST", "/webdl/createwebdownload", .form(form)), ticket = try ticket(a, .web)
        if a["details"].isThere { return try answer(a["details"], ticket, .web) }
        return .working(ticket: ticket.text, .init(stage: ticket["queued"] == nil ? .fetching : .queued, name: a["name"].name, pause: ticket["queued"] == nil ? 2 : 60))
    }

    func add(_ torrent: TorrentSource) async throws -> String {
        let part: ServiceLine.Part = switch torrent {
        case .magnet(let url): .init(name: "magnet", value: Data(url.absoluteString.utf8))
        case .file(let data, let name): .init(name: "file", value: data, file: name, type: "application/x-bittorrent")
        }
        // One that goes on seeding would keep one of the few places. And a hundred files would come as one ZIP, which is slow.
        let wishes = ["seed": "3", "allow_zip": "false"].map { ServiceLine.Part(name: $0, value: Data($1.utf8)) }, new = ServiceTicket.new
        var ticket: ServiceTicket
        do { ticket = try self.ticket(await ask("POST", "/torrents/createtorrent", .parts([part] + wishes)), .torrent) } catch let problem as ServiceProblem where [.later, .tooMany].contains(problem.kind) {
            // It also refuses what is in one of its two lists already. That isn't ours to remove.
            guard let same = try await existing(torrent.hash) else { throw problem }
            return same.text
        }
        ticket["added"] = new["added"]
        return ticket.text
    }
    private func existing(_ hash: String?) async throws -> ServiceTicket? {
        let ticket = ServiceTicket(["hash": hash])
        guard hash != nil else { return nil }
        if let number = try await started(ticket, .torrent)?["id"].text { return ServiceTicket([Kind.torrent.rawValue: number]) }
        let queue = try await unlessGone { try await ask("GET", "/queued/getqueued", query: ["type": Kind.torrent.queue, "bypass_cache": "true"]) }?.list ?? []
        return queue.first { $0["hash"].text?.lowercased() == hash }.flatMap { q in q["id"].text.map { ServiceTicket(["queued": $0, "hash": hash, "name": q["name"].title]) } }
    }

    /// If all places are taken, it goes into a queue, under a number that is only good for that.
    private func ticket(_ a: Loose, _ kind: Kind) throws -> ServiceTicket {
        // Now and then, the answer is a list with one in it, where the number has yet another name.
        let a = a.list.first ?? a
        if let number = a[kind.numberWhenAdded].text ?? a["id"].text { return ServiceTicket([kind.rawValue: number]) }
        guard let number = a["queued_id"].text else { throw ServiceProblem(.later) }
        return ServiceTicket(["queued": number, "hash": a["hash"].text?.lowercased(), "name": a["name"].title])
    }

    /// Its call for this can also remove everything that the user has, and it takes one wrong word for that.
    func remove(_ ticket: String) async throws {
        let ticket = ServiceTicket(ticket)
        if let number = ticket.number("queued").flatMap(Int64.init), let item = try await queued(ticket, .torrent) {
            guard isOurs(ticket, since: item["created_at"].date) else { return }
            _ = try await unlessGone { try await ask("POST", "/queued/controlqueued", .json(["operation": "delete", "queued_id": number])) }
            return
        }
        guard let item = try await (ticket["torrent"] == nil ? started(ticket, .torrent) : unlessGone { try await item(ticket, .torrent) }), let number = item["id"].whole, isOurs(ticket, since: item["created_at"].date) else { return }
        _ = try await unlessGone { try await ask("POST", "/torrents/controltorrent", .json(["operation": "delete", "torrent_id": number])) }
    }

    func look(atLink ticket: String) async throws -> ServiceAnswer { try await look(ServiceTicket(ticket), .web) }
    func look(atTorrent ticket: String) async throws -> ServiceAnswer { try await look(ServiceTicket(ticket), .torrent) }

    private func look(_ ticket: ServiceTicket, _ kind: Kind) async throws -> ServiceAnswer {
        if ticket[kind.rawValue] != nil { return try answer(await item(ticket, kind), ticket, kind) }
        guard ticket["queued"] != nil else { throw ServiceProblem(.gone) }
        var waiting = ServiceAnswer.Work(stage: .queued, name: ticket["name"], pause: 60)
        if try await queued(ticket, kind) != nil {
            // It only looks at the queue every three hours. Whoever asks for one of them gets it at once, as soon as there is a place for it.
            if let number = ticket.number("queued").flatMap(Int64.init), (try? await ask("POST", "/queued/controlqueued", .json(["operation": "start", "queued_id": number]))) != nil { waiting.pause = 5 }
            return .working(ticket: ticket.found.text, waiting)
        }
        guard let item = try await started(ticket, kind), let number = item["id"].text else { return try missing(ticket, waiting) }
        return try answer(item, ServiceTicket([kind.rawValue: number, "added": ticket["added"]]), kind)
    }
    private func item(_ ticket: ServiceTicket, _ kind: Kind) async throws -> Loose {
        guard let number = ticket.number(kind.rawValue) else { throw ServiceProblem(.gone) }
        // Without the last part, the answer can be ten minutes old.
        let all = try await ask("GET", kind.place + "/myitem", query: ["id": number, "bypass_cache": "true"]).list
        guard let item = all.first(where: { $0["id"].text == number }) ?? (all.count == 1 && !all[0]["id"].isThere ? all[0] : nil) else { throw ServiceProblem(.gone) }
        return item
    }
    private func queued(_ ticket: ServiceTicket, _ kind: Kind) async throws -> Loose? {
        guard let number = ticket.number("queued") else { return nil }
        return try await unlessGone { try await ask("GET", "/queued/getqueued", query: ["id": number, "type": kind.queue, "bypass_cache": "true"]) }?.list.first { $0["id"].text == number }
    }
    /// What leaves the queue gets another number. Only its checksum stays the same.
    private func started(_ ticket: ServiceTicket, _ kind: Kind) async throws -> Loose? {
        guard let hash = ticket["hash"] else { return nil }
        return try await unlessGone { try await ask("GET", kind.place + "/mylist", query: ["bypass_cache": "true"]) }?.list.first { ([$0["hash"]] + $0["alternative_hashes"].list).contains { $0.text?.lowercased() == hash } }
    }

    private func answer(_ item: Loose, _ ticket: ServiceTicket, _ kind: Kind) throws -> ServiceAnswer {
        let state = item["download_state"].text?.lowercased() ?? "", share = item["progress"].number.map { ($0 > 1 ? $0 / 100 : $0).within(0...1) }
        // Neither of the two is enough by itself: at first, the files still have to be stored.
        let isThere = item["download_finished"].flag == true && item["download_present"].flag == true
        if isThere {
            let files = item["files"].list.compactMap { f in
                f["id"].text.map { RemoteFile(id: $0, path: RemoteFile.path(f["name"].text) ?? RemoteFile.path(f["short_name"].text) ?? "File \($0)", size: f["size"].size, ticket: ticket.text) }
            }
            if !files.isEmpty { return .ready(ticket: ticket.text, kind == .web ? files : RemoteFile.inFolder(item["name"].title, files, isTold: true)) }
        }
        // Besides its own words, it uses those of qBittorrent, where the last two mean that nothing goes on any more.
        if state.hasPrefix("failed") || state.hasPrefix("error") || ["incomplete", "expired", "missing", "reported missing", "missingfiles"].contains(state) { throw failure(item["error"].text, kind) }

        var work = ServiceAnswer.Work(stage: .fetching, share: share, bytesPerSecond: item["download_speed"].speed, name: item["name"].title, size: item["size"].size, pause: kind.pace)
        let last = ["processing", "completed", "cached", "unpacking", "decrypting", "validating", "transcoding"]
        if item["download_finished"].flag == true || last.contains(state) || state.hasPrefix("uploading") { (work.stage, work.share) = (.finishing, nil) }
        else if state.hasSuffix("metadl") || state.hasPrefix("checking") { (work.stage, work.share) = (.looking, nil) }
        else if state.hasPrefix("paused") || state.hasPrefix("queued") { work.stage = .queued }
        else if state.hasPrefix("stalled") { work.stage = .stalled }
        else if kind == .web, share == 0 { work.share = nil } // Many hosts never say how far it is.
        guard let later = isThere ? patience(ticket.text, has: 0) : ticket.text else { throw noFiles }
        return .working(ticket: later, work)
    }

    /// Why it hasn't got something is only there in words. If those don't say that a file is gone, somebody else may still get it.
    private func failure(_ reason: String?, _ kind: Kind) -> ServiceProblem {
        let said = reason?.lowercased() ?? ""
        let why: ServiceProblem.Kind = said.contains("password") ? .password : kind == .torrent || ["not found", "404", "offline", "deleted", "removed", "does not exist"].contains(where: said.contains) ? .gone : .hostDown
        return ServiceProblem(why, line.words(reason))
    }

    /// It always fetches everything.
    func choose(_ files: [String], of ticket: String) async throws {}

    /// An address is good for three hours, and only to begin with. It gives out no more than about a hundred of them in a few minutes, so
    /// this isn't for asking ahead.
    func address(of file: RemoteFile) async throws -> DirectAddress {
        let ticket = ServiceTicket(file.ticket)
        guard let kind = Kind.allCases.first(where: { ticket[$0.rawValue] != nil }), let number = ticket.number(kind.rawValue) else { throw ServiceProblem(.gone) }
        // The only question that has the key in its address. That address must not turn up anywhere.
        let reply = try await line.ask("GET", kind.place + "/requestdl", query: ["token": line.key, kind.numberInQuestions: number, "file_id": file.id], signsIn: false)
        // It can also lead to the file instead of saying where it is.
        let raw = (300..<400).contains(reply.status) ? reply.headers["location"] : try data(of: reply).list.first?.text
        guard let url = line.address(raw) ?? secret(raw) else { throw ServiceProblem(.later) }
        // More than that at once, and it refuses.
        return DirectAddress(url: url, size: file.size, connections: 4, isSecret: raw.flatMap { URLComponents(string: $0)?.queryItems }?.contains { $0.name == "token" } == true ? true : nil)
    }
    /// An address with the key in it, "https://nexus-12.wnam.tb-cdn.io/dld/…?token=…". Its servers give nothing out without that. As they get
    /// new names now and then, this only makes sure that nobody on the way there can read it, and that it isn't anywhere else.
    private func secret(_ raw: String?) -> URL? {
        guard let raw, var parts = URLComponents(string: raw), parts.scheme?.lowercased() == line.base.scheme, !parts.path.hasSuffix("/requestdl"), let all = parts.queryItems, all.contains(where: { $0.name == "token" }) else { return nil }
        parts.queryItems = all.filter { $0.name != "token" }
        return line.address(parts.string) == nil ? nil : URL(string: raw)
    }

    // MARK: Its language

    private func ask(_ method: String, _ path: String, query: [String: String] = [:], _ body: ServiceLine.Body = .none, signsIn: Bool = true) async throws -> Loose { try data(of: await line.ask(method, path, query: query, body, signsIn: signsIn)) }

    /// "success" can be true although there is nothing, so the status and "error" count as well.
    private func data(of reply: ServiceLine.Reply) throws -> Loose {
        let answer = Loose(json: reply.data), code = answer["error"].text
        if (200..<300).contains(reply.status), code == nil, answer["success"].flag ?? answer["data"].isThere { return answer["data"] }

        let said = answer["detail"].text
        // Behind the same status are too many requests, too many downloads and too much for today.
        var problem = line.problem(code.map { Self.kinds[$0] ?? .later }, said, reply, patience: said?.contains("hour") == true ? 600 : 60)
        if let until = answer["data"]["cooldown_until"].date { problem.pause = until.timeIntervalSince(answer["data"]["current_time"].date ?? Date()).within(2...30 * 86_400) }
        if problem.pause == nil, said?.contains("10 minutes") == true { problem.pause = 600 }
        throw problem
    }
    private static let kinds = ServiceProblem.Kind.table([
        .key: ["NO_AUTH", "BAD_TOKEN", "AUTH_ERROR"], .premium: ["PLAN_RESTRICTED_FEATURE", "UPGRADE_REQUIRED"],
        .unsupported: ["DOWNLOAD_TOO_LARGE", "UNSUPPORTED_SITE", "URL_NOT_ALLOWED", "INVALID_LINK", "BOZO_TORRENT", "BOZO_FILE", "TOO_MUCH_DATA", "INVALID_OPTION", "VALIDATION_ERROR", "MISSING_REQUIRED_OPTION", "TOO_MANY_OPTIONS", "MISSING_DATA", "BAD_REQUEST", "ENDPOINT_NOT_FOUND", "METHOD_NOT_ALLOWED", "DEPRECATED"],
        .hostDown: ["TEMPORARILY_DISABLED"], .gone: ["LINK_OFFLINE", "DOWNLOAD_NOT_CACHED", "ITEM_NOT_FOUND", "NOT_OWNER"], .hostLimit: ["DOWNLOAD_LIMIT_REACHED"],
        .limit: ["DAILY_BANDWIDTH_LIMIT_EXCEEDED", "MONTHLY_LIMIT", "COOLDOWN_LIMIT"], .tooFast: ["RATE_LIMIT_EXCEEDED"], .tooMany: ["ACTIVE_LIMIT", "DIFF_ISSUE"], .blocked: ["ITEM_NOT_ALLOWED"],
        .later: ["AUTH_UNAVAILABLE", "DUPLICATE_ITEM", "DOWNLOAD_METADATA_ERROR", "DOWNLOAD_SERVER_ERROR", "DOWNLOAD_SERVER_OFFLINE", "NO_SERVERS_AVAILABLE_ERROR", "DATABASE_ERROR", "STORAGE_ERROR", "UNKNOWN_ERROR"],
    ])
}
