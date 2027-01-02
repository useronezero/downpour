import Foundation

/// Its links are ready at once. A torrent waits until it has been told which files to fetch, and what comes out of it are links again,
/// each of which has to be opened. https://api.real-debrid.com
struct RealDebrid: LinkService {
    let id = ServiceID.realDebrid
    private let line: ServiceLine
    /// Seconds from one new torrent to the next. Its page has nothing about that, but others have found out: it refuses those that come
    /// sooner, and all that come in the next minutes, with the same words as one that it isn't allowed to fetch.
    var pace = 20.0
    private static let turns = Turns()
    init(_ line: ServiceLine) { self.line = line }

    func account() async throws -> ServiceAccount {
        let user: Loose
        // Everybody may ask this, also those who don't pay. Whoever isn't allowed to is locked out.
        do { user = try await ask("GET", "/user") } catch let problem as ServiceProblem where problem.kind == .premium { throw ServiceProblem(.key) }
        guard let isPremium = user["type"].text.map({ $0.lowercased() == "premium" }) ?? user["premium"].number.map({ $0 > 0 }) else { throw ServiceProblem(.later) }
        return ServiceAccount(name: user["username"].text, isPremium: isPremium, until: user["expiration"].date)
    }

    /// The patterns come in lists without any names, and only the last call knows what the hosts are called and which of them work. The
    /// others can be read by anybody, so nothing depends on the key there.
    func hosts() async throws -> [ServiceHost] {
        async let names = ask("GET", "/hosts/domains", signsIn: false), files = ask("GET", "/hosts/regex", signsIn: false)
        async let folders = try? ask("GET", "/hosts/regexFolder", signsIn: false), status = try? ask("GET", "/hosts/status")
        let domains = HostPatterns.domains(try await names.list.compactMap(\.text)), states = await status?.fields ?? [:]
        let patterns = HostPatterns.join((try await files.list + (await folders?.list ?? [])).compactMap(\.text).map(Self.bare), to: domains)
        // A host's main domain comes first, and its other ones follow.
        var groups: [[String]] = []
        for d in domains { if states[d] == nil, !states.isEmpty, !groups.isEmpty { groups[groups.count - 1].append(d) } else { groups.append([d]) } }
        let hosts = groups.compactMap { group -> ServiceHost? in
            var seen = Set<String>()
            let patterns = group.flatMap { patterns[$0] ?? [] }.filter { seen.insert($0).inserted }, state = states[group[0]]
            // Of some it only knows the name, and not what a link to a file there looks like. YouTube is one of them. Others have closed.
            guard !patterns.isEmpty, state?["supported"].flag != false, state?["status"].text?.lowercased() != "unsupported" else { return nil }
            return ServiceHost(name: state?["name"].text ?? group[0], domains: group, patterns: patterns, isUp: state?["status"].text?.lowercased() != "down")
        }
        guard !hosts.isEmpty else { throw ServiceProblem(.later) }
        return hosts
    }
    /// They are wrapped in slashes, "/like this/", and can have more slashes inside.
    private static func bare(_ pattern: String) -> String {
        guard pattern.hasPrefix("/"), let end = pattern.lastIndex(of: "/"), end > pattern.startIndex, pattern[end...].dropFirst().allSatisfy(\.isLetter) else { return pattern }
        return String(pattern[..<end].dropFirst())
    }

    // MARK: Links

    func open(_ link: URL, password: String?) async throws -> ServiceAnswer {
        let ticket = ServiceTicket(["password": password]).text
        do { return .ready(ticket: ticket, [try await unlock(link.absoluteString, ticket)]) } catch let problem as ServiceProblem where [.unsupported, .gone].contains(problem.kind) {
            // Folders have a call of their own. If it isn't one, there is nothing in the answer.
            let links = (try? await ask("POST", "/unrestrict/folder", .form(["link": link.absoluteString])).list.compactMap(\.text)) ?? []
            guard !links.isEmpty else { throw problem }
            return .ready(ticket: ticket, await named(links, ticket))
        }
    }
    /// It has no links that take a while.
    func look(atLink ticket: String) async throws -> ServiceAnswer { throw ServiceProblem(.gone) }

    func address(of file: RemoteFile) async throws -> DirectAddress {
        guard let address = try await unlock(file.id, file.ticket).address else { throw ServiceProblem(.later) }
        return address
    }

    /// - Parameter ticket: has the password in it, if there is one, because it is needed each time.
    private func unlock(_ link: String, _ ticket: String) async throws -> RemoteFile {
        let file: Loose
        do { file = try await ask("POST", "/unrestrict/link", .form(Self.form(link, ticket))) } catch var problem as ServiceProblem where problem.kind == .limit && ServiceTicket(ticket)["torrent"] == nil {
            // Fair use is counted for each host. The others go on working, and so do torrents.
            problem.kind = .hostLimit
            throw problem
        }
        guard let url = line.address(file["download"].text) else { throw ServiceProblem(.later) }
        let name = FileNaming.name(disposition: file["filename"].text, url: url, mime: file["mimeType"].text), size = file["filesize"].size
        return RemoteFile(id: link, path: name, size: size, ticket: ticket, address: DirectAddress(url: url, name: name, size: size, connections: file["chunks"].size.map { Int($0.clamped(to: 1...64)) }))
    }
    private static func form(_ link: String, _ ticket: String) -> [String: String] {
        var form = ["link": link]
        // It wants letters such as "é" in one piece.
        form["password"] = ServiceTicket(ticket)["password"]?.precomposedStringWithCanonicalMapping
        return form
    }

