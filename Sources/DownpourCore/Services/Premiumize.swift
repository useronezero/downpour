import Foundation

/// Most links are ready at once, and so are torrents that somebody else has wanted before. Everything else goes into the user's cloud
/// first, and is fetched from there. Errors come with the status 200. https://www.premiumize.me/api
struct Premiumize: LinkService {
    let id = ServiceID.premiumize
    private let line: ServiceLine
    /// Seconds between two questions about the same thing, as in its own advice to others.
    var pace = 10.0
    /// How many folders a torrent can have. Each of them is a question, and something could lead in a circle.
    var most = 5000
    init(_ line: ServiceLine) { self.line = line }

    /// It has no names for its users, only numbers.
    func account() async throws -> ServiceAccount {
        let a = try await ask("GET", "/account/info"), until = a["premium_until"].date
        guard a["customer_id"].isThere || until != nil else { throw ServiceProblem(.later) }
        return ServiceAccount(name: a["customer_id"].text, isPremium: until.map { $0 > Date() } ?? false, until: until)
    }

    /// Doesn't say which of them work right now. Its patterns are for guessing, as its page says itself: the one for Rapidgator only knew
    /// "http://", the one for Mega none of the links there, and the one for ModsBase was about another host. So every link to one of the
    /// domains is its business, if it looks like a file.
    func hosts() async throws -> [ServiceHost] {
        let a = try await ask("GET", "/services/list"), aliases = a["aliases"].fields, patterns = a["regexpatterns"].fields
        // There is a third list, of those where it would only know whether somebody else has wanted the file before.
        let hosts = Set((a["directdl"].list + a["queue"].list).compactMap(\.text)).sorted().compactMap { name -> ServiceHost? in
            // The names aren't always domains. Then those are only in the patterns, as "example\.com".
            let written = (patterns[name]?.list.compactMap(\.text) ?? []).flatMap { p in p.matches(of: "[a-z0-9-]+(\\\\\\.[a-z0-9-]+)+").map { $0.replacingOccurrences(of: "\\", with: "") } }
            let domains = HostPatterns.domains([name] + (aliases[name]?.list.compactMap(\.text) ?? []) + written)
            return domains.isEmpty ? nil : ServiceHost(name: name, domains: domains)
        }
        guard !hosts.isEmpty else { throw ServiceProblem(.later) }
        return hosts
    }

    // MARK: Links

    func open(_ link: URL, password: String?) async throws -> ServiceAnswer {
        // Some hosts only go the direct way, and others only over the cloud, which is also the only one that takes a password.
        let ways: [() async throws -> ServiceAnswer] = [{ try await direct(link.absoluteString) }, { try await create(link.absoluteString, password) }]
        let (first, second) = password == nil ? (ways[0], ways[1]) : (ways[1], ways[0])
        do { return try await first() } catch let problem as ServiceProblem where problem.kind == .unsupported {
            do { return try await second() } catch let other as ServiceProblem where other.kind == .unsupported { throw problem }
        }
    }

    /// The addresses of all files behind a link or a torrent, without a way over the cloud.
    /// - Parameter name: what the torrent is called.
    private func direct(_ source: String, _ name: String? = nil) async throws -> ServiceAnswer {
        let a = try await ask("POST", "/transfer/directdl", .form(["src": source])), ticket = ServiceTicket(["src": source]).text
        // Older programs only know the first file, which is there a second time without a list.
        let content = a["content"].list.isEmpty && a["location"].isThere ? [a] : a["content"].list
        let files = content.compactMap { f -> RemoteFile? in
            guard let address = line.address(f["link"].text ?? f["location"].text) else { return nil }
            let raw = f["path"].text ?? f["filename"].text, size = (f["size"].isThere ? f["size"] : f["filesize"]).size
            let path = RemoteFile.path(raw) ?? FileNaming.name(disposition: nil, url: address, mime: nil)
            return RemoteFile(id: raw ?? path, path: path, size: size, ticket: ticket, address: DirectAddress(url: address, size: size))
        }
        if !files.isEmpty { return .ready(ticket: ticket, source.hasPrefix("magnet:") ? RemoteFile.inFolder(name, files, isTold: true) : files) }
        // There used to be a third status between success and error, for files that it still has to fetch.
        guard a["status"].text != "success" || !content.isEmpty else { throw ServiceProblem(.gone) }
        return .working(ticket: ticket, .init(stage: .fetching, pause: a["delay"].number?.within(2...600) ?? pace))
    }

    private func create(_ source: String, _ password: String? = nil) async throws -> ServiceAnswer {
        var form = ["src": source]
        form["password"] = password
        return begun(try transfer(await ask("POST", "/transfer/create", .form(form))))
    }
    private func begun(_ ticket: ServiceTicket) -> ServiceAnswer { .working(ticket: ticket.text, .init(stage: .queued, name: Loose(ticket["name"]).title, pause: min(3, pace))) }
    private func transfer(_ a: Loose) throws -> ServiceTicket {
        // It opens a list of links, such as a .dlc file, and leaves the rest to others.
        guard let number = a["id"].text else { throw ServiceProblem(a["type"].text == "container" ? .unsupported : .later) }
        return ServiceTicket(["transfer": number, "name": a["name"].text])
    }

