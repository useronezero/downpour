import Foundation

/// Some of its links take a while. The files of a torrent are links again, each of which has to be opened. Errors often come with the
/// status 200. https://docs.alldebrid.com
struct AllDebrid: LinkService {
    let id = ServiceID.allDebrid
    private let line: ServiceLine
    /// Seconds between two questions about the same thing. It wants at least 5.
    var pace = 5.0
    init(_ line: ServiceLine) { self.line = line }

    func account() async throws -> ServiceAccount {
        let user = try await ask("/v4/user")["user"], until = user["premiumUntil"].date
        guard let isPremium = user["isPremium"].flag ?? until.map({ $0 > Date() }) else { throw ServiceProblem(.later) }
        // A trial is good for a few hosts and 25 GB.
        return ServiceAccount(name: user["username"].text ?? user["email"].text, isPremium: isPremium || user["isTrial"].flag == true, until: until)
    }

    /// The whole list is long, but only there it says what links to folders look like. The video sites in it are left out.
    func hosts() async throws -> [ServiceHost] {
        let all = try await ask("/v4/hosts", signsIn: false)
        let hosts = all["hosts"].entries.compactMap { h -> ServiceHost? in
            // One is there for the examples in the documentation.
            let domains = HostPatterns.domains(h["domains"].list.compactMap(\.text)).filter { !["example.com", "example.net", "example.org"].contains($0) }
            guard !domains.isEmpty else { return nil }
            // "regexp" says the same in one piece, except for one host, where it is a list as well.
            let patterns = h["regexps"].list.compactMap(\.text), short = h["regexp"].list.compactMap(\.text)
            return ServiceHost(name: h["name"].text ?? domains[0], domains: domains, patterns: HostPatterns.patterns(patterns.isEmpty ? short : patterns), isUp: h["status"].flag ?? true)
        }
        guard !hosts.isEmpty else { throw ServiceProblem(.later) }
        let folders = HostPatterns.join(all["redirectors"].entries.flatMap { $0["regexps"].list.compactMap(\.text) }, to: hosts.flatMap(\.domains))
        return hosts.map { host in
            var host = host
            for p in host.domains.flatMap({ folders[$0] ?? [] }) where !host.patterns.isEmpty && !host.patterns.contains(p) { host.patterns.append(p) }
            return host
        }
    }

    // MARK: Links

    func open(_ link: URL, password: String?) async throws -> ServiceAnswer {
        let ticket = ServiceTicket(["password": password])
        do { return try await unlock(link.absoluteString, ticket) } catch let problem as ServiceProblem where problem.kind == .unsupported {
            guard let files = try? await files(inside: link.absoluteString, password), !files.isEmpty else { throw problem }
            return .ready(ticket: ticket.text, files)
        }
    }
    /// What is in a folder. The links to it are AllDebrid's own, and mean nothing to anybody else.
    private func files(inside folder: String, _ password: String?) async throws -> [RemoteFile] {
        let links = try await ask("/v4/link/redirector", .form(["link": folder]))["links"].list.compactMap(\.text), some = links.prefix(100)
        // Their names are nice to have.
        let known = links.isEmpty ? [] : (try? await ask("/v4/link/infos", .form(Dictionary(uniqueKeysWithValues: some.enumerated().map { ("link[\($0)]", $1) }))))?["infos"].list ?? []
        return links.enumerated().map { n, link in
            let info = known.count == some.count && n < known.count ? known[n] : Loose(nil)
            return RemoteFile(id: link, path: RemoteFile.path(info["filename"].text) ?? "File \(n + 1)", size: info["size"].size, ticket: ServiceTicket(["folder": folder, "password": password]).text, isNamed: info["filename"].isThere)
        }
    }

    private func unlock(_ link: String, _ ticket: ServiceTicket) async throws -> ServiceAnswer {
        var form = ["link": link], ticket = ticket
        form["password"] = ticket["password"]
        let a = try await ask("/v4/link/unlock", .form(form))
        if let number = a["delayed"].whole, number > 0 {
            // What it is called is only said now, and not when it is ready.
            (ticket["delayed"], ticket["link"], ticket["name"], ticket["size"]) = ("\(number)", link, a["filename"].text, a["filesize"].text)
            return .working(ticket: ticket.text, .init(stage: .fetching, name: a["filename"].name, size: a["filesize"].size, pause: pace))
        }
        // A video that comes in several qualities has no link of its own. Downpour knows its way around those without help.
        guard let address = line.address(a["link"].text) else { throw ServiceProblem(a["streams"].list.isEmpty ? .later : .unsupported) }
        return .ready(ticket: ticket.text, [file(link, a, address, ticket)])
    }
    private func file(_ link: String, _ a: Loose, _ address: URL, _ ticket: ServiceTicket) -> RemoteFile {
        let name = FileNaming.name(disposition: a["filename"].text ?? ticket["name"], url: address, mime: nil), size = a["filesize"].size ?? Loose(ticket["size"]).size
        // It asks people with a download manager for no more than 8.
        return RemoteFile(id: link, path: name, size: size, ticket: ServiceTicket(["password": ticket["password"]]).text, address: DirectAddress(url: address, name: name, size: size, connections: a["max_chunks"].size.map { Int($0.clamped(to: 1...64)) } ?? 8))
    }

