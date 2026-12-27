#if os(macOS)
import Foundation
import Testing
@testable import AetherEngine

/// An MP4 can store a subtitle track gigabytes from the picture it belongs to. Its samples come out in
/// time order, so every such line pulled the main read across the file and back before the next frame.
@Suite("Displaced MP4 subtitle tracks", .timeLimit(.minutes(3)))
struct DisplacedSubtitleTracksTests {

    /// 15 s of 128x96 H.264 (stream 0), a `mov_text` track beside it (1) and another whose lines sit at
    /// `farOffset` (2). ffmpeg muxed three inputs with `-c:s mov_text -movflags +faststart`; the third
    /// track's `stco` entries were then pointed at `farOffset` and the `mdat` size grown to match.
    private static let headBase64 =
        "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAApmbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAehIABycOAAAAQAAAQAAAAAAAAAAAAAAAAEA" +
        "AAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAABRl0cmFrAAAAXHRraGQAAAADAAAAAAAA" +
        "AAAAAAABAAAAABycOAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAIAAAABgAAAAAAAkZWR0cwAAABxl" +
        "bHN0AAAAAAAAAAEcnDgAAAAAAAABAAAAAASRbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAoAAACWABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAA" +
        "AAAAAAAAAABWaWRlb0hhbmRsZXIAAAAEPG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAA" +
        "A/xzdGJsAAAAuHN0c2QAAAAAAAAAAQAAAKhhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAIAAYABIAAAASAAAAAAAAAABFExhdmM2My4xLjEwMiBs" +
        "aWJ4MjY0AAAAAAAAAAAAAAAAGP//AAAALmF2Y0MBQsAK/+EAF2dCwAraCDbARAAAAwAEAAADAFI8SJqAAQAEaM4PyAAAABBwYXNwAAAAAQAAAAEAAAAU" +
        "YnRydAAAAAAAAATmAAAE5gAAABhzdHRzAAAAAAAAAAEAAACWAAAEAAAAACRzdHNzAAAAAAAAAAUAAAABAAAAHwAAAD0AAABbAAAAeQAAAGRzdHNjAAAA" +
        "AAAAAAcAAAABAAAAAQAAAAEAAAACAAAABQAAAAEAAAAEAAAAKAAAAAEAAAAFAAAAHgAAAAEAAAAGAAAAKAAAAAEAAAAHAAAACgAAAAEAAAAIAAAAEwAA" +
        "AAEAAAJsc3RzegAAAAAAAAAAAAAAlgAAApIAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoA" +
        "AAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAD0AAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAK" +
        "AAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAA" +
        "CgAAAD0AAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAA" +
        "AAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAD0AAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoA" +
        "AAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAD0AAAAKAAAACgAAAAoAAAAK" +
        "AAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAACgAAAAoAAAAKAAAA" +
        "CgAAAAoAAAAKAAAACgAAADBzdGNvAAAAAAAAAAgAAAqWAAANLAAADWcAAA2jAAAPcwAAEN4AABLhAAATUQAAAkR0cmFrAAAAXHRraGQAAAADAAAAAAAA" +
        "AAAAAAACAAAAABuoFAAAAAAAAAAAAAAAAAMAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAkZWR0cwAAABxl" +
        "bHN0AAAAAAAAAAEbqBQAAAAAAAABAAAAAAG8bWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAA9CQADdQKBVxAAAAAAAMGhkbHIAAAAAAAAAAHNidGwAAAAA" +
        "AAAAAAAAAABTdWJ0aXRsZUhhbmRsZXIAAAABZG1pbmYAAAAMbm1oZAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAEsc3Ri" +
        "bAAAAGRzdHNkAAAAAAAAAAEAAABUdHgzZwAAAAAAAAABAAAAAAH/AAAA/wAAAAAAAAAAAAAAAAABABD/////AAAAEmZ0YWIAAQABBUFyaWFsAAAAFGJ0" +
        "cnQAAAAAAAAAFgAAABYAAABIc3R0cwAAAAAAAAAHAAAAAQAPQkAAAAABAB6EgAAAAAEATEtAAAAAAQAehIAAAAABAC3GwAAAAAEAFuNgAAAAAQAAAAAA" +
        "AAAcc3RzYwAAAAAAAAABAAAAAQAAAAEAAAABAAAAMHN0c3oAAAAAAAAAAAAAAAcAAAACAAAACgAAAAIAAAAKAAAAAgAAAAwAAAACAAAALHN0Y28AAAAA" +
        "AAAABwAADSgAAA2ZAAAPZgAAENQAABLUAAATRQAAFA8AAAJYdHJhawAAAFx0a2hkAAAAAgAAAAAAAAAAAAAAAwAAAAAas/AAAAAAAAAAAAAAAAADAAAA" +
        "AAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAJGVkdHMAAAAcZWxzdAAAAAAAAAABGrPwAAAAAAAAAQAAAAAB0G1k" +
        "aWEAAAAgbWRoZAAAAAAAAAAAAAAAAAAPQkAA1Z+AVcQAAAAAADBoZGxyAAAAAAAAAABzYnRsAAAAAAAAAAAAAAAAU3VidGl0bGVIYW5kbGVyAAAAAXht" +
        "aW5mAAAADG5taGQAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAABQHN0YmwAAABkc3RzZAAAAAAAAAABAAAAVHR4M2cAAAAA" +
        "AAAAAQAAAAAB/wAAAP8AAAAAAAAAAAAAAAAAAQAQ/////wAAABJmdGFiAAEAAQVBcmlhbAAAABRidHJ0AAAAAAAAABUAAAAVAAAASHN0dHMAAAAAAAAA" +
        "BwAAAAEAB6EgAAAAAQAW42AAAAABAC3GwAAAAAEAHoSAAAAAAQBMS0AAAAABAB6EgAAAAAEAAAAAAAAANHN0c2MAAAAAAAAAAwAAAAEAAAABAAAAAQAA" +
        "AAMAAAACAAAAAQAAAAQAAAABAAAAAQAAADBzdHN6AAAAAAAAAAAAAAAHAAAAAgAAAAkAAAACAAAACQAAAAIAAAALAAAAAgAAAChzdGNvAAAAAAAAAAYC" +
        "gAAAAoAAAgKAAAsCgAAWAoAAGAKAACMAAAA9dWR0YQAAADVtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAAhpbHN0AAAA" +
        "CGZyZWUCf/WXbWRhdAAAAlIGBf//TtxF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjUgcjMyMjIgYjM1NjA1YSAtIEguMjY0L01QRUctNCBBVkMg" +
        "Y29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjUgLSBodHRwOi8vd3d3LnZpZGVvbGFuLm9yZy94MjY0Lmh0bWwgLSBvcHRpb25zOiBjYWJhYz0wIHJlZj0x" +
        "IGRlYmxvY2s9MDowOjAgYW5hbHlzZT0wOjAgbWU9ZGlhIHN1Ym1lPTAgcHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MCBtZV9yYW5nZT0x" +
        "NiBjaHJvbWFfbWU9MSB0cmVsbGlzPTAgOHg4ZGN0PTAgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9MCB0" +
        "aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBh" +
        "dD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0wIHdlaWdodHA9MCBrZXlpbnQ9MzAga2V5aW50X21pbj0zIHNjZW5lY3V0PTAgaW50cmFfcmVm" +
        "cmVzaD0wIHJjPWNyZiBtYnRyZWU9MCBjcmY9MjMuMCBxY29tcD0wLjYwIHFwbWluPTAgcXBtYXg9NjkgcXBzdGVwPTQgaXBfcmF0aW89MS40MCBhcT0w" +
        "AIAAAAA4ZYiEOhGKAAIY8cAAQPY4AAh5ScnJycnJyddddddddddddddddddddddddddddddddddddddddeAAAAAAAAAABkGaID6BjAAAAAZBmkA+gYwA" +
        "AAAGQZpgEKBjAAAABkGagBCgYwAAAAZBmqAQoGMAB2ZhciBvbmUAAAAGQZrAEKBjAAAABkGa4BCgYwAAAAZBmwAQoGMAAAAGQZsgEKBjAAAABkGbQBCg" +
        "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" +
        "oGMAAAAA"
    private static let farOffset: UInt64 = 40 * 1024 * 1024
    /// The far track's text samples; an empty one between two lines ends the first.
    private static let farBytes = ["", "far one", "", "far two", "", "far three", ""].reduce(into: Data()) {
        $0.append(contentsOf: [0, UInt8($1.utf8.count)])
        $0.append(contentsOf: $1.utf8)
    }
    private static let farLines = ["far one", "far two", "far three"]