    /// What it has fetched for a link lies in the user's cloud.
    func keeps(_ ticket: String) -> Bool { ServiceTicket(ticket)["transfer"] != nil }
    func look(atLink ticket: String) async throws -> ServiceAnswer { try await look(ServiceTicket(ticket)) }
    func look(atTorrent ticket: String) async throws -> ServiceAnswer { try await look(ServiceTicket(ticket)) }

    private func look(_ ticket: ServiceTicket) async throws -> ServiceAnswer {
        if let source = ticket["src"] {
            do { return try await direct(source, Loose(ticket["name"]).title) } catch let problem as ServiceProblem where source.hasPrefix("magnet:") && [.gone, .unsupported, .later].contains(problem.kind) {
                // It isn't there any more, so it has to be fetched like any other.
                var fetched = try transfer(await ask("POST", "/transfer/create", .form(["src": source])))
                fetched["added"] = ticket["added"]
                return begun(fetched)
            }
        }
        // There is no way to ask for a single one.
        guard let number = ticket["transfer"] else { throw ServiceProblem(.gone) }
        // When the user clears up that list, the file is still in the cloud.
        if let number = ticket["file"], let item = try await unlessGone({ try await ask("GET", "/item/details", query: ["id": number]) }) { return .ready(ticket: ticket.text, [file(item, number, "", ticket)]) }
        guard let t = try await ask("GET", "/transfer/list")["transfers"].list.first(where: { $0["id"].text == number }) else { return try missing(ticket, .init(stage: .queued, name: Loose(ticket["name"]).title, pause: pace)) }
        let name = t["name"].text ?? ticket["name"], said = t["message"].text
        var known = ticket.found
        var work = ServiceAnswer.Work(stage: .fetching, share: t["progress"].share(of: 1), name: Loose(name).title, pause: pace)
        // Outside, there is a "status" for the answer as well.
        switch t["status"].text?.lowercased() {
        case "finished", "seeding":
            known["file"] = t["file_id"].text
            if let number = known["file"] { return .ready(ticket: known.text, [file(try await ask("GET", "/item/details", query: ["id": number]), number, "", ticket)]) }
            if let folder = t["folder_id"].text {
                let files = try await self.files(in: folder, of: name, ticket)
                if !files.isEmpty { return .ready(ticket: known.text, files) }
            }
            (work.stage, work.share) = (.finishing, nil)
            do { return try missing(ticket, work) } catch { throw ServiceProblem(.gone, "Premiumize has put the files somewhere else, perhaps into another cloud that belongs to the account.") }
        case "error", "timeout", "deleted": throw ServiceProblem(said?.lowercased().contains("password") == true ? .password : .gone, line.words(said))
        case "banned": throw ServiceProblem(.blocked, line.words(said))
        case "queued", "waiting": work.stage = .queued
        default: break
        }
        return .working(ticket: known.text, work)
    }

    private func file(_ item: Loose, _ number: String, _ folder: String, _ ticket: ServiceTicket) -> RemoteFile {
        let address = line.address(item["link"].text), size = item["size"].size
        return RemoteFile(id: number, path: RemoteFile.path(folder + "/" + (item["name"].text ?? "")) ?? "File", size: size, ticket: ServiceTicket(["transfer": ticket["transfer"], "added": ticket["added"]]).text, address: address.map { DirectAddress(url: $0, size: size) })
    }

    /// Everything that a transfer has left in the cloud.
    /// - Parameter name: what the transfer is called. The folder should have the same name, because it was made for it. If it has something
    ///   with that name in it instead, it is one that the user keeps many things in, and the others are none of our business.
    private func files(in folder: String, of name: String?, _ ticket: ServiceTicket) async throws -> [RemoteFile] {
        var files: [RemoteFile] = [], open = [(number: folder, path: "")], isFirst = true, known: Set = [folder]
        while let next = open.popLast() {
            // Some of the files would look like all of them.
            guard known.count <= most else { throw ServiceProblem(.unsupported, "Premiumize has this torrent, but with more folders than Downpour can list.") }
            let a = try await list(next.number)
            var content = a["content"].list
            if isFirst, let name, a["name"].text != name {
                if let own = content.first(where: { $0["name"].text == name }) {
                    if own["type"].text == "folder", let number = own["id"].text { open.append((number, "")); content = [] } else { content = [own] }
                } else if !a["parent_id"].isThere { return [] } // All that the user has.
            }
            isFirst = false
            for item in content {
                guard let number = item["id"].text else { continue }
                if item["type"].text != "folder" { files.append(file(item, number, next.path, ticket)) } else if known.insert(number).inserted { open.append((number, next.path + "/" + (item["name"].text ?? ""))) }
            }
        }
        return RemoteFile.inFolder(Loose(name).title, files.sorted { $0.path < $1.path })
    }
    /// If that is too many questions in a short time, it goes on here after a break. From the beginning, it would be too many again.
    private func list(_ folder: String) async throws -> Loose {
        for _ in 0..<10 {
            do { return try await ask("GET", "/folder/list", query: ["id": folder]) } catch let problem as ServiceProblem where problem.kind == .tooFast { try await Task.sleep(for: .seconds(problem.pause ?? 60)) }
        }
        throw ServiceProblem(.tooFast, pause: 600)
    }