    func look(atLink ticket: String) async throws -> ServiceAnswer {
        let t = ServiceTicket(ticket)
        guard let number = t["delayed"], let link = t["link"] else { throw ServiceProblem(.gone) }
        let a: Loose
        do { a = try await ask("/v4/link/delayed", .form(["id": number])) } catch let problem as ServiceProblem where problem.kind == .gone {
            // It has forgotten about it, so it has to begin again.
            return try await unlock(link, ServiceTicket(["password": t["password"]]))
        }
        if let address = line.address(a["link"].text) { return .ready(ticket: ticket, [file(link, a, address, t)]) }
        // Outside there is a "status" as well, with a word in it. This one is the end of it, and doesn't say why.
        if a["status"].whole == 3 { throw ServiceProblem(.hostDown) }
        return .working(ticket: ticket, .init(stage: .fetching, name: Loose(t["name"]).name, size: Loose(t["size"]).size, pause: pace))
    }

    func address(of file: RemoteFile) async throws -> DirectAddress {
        let ticket = ServiceTicket(file.ticket)
        func find(_ link: String) async throws -> DirectAddress {
            guard let address = try await wait(for: unlock(link, ServiceTicket(["password": ticket["password"]])), { try await look(atLink: $0) }).first?.address else { throw ServiceProblem(.later) }
            return address
        }
        do { return try await find(file.id) } catch let problem as ServiceProblem where [.gone, .unsupported].contains(problem.kind) {
            // Nobody knows how long its own links to the files in a folder last. The folder has new ones.
            guard let folder = ticket["folder"], let same = try? await files(inside: folder, ticket["password"]).first(where: { $0.path == file.path && $0.size == file.size }), same.id != file.id else { throw problem }
            return try await find(same.id)
        }
    }

    // MARK: Torrents

    /// It takes several at once, so each has an error of its own, although the answer as a whole is a success.
    func add(_ torrent: TorrentSource) async throws -> String {
        var ticket = ServiceTicket.new
        let a: Loose = switch torrent {
        case .magnet(let url): try await ask("/v4/magnet/upload", .form(["magnets[]": url.absoluteString]))["magnets"]
        case .file(let data, let name): try await ask("/v4/magnet/upload/file", .parts([.init(name: "files[]", value: data, file: name, type: "application/x-bittorrent")]))["files"]
        }
        guard let t = a.list.first else { throw ServiceProblem(.later) }
        if t["error"].isThere { throw problem(t["error"]) }
        guard let number = t["id"].text else { throw ServiceProblem(.later) }
        ticket["torrent"] = number
        return ticket.text
    }

    func remove(_ ticket: String) async throws {
        let ticket = ServiceTicket(ticket)
        guard let number = ticket.number("torrent"), let t = try await unlessGone({ try await state(of: number) }), isOurs(ticket, since: t["uploadDate"].date) else { return }
        _ = try await unlessGone { try await ask("/v4/magnet/delete", .form(["id": number])) }
    }

    /// One torrent comes as it is. If it is a list after all, it can have others in it.
    private func state(of number: String) async throws -> Loose {
        let all = try await ask("/v4.1/magnet/status", .form(["id": number]))["magnets"].list
        guard let t = all.first(where: { $0["id"].text == number }) ?? (all.count == 1 && !all[0]["id"].isThere ? all[0] : nil) else { throw ServiceProblem(.gone) }
        if t["error"].isThere { throw problem(t["error"]) }
        return t
    }

    func look(atTorrent ticket: String) async throws -> ServiceAnswer {
        guard let number = ServiceTicket(ticket).number("torrent") else { throw ServiceProblem(.gone) }
        let t = try await state(of: number)
        let said = t["status"].text, size = t["size"].size
        // As long as it can't tell what a torrent is called, that is "noname".
        var work = ServiceAnswer.Work(stage: .fetching, bytesPerSecond: t["downloadSpeed"].speed, name: t["filename"].title.flatMap { $0 == "noname" ? nil : $0 }, size: size, pause: pace)
        switch t["statusCode"].whole ?? (said?.lowercased() == "ready" ? 4 : -1) {
        case 0: work.stage = .queued
        case 2, 3:
            work.stage = .finishing
            work.share = t["uploaded"].share(of: Double(size ?? 0))
        case 4:
            let listed = isComplete(t["files"]) ? t["files"] : try await tree(number), all = self.files(in: listed, ticket), files = all.filter { !$0.id.isEmpty }
            work.stage = .finishing
            // It is ready a little earlier than the links to its files.
            if files.isEmpty || !isComplete(listed), let later = patience(ticket, has: files.count) { return .working(ticket: later, work) }
            guard !files.isEmpty else { throw noFiles }
            return .ready(ticket: ticket, RemoteFile.inFolder(work.name, files), of: files.count < all.count ? RemoteFile.inFolder(work.name, all) : [])
        case 5...15: throw ServiceProblem(.gone, line.words(said))
        default:
            // It can stand at nothing for ten minutes without a name or a size, and still get there. That isn't a failure.
            work.share = t["downloaded"].share(of: Double(size ?? 0))
            if size == nil { work.stage = .looking } else if work.bytesPerSecond == 0, t["seeders"].number == 0 { work.stage = .stalled }
        }
        return .working(ticket: ticket, work)
    }

