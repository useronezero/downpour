import Foundation

/// The beginning of an answer in HTTP/1.1, up to the empty line. It is read to the letter: whatever looks odd is left to URLSession, which
/// knows the habits of servers and what they mean by them. Guessing would be the way to believe a server that lies.
struct AnswerHead: Equatable {
    struct Field: Equatable { var name: String, value: String }
    private(set) var status = 0
    private(set) var fields: [Field] = []

    func values(_ name: String) -> [String] { fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value) }

    /// How many bytes follow. Throws unless this is a part of the file that begins where it should, in one piece and as it is.
    func length(of asked: Range<Int64>) throws -> Int64 {
        guard values("Transfer-Encoding").isEmpty, values("Content-Encoding").allSatisfy({ $0.isEmpty || $0.lowercased() == "identity" }) else { throw Wire.Odd("packed") }
        let lengths = values("Content-Length"), ranges = values("Content-Range")
        guard lengths.count == 1, let length = Self.number(lengths[0][...]) else { throw Wire.Odd("no length") }
        // "bytes 5-14/100", or "*" if the server keeps the size to itself.
        guard ranges.count == 1, ranges[0].lowercased().hasPrefix("bytes ") else { throw Wire.Odd("no range") }
        let parts = ranges[0].dropFirst(6).split(separator: "/", omittingEmptySubsequences: false), ends = parts[0].split(separator: "-", omittingEmptySubsequences: false).map(Self.number)
        guard parts.count == 2, ends.count == 2, let first = ends[0], let last = ends[1], first == asked.lowerBound, last >= first, last < asked.upperBound, parts[1] == "*" || Self.number(parts[1]).map({ $0 > last }) == true else { throw Wire.Odd("another range") }
        guard length == last - first + 1 else { throw Wire.Odd("a length that doesn’t fit the range") }
        return length
    }

    /// The same for a whole file, which is only for a wire if its size is known.
    func lengthOfAll() throws -> Int64 {
        guard values("Transfer-Encoding").isEmpty, values("Content-Encoding").allSatisfy({ $0.isEmpty || $0.lowercased() == "identity" }) else { throw Wire.Odd("packed") }
        let lengths = values("Content-Length")
        guard lengths.count == 1, let length = Self.number(lengths[0][...]) else { throw Wire.Odd("no length") }
        return length
    }

    /// Only digits. "+5" is a number for Swift, but not for HTTP.
    private static func number(_ s: Substring) -> Int64? { (1...18).contains(s.utf8.count) && s.utf8.allSatisfy { (48...57).contains($0) } ? Int64(s) : nil }

    /// Whether the server will take another request on the same connection.
    var staysOpen: Bool { !values("Connection").contains { $0.lowercased().split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "close" } } }

    /// The way URLSession would tell it.
    func response(from url: URL) -> HTTPURLResponse? {
        var all: [String: String] = [:], names: [String: String] = [:]
        for f in fields {
            let name = names[f.name.lowercased()] ?? f.name
            names[f.name.lowercased()] = name
            all[name] = all[name].map { $0 + ", " + f.value } ?? f.value
        }
        return HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: all)
    }

    func cookies(from url: URL) -> [HTTPCookie] { values("Set-Cookie").flatMap { HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": $0], for: url) } }

    /// Puts one together from whatever arrives, however it is cut up.
    struct Reader {
        /// More than any server needs that means well.
        static let longest = 64 << 10
        private static let start = Array("HTTP/1.1 ".utf8)
        private var head = AnswerHead(), line: [UInt8] = [], seen = 0

        /// Whether there has been anything at all.
        var hasBegun: Bool { seen > 0 }

        /// - Returns: the head, once it is complete, and what has already come of the rest.
        mutating func read(_ data: Data) throws -> (AnswerHead, Data)? {
            for (i, byte) in data.enumerated() {
                seen += 1
                guard seen <= Self.longest else { throw Wire.Odd("no end") }
                if byte != 10 {
                    // Another protocol, or another version. Such a server may well be waiting for something now.
                    if head.status == 0, line.count < Self.start.count, byte != Self.start[line.count] { throw Wire.Odd("another protocol") }
                    line.append(byte)
                    continue
                }
                guard line.popLast() == 13 else { throw Wire.Odd("a line that ends differently") }
                if head.status > 0, line.isEmpty { return (head, Data(data.dropFirst(i + 1))) }
                if head.status == 0 { try begin() } else { try add() }
                line.removeAll(keepingCapacity: true)
            }
            return nil
        }

        /// "HTTP/1.1 206 Partial Content". Some leave out the words.
        private mutating func begin() throws {
            let code = line.dropFirst(Self.start.count).prefix(3), rest = line.dropFirst(Self.start.count + 3)
            guard code.count == 3, code.allSatisfy({ (48...57).contains($0) }), rest.isEmpty || rest.first == 32, !rest.contains(where: Self.isControl) else { throw Wire.Odd("no status") }
            head.status = code.reduce(0) { $0 * 10 + Int($1) - 48 }
            // Below that, it is only a word in between, and the answer is still to come.
            guard head.status >= 200 else { throw Wire.Odd("status \(head.status)") }
        }

        private mutating func add() throws {
            guard let colon = line.firstIndex(of: 58), colon > 0, line[..<colon].allSatisfy(Self.isInNames), !line[colon...].contains(where: Self.isControl), head.fields.count < 200 else { throw Wire.Odd("a line that says nothing") }
            // URLSession takes them for Latin-1 as well.
            guard let name = String(bytes: line[..<colon], encoding: .isoLatin1), let value = String(bytes: line[(colon + 1)...], encoding: .isoLatin1) else { throw Wire.Odd("unreadable") }
            head.fields.append(Field(name: name, value: value.trimmingCharacters(in: [" ", "\t"])))
        }

        private static func isControl(_ b: UInt8) -> Bool { b < 32 && b != 9 || b == 127 }
        private static func isInNames(_ b: UInt8) -> Bool { b > 32 && b < 127 && !#""(),/:;<=>?@[\]{}"#.utf8.contains(b) }
    }
}