    /// What is behind the links of a folder. To open them would count, so this only has a look. The first ones are enough: a name is
    /// nice to have, and each file brings its own when it is fetched.
    private func named(_ links: [String], _ ticket: String) async -> [RemoteFile] {
        let known = await withTaskGroup(of: (Int, Loose?).self) { group in
            for (n, link) in links.prefix(40).enumerated() { group.addTask { (n, try? await ask("POST", "/unrestrict/check", .form(Self.form(link, ticket)))) } }
            return await group.reduce(into: [Int: Loose]()) { $0[$1.0] = $1.1 }
        }
        return links.enumerated().map { n, link in
            let own = RemoteFile.path(known[n]?["filename"].text)
            return RemoteFile(id: link, path: own ?? Self.name(of: link), size: known[n]?["filesize"].size, ticket: ticket, isNamed: own != nil)
        }
    }
    private static func name(of link: String) -> String { URL(string: link).map { FileNaming.name(disposition: nil, url: $0, mime: nil) } ?? "download" }

    // MARK: Torrents

    func add(_ torrent: TorrentSource) async throws -> String {
        // How it wants a file isn't written anywhere. Others send it as it is.
        let ways: [(String, String, ServiceLine.Body)] = switch torrent {
        case .magnet(let url): [("POST", "/torrents/addMagnet", .form(["magnet": url.absoluteString]))]
        case .file(let data, let name): [("PUT", "/torrents/addTorrent", .raw(data, type: "application/x-bittorrent")), ("PUT", "/torrents/addTorrent", .parts([.init(name: "file", value: data, file: name, type: "application/x-bittorrent")]))]
        }
        try await Self.turns.take(line.base.absoluteString + " " + line.key, every: pace)
        var ticket = ServiceTicket.new
        for (n, way) in ways.enumerated() {
            let reply = try await line.ask(way.0, way.1, way.2), answer = Loose(json: reply.data)
            if let number = answer["id"].text, (200..<300).contains(reply.status) { ticket["torrent"] = number; return ticket.text }
            // The same one is under way already, so it isn't one that we could remove.
            if answer["error_code"].whole == 33, let hash = torrent.hash, let same = try await ask("GET", "/torrents", query: ["limit": "1000"]).list.first(where: { $0["hash"].text?.lowercased() == hash })?["id"].text {
                return ServiceTicket(["torrent": same]).text
            }
            let problem = problem(reply)
            // If it has said yes, it may have it, whatever else is wrong with the answer.
            if n + 1 == ways.count || reply.status < 400 || ![.gone, .unsupported, .later].contains(problem.kind) { throw problem }
        }
        throw ServiceProblem(.later)
    }

    func choose(_ files: [String], of ticket: String) async throws {
        _ = try await ask("POST", "/torrents/selectFiles/" + number(ticket), .form(["files": files.isEmpty ? "all" : files.joined(separator: ",")]))
    }

    func remove(_ ticket: String) async throws {
        let ticket = ServiceTicket(ticket)
        guard let number = ticket.number("torrent"), let t = try await unlessGone({ try await ask("GET", "/torrents/info/" + number) })?.list.first, isOurs(ticket, since: t["added"].date) else { return }
        _ = try await unlessGone { try await ask("DELETE", "/torrents/delete/" + number) }
    }

    func look(atTorrent ticket: String) async throws -> ServiceAnswer {
        // Its page shows a list with one torrent in it, but the answer is that torrent.
        guard let t = try await ask("GET", "/torrents/info/" + number(ticket)).list.first else { throw ServiceProblem(.gone) }
        let name = t["filename"].title ?? t["original_filename"].title, files = files(of: t, ticket)
        var work = ServiceAnswer.Work(stage: .fetching, share: t["progress"].share(of: 100), bytesPerSecond: t["speed"].speed, name: name, size: t["bytes"].size ?? t["original_bytes"].size)
        switch t["status"].text?.lowercased() {
        case "waiting_files_selection":
            return .choice(ticket: ticket, files)
        case "downloaded":
            let links = t["links"].list.compactMap(\.text)
            let marks = Set(t["files"].list.filter { $0["selected"].flag == true }.compactMap { $0["id"].text }), chosen = files.filter { marks.contains($0.id) }
            // They don't always turn up all at once. But a single one can also be an archive with everything in it, and only opening it
            // tells. That is done when it is new, and not each time.
            let isShort = links.isEmpty || links.count < chosen.count, later = isShort ? patience(ticket, has: links.count) : nil
            let one = links.count == 1 && later != ticket ? try? await unlock(links[0], ticket) : nil
            if let one, Self.isArchive(one, of: chosen) { return .ready(ticket: ticket, RemoteFile.inFolder(name, [one])) }
            (work.stage, work.share) = (.finishing, nil)
            if let later { return .working(ticket: later, work) }
            guard !links.isEmpty else { throw noFiles }
            return .ready(ticket: ticket, await ready(links, chosen, one?.address, name, ticket), of: isShort ? chosen : [])
        case "magnet_error", "error", "dead": throw ServiceProblem(.gone)
        case "virus": throw ServiceProblem(.gone, "Real-Debrid has found a virus in this torrent.")
        // Until it has found out more, each of them is called "Magnet".
        case "magnet_conversion": work = .init(stage: .looking, pause: 3)
        case "queued": work.stage = .queued
        case "compressing", "uploading": work.stage = .finishing
        default: if work.bytesPerSecond == 0, t["seeders"].number == 0 { work.stage = .stalled }
        }
        return .working(ticket: ticket, work)
    }