    /// Sparse, so the distance costs no disk.
    private static func write(to url: URL) throws {
        try #require(Data(base64Encoded: headBase64)).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: farOffset)
        try handle.write(contentsOf: farBytes)
    }

    private static func sample(_ stream: Int32, at position: Int64, size: Int = 20, time: Double) -> DisplacedSubtitleTracks.Sample {
        .init(streamIndex: stream, position: position, size: size, ptsSeconds: time, durationSeconds: 1)
    }

    @Test("only the track stored far from the picture is reported")
    func onlyTheFarTrackIsDisplaced() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("displaced-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.write(to: url)
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: url)
        let tracks = demuxer.displacedSubtitleSamples()
        #expect(tracks.keys.sorted() == [2])
        let lines = try #require(tracks[2])
        #expect(lines.map(\.ptsSeconds) == [0.5, 5, 12])
        #expect(lines.map(\.durationSeconds) == [1.5, 2, 2])
        let plan = DisplacedSubtitleTracks.plan(tracks: tracks)
        #expect(plan.runs.count == 1)
        let run = try #require(plan.runs.first)
        let body = Data(Self.farBytes[Int(run.start - Int64(Self.farOffset))..<Int(run.end - Int64(Self.farOffset))])
        let packets = try #require(DisplacedSubtitleTracks.packets(of: run, body: body, bodyStart: run.start))
        #expect(packets.map { String(decoding: $0.payload.dropFirst(2), as: UTF8.self) } == Self.farLines)
        #expect(DisplacedSubtitleTracks.packets(of: run, body: body.dropLast(), bodyStart: run.start) == nil)
    }

    @Test("a track too scattered or too large to collect stays in the main read")
    func unboundedTracksStay() {
        let far: Int64 = 1 << 32
        let scattered = (0...DisplacedSubtitleTracks.maxRuns).map {
            Self.sample(3, at: far + Int64($0) * 1_000_000, time: Double($0))
        }
        let large = [Self.sample(4, at: far, size: DisplacedSubtitleTracks.maxBytes + 1, time: 0)]
        let cheap = [Self.sample(5, at: far * 3, time: 9), Self.sample(5, at: far * 2, time: 20)]
        let plan = DisplacedSubtitleTracks.plan(tracks: [3: scattered, 4: large, 5: cheap])
        #expect(plan.streams == [5])
        #expect(plan.runs.map(\.start) == [far * 3, far * 2])
    }

    /// Serves `movie.mp4`, refuses the first request for exactly the far lines, and lists every range
    /// asked for that starts out there.
    private static let origin = #"""