    func address(of file: RemoteFile) async throws -> DirectAddress {
        let ticket = ServiceTicket(file.ticket)
        guard let source = ticket["src"] else {
            guard let address = line.address(try await ask("GET", "/item/details", query: ["id": file.id])["link"].text) else { throw ServiceProblem(.later) }
            return DirectAddress(url: address, size: file.size)
        }
        let files = try await wait(for: direct(source)) { try await look(atLink: $0) }
        guard let address = (files.first { $0.id == file.id } ?? (files.count == 1 ? files[0] : nil))?.address else { throw ServiceProblem(.gone) }
        return address
    }

    // MARK: Torrents

    func add(_ torrent: TorrentSource) async throws -> String {
        // If it is there already, the addresses come at once, and nothing ends up in the user's cloud.
        let new = ServiceTicket.new
        if let magnet = torrent.magnet?.absoluteString, let known = try? await ask("POST", "/cache/check", .form(["items[]": magnet])), known["response"].list.first?.flag == true {
            return ServiceTicket(["src": magnet, "name": known["filename"].list.first?.text, "added": new["added"]]).text
        }
        let a: Loose
        switch torrent {
        case .magnet(let url): a = try await ask("POST", "/transfer/create", .form(["src": url.absoluteString]))
        case .file(let data, let name):
            // Its page calls the file "src", but others call it "file" and get along.
            func send(_ field: String) async throws -> Loose { try await ask("POST", "/transfer/create", .parts([.init(name: field, value: data, file: name, type: "application/x-bittorrent")])) }
            do { a = try await send("src") } catch let problem as ServiceProblem where [.unsupported, .gone, .later].contains(problem.kind) { a = try await send("file") }
        }
        var ticket = try transfer(a)
        ticket["added"] = new["added"]
        return ticket.text
    }

    /// One that somebody else has wanted before has left nothing in the cloud, and there is nothing to remove.
    func remove(_ ticket: String) async throws {
        let ticket = ServiceTicket(ticket)
        guard let number = ticket["transfer"], !number.isEmpty, let t = try await ask("GET", "/transfer/list")["transfers"].list.first(where: { $0["id"].text == number }), isOurs(ticket, since: t["created_at"].date) else { return }
        _ = try await unlessGone { try await ask("POST", "/transfer/delete", .form(["id": number])) }
    }
    /// It always fetches everything.
    func choose(_ files: [String], of ticket: String) async throws {}

    // MARK: Its language

    private func ask(_ method: String, _ path: String, query: [String: String] = [:], _ body: ServiceLine.Body = .none) async throws -> Loose {
        let reply = try await line.ask(method, path, query: query, body), answer = Loose(json: reply.data), status = answer["status"].text
        if reply.status < 300, let status, status != "error" { return answer }

        let said = answer["message"].text ?? answer["error"].text
        func find(_ words: [(String, ServiceProblem.Kind)]) -> ServiceProblem.Kind? { words.first { said?.lowercased().contains($0.0) == true }?.1 }
        let clear = find(Self.words)
        var kind = clear ?? answer["code"].text.map { Self.kinds[$0] ?? .later } ?? find(Self.older) ?? (answer.isThere ? .later : nil)
        // The same code stands for used up points and for too many transfers at once.
        if clear == nil, kind == .limit, path.hasPrefix("/transfer/"), let used = try? await line.ask("GET", "/account/info"), let share = Loose(json: used.data)["limit_used"].number, share < 1 { kind = .tooMany }
        throw line.problem(kind, said, reply, patience: 60)
    }
    /// What it says when there is no code for it, or one that also stands for something else. JDownloader and StremThru go by the same words.
    private static let words: [(String, ServiceProblem.Kind)] = [("not premium", .premium), ("purchase premium", .premium), ("fair use limit", .limit), ("active downloads", .tooMany), ("not in cache", .unsupported)]
    /// And what it said before there were codes.
    private static let older: [(String, ServiceProblem.Kind)] = [("not logged in", .key), ("not found", .gone)]
    private static let kinds = ServiceProblem.Kind.table([
        .key: ["authentication_failed", "permission_denied"], .unsupported: ["service_unsupported", "invalid_request", "permanent_error"], .hostDown: ["service_down"], .gone: ["not_found"], .hostLimit: ["service_limit_reached"],
        .limit: ["account_limit_reached"], .tooFast: ["rate_limit_reached"], .later: ["link_generation_failed", "transient_error", "semi_permanent_error", "unknown_error"],
    ])
}

private extension String {
    func matches(of pattern: String) -> [String] {
        ((try? NSRegularExpression(pattern: pattern, options: .caseInsensitive))?.matches(in: self, range: NSRange(startIndex..., in: self)) ?? []).compactMap { Range($0.range, in: self).map { String(self[$0]) } }
    }
}