    /// All of them, also those that nobody has chosen.
    private func files(of torrent: Loose, _ ticket: String) -> [RemoteFile] {
        RemoteFile.inFolder(torrent["original_filename"].title ?? torrent["filename"].title, torrent["files"].list.compactMap { f in f["id"].text.map { RemoteFile(id: $0, path: RemoteFile.path(f["path"].text) ?? "File \($0)", size: f["bytes"].size, ticket: ticket) } })
    }

    /// It packs what nobody can play, sometimes even if that is a single file.
    static func isArchive(_ file: RemoteFile, of chosen: [RemoteFile]) -> Bool {
        func name(_ f: RemoteFile) -> String { (f.path as NSString).lastPathComponent.lowercased() }
        return ["rar", "zip"].contains((name(file) as NSString).pathExtension) && !chosen.contains { name($0) == name(file) }
    }

    /// The links are in the order of the files, but have no names. If there are more or fewer of them, it has packed or cut something, and
    /// only opening them tells what they are.
    /// - Parameter address: where the first one is, if that is known already.
    private func ready(_ links: [String], _ chosen: [RemoteFile], _ address: DirectAddress?, _ name: String?, _ ticket: String) async -> [RemoteFile] {
        if chosen.count == links.count { return zip(links, chosen).map { RemoteFile(id: $0, path: $1.path, size: $1.size, ticket: ticket, address: links.count == 1 ? address : nil) } }
        var files: [RemoteFile] = []
        for (n, link) in links.enumerated() {
            let known = n < 20 ? try? await unlock(link, ticket) : nil
            files.append(known ?? RemoteFile(id: link, path: (name ?? "Torrent") + " (\(n + 1))", size: nil, ticket: ticket, isNamed: false))
        }
        return RemoteFile.inFolder(name, files)
    }

    private func number(_ ticket: String) throws -> String {
        guard let number = ServiceTicket(ticket).number("torrent") else { throw ServiceProblem(.gone) }
        return number
    }

    // MARK: Its language

    private func ask(_ method: String, _ path: String, query: [String: String] = [:], _ body: ServiceLine.Body = .none, signsIn: Bool = true) async throws -> Loose {
        let reply = try await line.ask(method, path, query: query, body, signsIn: signsIn), answer = Loose(json: reply.data)
        guard (200..<300).contains(reply.status), reply.data.isEmpty || answer.isThere else { throw problem(reply) }
        return answer
    }

    /// Refused requests count as well, so it has to be left alone for a whole minute.
    private func problem(_ reply: ServiceLine.Reply) -> ServiceProblem {
        let answer = Loose(json: reply.data), said = answer["error"].text
        // The number can be missing.
        let kind = answer["error_code"].text.flatMap { Self.kinds[$0] } ?? said.flatMap { Self.kinds[$0] } ?? (answer.isThere ? [403: .premium, 404: .gone][reply.status] : nil)
        var problem = line.problem(kind, said, reply, patience: 60)
        // Files can only be chosen when it has found out which there are.
        if answer["error_code"].whole == 1 { problem.pause = 5 }
        return problem
    }
    /// 13 is a wrong password. It doesn't say whose, but nobody signs in with one here, so it can only be the one for a file.
    private static let kinds = ServiceProblem.Kind.table([
        .key: ["8", "bad_token", "10", "11", "12", "14", "15"], .password: ["13"], .premium: ["9", "20"], .unsupported: ["2", "3", "4", "16", "37"], .hostDown: ["17", "19", "hoster_unavailable"],
        .gone: ["7", "24", "unavailable_file", "26", "27", "28", "29", "30"], .hostLimit: ["18"], .limit: ["23", "traffic_exhausted", "36", "fair_usage_limit"], .tooFast: ["5", "34", "too_many_requests"],
        .tooMany: ["21", "33"], .later: ["-1", "1", "6", "25"], .blocked: ["35", "infringing_file"], .place: ["22", "ip_not_allowed"],
    ])
}
