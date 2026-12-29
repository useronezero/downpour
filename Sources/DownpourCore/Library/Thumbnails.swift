import Foundation
import ImageIO

/// Small pictures of what was found on a page. They are fetched a few at a time, as the visitor the page knows.
public actor Thumbnails {
    private let border: Border, proxy: ProxySettings?
    /// Somebody with certain cookies, and the connections that send them. They only go in once, before anything is asked for, see `Cookies`.
    private final class Visit {
        let cookies: [BrowserCookie], session: URLSession
        /// How many pictures are being fetched with it.
        var guests = 0
        init(_ visitor: RequestSpec, _ proxy: ProxySettings?) {
            cookies = visitor.cookies
            session = URLSession(configuration: .download(jar: Cookies(visitor).jar, proxy: proxy, perHost: 3))
        }
        deinit { session.invalidateAndCancel() }
    }
    private var visits: [Visit] = []
    /// How many more may be fetched right now, and who is waiting for that.
    private var free = 5
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Bytes to fetch and pixels to unpack for the sake of something the size of a stamp.
    private static let mostBytes = 10 << 20, mostPixels = 100_000_000.0

    /// - Parameter page: the one that everything is on. If it is on the internet, its pictures have to be there too.
    public init(on page: URL, proxy: ProxySettings? = nil) { self.init(proxy: proxy, border: proxy == nil ? Border(around: page) : Border(around: page, leadsHome: { _ in false })) }
    init(proxy: ProxySettings? = nil, border: Border) {
        self.border = border
        self.proxy = proxy
    }

    /// Where to get a picture of it, if there is one. Like the find itself, it isn't asked for at an address that
    /// could do something when visited with the user's cookies.
    public static func address(for f: ContentFinder.Found) -> URL? {
        guard let url = f.picture ?? (f.kind == .picture ? f.url : nil), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !SiteGrabber.isRisky(url) else { return nil }
        return f.picture == nil && f.size ?? 0 > mostBytes ? nil : url
    }

    /// - Parameter side: the most pixels it needs to be wide or high.
    public func picture(of f: ContentFinder.Found, side: Int) async -> CGImage? {
        guard let url = Self.address(for: f) else { return nil }
        // In the order in which they come into view, so a page fills up from the top.
        if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
        defer { if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() } }
        // It may have scrolled out of view in the meantime. Then this takes no time.
        guard !Task.isCancelled, await border.mayPass(url), let data = await fetch(f.request.url == url ? f.request : f.request.aimed(at: url, from: f.page)) else { return nil }
        return Self.shrink(data, to: side)
    }

    /// Nearly all pictures on a page belong to the same visitor. If they don't, a few are remembered: more than are fetched at the same time.
    private func visit(by visitor: RequestSpec) -> Visit {
        if let known = visits.first(where: { $0.cookies == visitor.cookies }) { return known }
        if visits.count > 7, let i = visits.firstIndex(where: { $0.guests == 0 }) { visits.remove(at: i) }
        visits.append(Visit(visitor, proxy))
        return visits.last!
    }

    private func fetch(_ spec: RequestSpec) async -> Data? {
        let visit = visit(by: spec)
        visit.guests += 1
        defer { visit.guests -= 1 }
        var request = spec.urlRequest()
        request.timeoutInterval = 20
        request.setValue("image/avif,image/webp,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        guard let (body, response) = try? await visit.session.bytes(for: request, delegate: Guide(spec, border)) else { return nil }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.expectedContentLength <= Self.mostBytes else { body.task.cancel(); return nil }
        var data = Data()
        do { for try await byte in body { data.append(byte); if data.count > Self.mostBytes { body.task.cancel(); return nil } } } catch { return nil }
        return data
    }

    static func shrink(_ data: Data, to side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (info[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue, let height = (info[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width * height <= mostPixels else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                               kCGImageSourceThumbnailMaxPixelSize: side, kCGImageSourceShouldCacheImmediately: true] as [CFString: Any] as CFDictionary)
    }
}
