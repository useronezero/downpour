import Foundation

/// Looks for everything on a page that can be downloaded, by every means there is.
///
/// `ContentSearch` does the looking, `Finds` keeps the list, and ContentJudge.swift has the rules that need nobody to ask.
public final class ContentFinder: @unchecked Sendable {
    /// Something the browser has come across on the page. Without a browser there are none, and the page is read here.
    public struct Lead: Sendable, Equatable {
        public enum Way: String, Sendable {
            /// Something to click.
            case link
            /// What a player or picture on the page shows.
            case media, picture
            /// The browser has fetched it, and says it is a playlist or a media file.
            case stream, file
            /// Any other request the page has made. It could be a playlist under another name.
            case request
            /// Written somewhere in the page: in a script, in data, or in disguise.
            case mention
            /// Another page inside this one, such as an embedded player.
            case frame
        }
        public var url: URL
        public var way: Way
        public var text: String?
        /// What the browser said when it asked for this itself.
        public var headers: [String: String]
        /// The page it is on, when that is one inside the main page.
        public var page: URL?
        /// A small picture of it.
        public var picture: URL?

        public init(url: URL, way: Way, text: String? = nil, headers: [String: String] = [:], page: URL? = nil, picture: URL? = nil) {
            self.url = url; self.way = way; self.text = text; self.headers = headers; self.page = page; self.picture = picture
        }
    }

    public enum Kind: String, CaseIterable, Sendable { case video, audio, picture, document, archive, program, other }

    public struct Found: Identifiable, Equatable, Sendable {
        /// Its place in the order in which things were found. Never changes.
        public var id: Int
        public var kind: Kind
        /// Of the file, with an extension.
        public var name: String
        /// What the page calls it.
        public var title: String?
        /// Nobody has said yet what this video is called. So far, it goes by the page, or by a link to it.
        public var needsTitle = false
        /// The file, or the page that a video is on.
        public var url: URL
        /// Where it was found.
        public var page: URL
        /// Unknown until the server has been asked.
        public var size: Int64?
        /// The running time, or "1200 × 800".
        public var detail: String?
        public var picture: URL?
        /// Qualities, best first. Empty for a plain file.
        public var choices: [MediaChoice] = []
        /// How to ask for it.
        public var request: RequestSpec
        /// It turned out not to be there, or to be the same as something else. Take it off the list.
        public var isGone = false
        /// The one that is in the list instead, if this is the same. What the user wants with this goes for that.
        public var heir: Int?
    }

    public struct Progress: Equatable, Sendable {
        /// For the user, such as "Reading 3 of 8 scripts".
        public var doing = ""
        public var isDone = false
        /// Why nothing could be looked at.
        public var problem: String?
        /// Something worth knowing, such as that a video here is protected.
        public var note: String?
        public init() {}
    }

    public let page: URL
    public let title: String?
    private let search: ContentSearch

    /// - Parameters:
    ///   - leads: what the browser has come across on the page. Nil if it doesn't have it open, so nobody has been there yet.
    ///   - visitor: who to be: the browser's cookies, for pages that need a login.
    ///   - leavesOutYouTube: for the extension from Google's store, which must have nothing to do with it.
    ///   - renew: gets a newer video engine, and says whether there was one.
    public convenience init(page: URL, title: String? = nil, leads: [Lead]? = nil, visitor: RequestSpec? = nil, proxy: ProxySettings? = nil, leavesOutYouTube: Bool = false, renew: (@Sendable () async -> Bool)? = nil) {
        self.init(page: page, title: title, leads: leads, visitor: visitor, proxy: proxy, renew: renew, border: Border(around: page, proxy: proxy, leavesOutYouTube: leavesOutYouTube)) { try await EngineRoom.shared.read($0, as: $1, $2) }
    }

    /// Asks the video engine about a page, as somebody, with these options.
    typealias Reader = @Sendable (URL, RequestSpec?, [String]) async throws -> [String: Any]

    /// - Parameters:
    ///   - border: what counts as the user's own network, and what to leave alone. Tests see that differently.
    ///   - reader: the video engine, or what stands in for it in a test.
    init(page: URL, title: String? = nil, leads: [Lead]? = nil, visitor: RequestSpec? = nil, proxy: ProxySettings? = nil, renew: (@Sendable () async -> Bool)? = nil, border: Border, reader: @escaping Reader) {
        self.page = page; self.title = title
        search = ContentSearch(page: page, title: title, leads: leads, visitor: visitor, proxy: proxy, renew: renew, border: border, reader: reader)
    }

    deinit { search.stop() }

    public func start() { search.start() }
    /// Starting again goes on where this stopped.
    public func stop() { search.stop() }
    /// More from the browser, while this is already looking.
    /// - Parameter cookies: those that the new ones need. What was refused without them gets another chance.
    public func add(_ leads: [Lead], cookies: [BrowserCookie] = []) { search.add(leads, cookies) }
    /// What is new or has changed since the last call.
    public func news() -> (Progress, [Found]) { search.news() }
}
