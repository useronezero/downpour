@testable import DownpourCore
import XCTest

/// Many connections of our own on the same pumps, which are stopped, broken off, lied to and closed at any moment, and from anywhere. The server for this is
/// Tests/engine/storm-server.mjs, and storm.sh runs both. Without it, there is nothing to do here.
final class StormTests: XCTestCase {
    static func byte(_ p: Int) -> UInt8 { UInt8(truncatingIfNeeded: p &* 31 &+ (p >> 8) &* 17 &+ (p >> 16) &* 7) }
    static let size = 4_000_000
    static let whole: [UInt8] = (0..<size + 10).map(byte)

    final class Guest: WireUser, @unchecked Sendable {
        let lock = NSLock()
        var wire: Wire!
        let url: URL, pump: Pump
        var g: Generator
        var current: Wire.Fetch?, range: Range<Int64> = 0..<0, got = 0, answers = 0
        var rounds = 0, finished = 0, cancelled = 0, lost = 0, odd = 0, problems: [String] = []
        let most: Int
        let done = DispatchSemaphore(value: 0)
        let outside = DispatchQueue(label: "job")
        var begunAt = Date()
        init(_ url: URL, _ pump: Pump, seed: UInt64, rounds: Int) { self.url = url; self.pump = pump; g = Generator(seed: seed); most = rounds; wire = Wire(for: self, cookies: nil, pump: pump) }

        func next() {
            let (r, renews) = lock.withLock { () -> (Range<Int64>, Bool) in
                let a = Int64.random(in: 0..<Int64(StormTests.size - 1), using: &g), n = [1, 100, 5000, 70_000, 300_000, 2_500_000].randomElement(using: &g)!
                range = a..<min(Int64(StormTests.size), a + Int64(Int.random(in: 1...n, using: &g)))
                got = 0; answers = 0; begunAt = Date()
                return (range, Int.random(in: 0..<25, using: &g) == 0)
            }
            // Now and then another wire takes over, and the old one is closed, or just forgotten.
            if renews { if Bool.random() { wire.close() }; wire = Wire(for: self, cookies: nil, pump: pump) }
            let request = RequestSpec(url: url).urlRequest(range: "bytes=\(r.lowerBound)-\(r.upperBound - 1)")
            // Somebody may have dialled ahead, once or twice, and perhaps a moment ago.
            let ahead = lock.withLock { Int.random(in: 0..<6, using: &g) }
            if ahead < 2 { wire.dialAhead(for: request); if ahead == 0 { usleep(UInt32.random(in: 0...3000)) } }
            guard let f = wire.fetch(request, r) else { fatalError("no fetch") }
            lock.withLock { current = f }
            f.resume()
            let (stops, after) = lock.withLock { (Int.random(in: 0..<4, using: &g) == 0, Double.random(in: 0...1, using: &g)) }
            if stops { DispatchQueue.global().asyncAfter(deadline: .now() + after * after * 0.04) { f.cancel() } }
        }