    private func tree(_ number: String) async throws -> Loose {
        guard let t = try await ask("/v4/magnet/files", .form(["id[]": number]))["magnets"].list.first else { return Loose(nil) }
        if t["error"].isThere { throw problem(t["error"]) }
        return t["files"]
    }
    /// Whether there are any files, and all of them have a link.
    private func isComplete(_ tree: Loose, depth: Int = 0) -> Bool {
        guard depth < 60 else { return true }
        return (depth > 0 || !tree.list.isEmpty) && tree.list.allSatisfy { $0["e"].isThere ? isComplete($0["e"], depth: depth + 1) : $0["l"].text != nil }
    }
    /// Folders have what is in them under "e", and files their link under "l". Those without one have no `id` here.
    private func files(in tree: Loose, _ ticket: String, below folder: String = "", depth: Int = 0) -> [RemoteFile] {
        guard depth < 60 else { return [] }
        return tree.list.flatMap { entry -> [RemoteFile] in
            let path = folder + "/" + (entry["n"].text ?? "")
            if entry["e"].isThere { return files(in: entry["e"], ticket, below: path, depth: depth + 1) }
            guard entry["l"].text != nil || entry["s"].isThere else { return [] }
            return [RemoteFile(id: entry["l"].text ?? "", path: RemoteFile.path(path) ?? "File", size: entry["s"].size, ticket: ticket)]
        }
    }
    /// It always fetches everything.
    func choose(_ files: [String], of ticket: String) async throws {}

    // MARK: Its language

    private func ask(_ path: String, _ body: ServiceLine.Body = .none, signsIn: Bool = true) async throws -> Loose {
        var method = "POST"
        if case .none = body { method = "GET" }
        let reply = try await line.ask(method, path, body, signsIn: signsIn), answer = Loose(json: reply.data)
        if answer["status"].text == "success" { return answer["data"] }
        throw problem(answer["error"], reply)
    }

    private func problem(_ error: Loose, _ reply: ServiceLine.Reply = (200, Data(), [:])) -> ServiceProblem {
        let code = error["code"].text ?? error.text
        // For too many requests it has no code, and perhaps not even an answer.
        var kind = code.flatMap { Self.kinds[$0] } ?? ([429, 503].contains(reply.status) ? .tooFast : error.isThere ? .later : nil)
        // With a "token", it has sent an email and waits for the user to confirm the key. Without, it doesn't like the place.
        if code == "AUTH_BLOCKED" { kind = error["token"].isThere ? .key : .place }
        return line.problem(kind, error["message"].text, reply, patience: 60)
    }
    private static let kinds = ServiceProblem.Kind.table([
        .key: ["AUTH_MISSING_APIKEY", "AUTH_BAD_APIKEY", "AUTH_USER_BANNED"], .premium: ["MUST_BE_PREMIUM", "MAGNET_MUST_BE_PREMIUM", "FREE_TRIAL_LIMIT_REACHED", "ACCOUNT_INVALID"],
        .unsupported: ["LINK_HOST_NOT_SUPPORTED", "LINK_NOT_SUPPORTED", "LINK_IS_MISSING", "BAD_LINK", "REDIRECTOR_NOT_SUPPORTED", "404", "DISCONTINUED"], .hostDown: ["LINK_HOST_UNAVAILABLE"],
        .gone: ["LINK_DOWN", "DELAYED_INVALID_ID", "MAGNET_NO_URI", "MAGNET_INVALID_URI", "MAGNET_INVALID_FILE", "MAGNET_FILE_UPLOAD_FAILED", "MAGNET_INVALID_ID", "MAGNET_TOO_LARGE", "MAGNET_MAGNET_TOO_BIG",
                "MAGNET_UPLOAD_FAILED", "MAGNET_INTERNAL_ERROR", "MAGNET_CANT_BOOTSTRAP", "MAGNET_TOOK_TOO_LONG", "MAGNET_LINKS_REMOVED", "MAGNET_PROCESSING_FAILED"],
        .hostLimit: ["LINK_HOST_LIMIT_REACHED"], .tooMany: ["LINK_TOO_MANY_DOWNLOADS", "MAGNET_TOO_MANY_ACTIVE", "MAGNET_TOO_MANY"], .password: ["LINK_PASS_PROTECTED"], .place: ["NO_SERVER", "MAGNET_NO_SERVER"],
        .later: ["LINK_TEMPORARY_UNAVAILABLE", "LINK_HOST_FULL", "LINK_ERROR", "REDIRECTOR_ERROR", "MAINTENANCE", "GENERIC", "DOWNLOAD_FAILED"],
    ])
}