import http.server, os, re, threading
asked = []
lock = threading.Lock()
class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def do_GET(self):
        if self.path == '/asked':
            return self.reply(200, ' '.join(asked).encode())
        size = os.path.getsize('movie.mp4')
        m = re.match(r'bytes=(\d*)-(\d*)', self.headers.get('Range') or 'bytes=0-')
        if m.group(1): start, end = int(m.group(1)), min(int(m.group(2) or size - 1), size - 1)
        else: start, end = size - int(m.group(2)), size - 1
        if start >= 41943040:
            with lock:
                asked.append('%d-%s' % (start, m.group(2)))
                if len(asked) == 1: return self.reply(503, b'')
        with open('movie.mp4', 'rb') as f:
            f.seek(start)
            self.reply(206, f.read(end - start + 1), 'bytes %d-%d/%d' % (start, end, size))
    def reply(self, status, body, content_range=None):
        self.send_response(status)
        if content_range: self.send_header('Content-Range', content_range)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        try: self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError): pass
    def log_message(self, *args): pass
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
print('READY ' + str(server.server_port), flush=True)
server.serve_forever()
"""#

    @Test("a session collects the far lines on the side, after a refusal, and serves both tracks")
    func sessionCollectsTheFarLines() async throws {
        let origin = try #require(await PythonOrigin.launch(prefix: "displaced-subs", script: Self.origin))
        defer {
            origin.process.terminate()
            try? FileManager.default.removeItem(at: origin.workDir)
        }
        try Self.write(to: origin.workDir.appendingPathComponent("movie.mp4"))
        let base = try #require(URL(string: "http://127.0.0.1:\(origin.port)"))
        let engine = HLSVideoEngine(url: base.appendingPathComponent("movie.mp4"), dvModeAvailable: false)
        engine.requestNativeSubtitleTrack()
        _ = try engine.start()
        defer { engine.stop() }
        engine.attachAllNativeSubtitleStores()
        #expect(engine.displacedSubtitles.streams == [2])

        func asked() async throws -> String {
            String(decoding: try await URLSession.shared.data(from: base.appendingPathComponent("asked")).0, as: UTF8.self)
        }
        #expect(try await asked() == "")
        let provider = try #require(engine.provider)
        for index in 0..<provider.segmentCount {
            #expect(provider.mediaSegment(at: index) != nil)
            provider.didServeMediaSegment(index: index, delivered: true)
        }
        let deadline = ContinuousClock.now + .seconds(20)
        while !engine.displacedSubtitles.isComplete, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        // The refused request and its repeat: nothing else ever went out there.
        let farRequests = "41943042-41943074 41943042-41943074"
        let requests = try await asked()
        #expect(requests == farRequests)

        func stored(_ stream: Int32) -> [String] {
            engine.subtitlePacketStore.entries(streamIndex: stream, from: 0, through: 60)
                .map { String(decoding: $0.payload.dropFirst(2), as: UTF8.self) }.filter { !$0.isEmpty }
        }
        #expect(stored(1) == ["near one", "near two", "near three"])
        #expect(stored(2) == Self.farLines)
        let served = engine.nativeStores(of: [2]).first?.store
        #expect(served?.cuesInWindow(start: 0, end: 60).map(\.text) == Self.farLines)

        // A store attached later, or a restarted producer, still has them.
        engine.attachAllNativeSubtitleStores()
        #expect(engine.nativeStores(of: [2]).first?.store.cuesInWindow(start: 0, end: 60).map(\.text) == Self.farLines)
        engine.requestRestart(at: 0)
        _ = provider.mediaSegment(at: 0)
        #expect(stored(2) == Self.farLines)
        let later = try await asked()
        #expect(later == farRequests)
    }
}
#endif