        func fetch(_ f: Wire.Fetch, answered http: HTTPURLResponse, goOn: @escaping (Bool) -> Void) {
            lock.withLock { answers += 1; if f !== current { problems.append("an answer for somebody else") }; if answers > 1 { problems.append("a second answer") } }
            let (wants, late) = lock.withLock { (Int.random(in: 0..<20, using: &g) != 0, Int.random(in: 0..<4, using: &g) == 0 ? Double.random(in: 0...0.01, using: &g) : 0) }
            let fine = wants && http.statusCode == 206
            if late > 0 { outside.asyncAfter(deadline: .now() + late) { goOn(fine) } } else { outside.async { goOn(fine) } }
        }
        func fetch(_ f: Wire.Fetch, received data: Data) {
            lock.withLock {
                if f !== current { problems.append("data for somebody else") }
                if answers != 1 { problems.append("data before the answer") }
                let at = Int(range.lowerBound) + got
                if at + data.count > range.upperBound { problems.append("too much: \(got) + \(data.count) of \(range.count)"); return }
                let isSame = data.withUnsafeBytes { d in StormTests.whole.withUnsafeBytes { w in memcmp(d.baseAddress!, w.baseAddress! + at, d.count) == 0 } }
                if !isSame { problems.append("wrong bytes at \(at) of \(range)") }
                got += data.count
                if Int.random(in: 0..<60, using: &g) == 0 { f.cancel() }
            }
        }
        func fetch(_ f: Wire.Fetch, ended error: Error?) {
            outside.async { [self] in
                let goesOn: Bool = lock.withLock {
                    if f !== current { problems.append("the end of somebody else") }
                    current = nil
                    if error == nil { finished += 1; if got != range.count { problems.append("only \(got) of \(range.count), and no error") } }
                    else if (error as? URLError)?.code == .cancelled { cancelled += 1 } else if error is Wire.Odd { odd += 1 } else { lost += 1 }
                    rounds += 1
                    return rounds < most
                }
                if goesOn { next() } else { done.signal() }
            }
        }
        func shake() {
            let w = wire!
            w.queue.async { [self] in
                if lock.withLock({ Int.random(in: 0..<4, using: &g) == 0 }) { w.dialAhead(for: RequestSpec(url: url).urlRequest(range: "bytes=0-0")) }
                switch lock.withLock({ Int.random(in: 0..<8, using: &g) }) { case 0: w.wayChanged(isThere: false); case 1, 2, 3: w.wayChanged(isThere: true); case 4: w.otherWayChanged(isBetter: true); default: w.otherWayChanged(isBetter: false) }
            }
        }
    }

    func testAnythingAtAnyTime() throws {
        let e = ProcessInfo.processInfo.environment
        guard let ports = try e["STORM_PORTS"].map({ try String(contentsOfFile: $0, encoding: .utf8).split(separator: " ").compactMap { Int($0) } }), ports.count == 2 else { throw XCTSkip("no server") }
        let rounds = Int(e["ROUNDS"] ?? "") ?? 100, guests = Int(e["GUESTS"] ?? "") ?? 16, pumps = Int(e["PUMPS"] ?? "") ?? 3
        var seed = UInt64(e["SEED"] ?? "") ?? UInt64.random(in: 0...99999)
        setvbuf(stdout, nil, _IOLBF, 0)
        for secure in [false, true] {
            print("SEED", seed, secure ? "with TLS" : "plain")
            let url = URL(string: secure ? "https://localhost:\(ports[1])/f" : "http://127.0.0.1:\(ports[0])/f")!
            var everybody: [Guest] = []
            for _ in 0..<pumps { let pump = Pump(); for _ in 0..<guests { seed &+= 1; everybody.append(Guest(url, pump, seed: seed, rounds: rounds)) } }
            everybody.forEach { $0.next() }
            let all = everybody, stop = DispatchSource.makeTimerSource(queue: .global()); stop.schedule(deadline: .now() + 0.05, repeating: 0.017); stop.setEventHandler { all.randomElement()!.shake() }; stop.resume()
            for (n, a) in all.enumerated() {
                while a.done.wait(timeout: .now() + 1) == .timedOut {
                    let (since, what) = a.lock.withLock { (Date().timeIntervalSince(a.begunAt), "\(a.range), got \(a.got), \(a.answers) answers, round \(a.rounds)") }
                    if since > Double(e["LONG"] ?? "40")! { if e["HOLD"] != nil { print("STUCK", what); Thread.sleep(forTimeInterval: 25) }; XCTFail("guest \(n) waits for ever: \(what)"); break }
                }
            }
            stop.cancel()
            for (n, a) in all.enumerated() { let p = a.lock.withLock { a.problems }; if !p.isEmpty { XCTFail("guest \(n): \(p.prefix(4))") } }
            func sum(_ k: KeyPath<Guest, Int>) -> Int { all.reduce(0) { $0 + $1[keyPath: k] } }
            print("STORM", secure ? "TLS  " : "plain", sum(\.rounds), "fetches,", sum(\.finished), "finished,", sum(\.cancelled), "cancelled,", sum(\.lost), "lost,", sum(\.odd), "odd")
            // Half of them are closed, the others are just dropped in the middle of something.
            for (n, a) in all.enumerated() { if n % 2 == 0 { a.wire.close() } else { a.next() } }
        }
        usleep(300_000)
    }
}
