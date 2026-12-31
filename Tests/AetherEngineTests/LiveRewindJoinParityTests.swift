import Foundation
import Testing
@testable import AetherEngine

/// A preview that can be promoted to rewind must join and recover like one that cannot: the ring replaces
/// `DirectLiveAudioReadAhead`, so anything it does more slowly is a cost of rewind on every channel change.
@Suite(.serialized, .timeLimit(.minutes(3)))
@MainActor
struct LiveRewindJoinParityTests {
    enum Route: String, CaseIterable, Sendable { case direct, rewindReady }

    private static func options(_ route: Route) -> LoadOptions {
        var options = LoadOptions(isLive: true, autoplay: false, preferredDecodePath: .software)
        options.liveFastJoin = true
        if route == .rewindReady {
            options.softwareDVRRetention = .init(
                startupMaximumBytes: 48 << 20, playbackCushionBytes: 48 << 20, playbackCushionSeconds: 16,
                promotionWindowSeconds: 1_800)
        }
        return options
    }

    /// Delivers a second of media at once, then real time, like a panel that holds little of the channel.
    private static func pacedReader(_ data: Data, mediaSeconds: Double = 32) -> ProbeRecordingReader {
        let chunk = 4_096
        let bytesPerSecond = Double(data.count) / mediaSeconds
        let progress = ProbeTestBox((bytes: 0.0, startedAt: 0.0))
        let cancelled = ProbeTestBox(false)
        return ProbeRecordingReader(data: data, chunkSize: chunk, afterRead: {
            let now = ProcessInfo.processInfo.systemUptime
            progress.update {
                if $0.startedAt == 0 { $0.startedAt = now }
                $0.bytes += Double(chunk)
            }
            let due = progress.value.startedAt + progress.value.bytes / bytesPerSecond - 1
            while !cancelled.value, ProcessInfo.processInfo.systemUptime < due { Thread.sleep(forTimeInterval: 0.005) }
        }, afterCancel: { cancelled.update { $0 = true } })
    }

    /// Seconds from the load call to the first picture handed to the renderer with the clock running.
    private func secondsToPicture(_ route: Route, data: Data) async throws -> Double {
        let engine = try AetherEngine()
        defer { engine.stop() }
        let start = ProcessInfo.processInfo.systemUptime
        try await engine.load(source: .custom(Self.pacedReader(data), formatHint: "mpegts"), options: Self.options(route))
        let host = try #require(engine.softwareHost)
        #expect((host.directLiveReadAheadForTesting != nil) == (route == .direct))
        engine.play()
        try await waitFor {
            engine.errorInfo != nil
                || (host.videoRendererForTesting.takeCadence().handedOver > 0
                    && (host.clockRateForTesting ?? 0) > 0)
        }
        try #require(engine.errorInfo == nil)
        return ProcessInfo.processInfo.systemUptime - start
    }

    /// Alternates the routes so machine load falls on both, from a keyframe and from the middle of a GOP.
    @Test(arguments: [0.0, 0.3])
    func test_timeToPicture_rewindReadyJoin_matchesDirectJoin(startFraction: Double) async throws {
        let whole = try LongGOPTransportStreamFixture.data()
        let data = Data(whole.dropFirst(Int(Double(whole.count) * startFraction) / 188 * 188))
        var samples: [Route: [Double]] = [:]
        for _ in 0..<5 {
            for route in Route.allCases { samples[route, default: []].append(try await secondsToPicture(route, data: data)) }
        }
        let direct = samples[.direct]!.sorted(), ready = samples[.rewindReady]!.sorted()
        print("LIVE_JOIN_PARITY start=\(startFraction) direct=\(direct.map { String(format: "%.3f", $0) }) "
            + "rewindReady=\(ready.map { String(format: "%.3f", $0) })")
        #expect(ready[2] <= direct[2] + 0.1, "rewind-ready median \(ready[2]) s, direct \(direct[2]) s")
    }

    /// The cushion grows across stalls on both routes, and promotion neither reopens the source nor stops playback.
    @Test(arguments: Route.allCases)
    func test_repeatedStalls_growTheCushion_andPromotionKeepsPlaying(route: Route) async throws {
        let gates = [ProbeTestGate(), ProbeTestGate()]
        let data = try LongGOPTransportStreamFixture.data()
        let thresholds = [data.count / 5 / 4_096, data.count * 2 / 5 / 4_096]
        let reads = ProbeTestBox(0)
        let reader = ProbeRecordingReader(data: data, chunkSize: 4_096, afterRead: {
            reads.update { $0 += 1 }
            if reads.value == thresholds[0] { gates[0].wait() } else if reads.value == thresholds[1] { gates[1].wait() }
        }, afterCancel: { gates.forEach { $0.open() } })
        let engine = try AetherEngine()
        let log = EngineLogCapture()
        defer { gates.forEach { $0.open() }; engine.stop(); log.end() }
        try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: Self.options(route))
        let host = try #require(engine.softwareHost)
        engine.setRate(2)
        engine.play()
        // A gap this long can also read as a source that delivers in bursts, whose cushion is measured, not doubled.
        for (index, targets) in [["target=2.0s"], ["target=4.0s", "s ahead)"]].enumerated() {
            func pauses() -> [String] { log.matching("[SWHost]").filter { $0.contains("pausing clock") } }
            try await waitFor { (host.isRebuffering && pauses().count > index) || engine.errorInfo != nil }
            try #require(engine.errorInfo == nil)
            let pause = try #require(pauses().last)
            #expect(targets.contains { pause.contains($0) }, "\(pause)")
            gates[index].open()
        }
        try await waitFor { !host.isRebuffering || engine.errorInfo != nil }
        #expect(engine.errorInfo == nil)
        guard route == .rewindReady else { return }

        let seeks = reader.seeks.count
        #expect(engine.promoteSoftwareLiveDVR())
        let shown = host.videoRendererForTesting.takeCadence().handedOver
        try await waitFor { host.videoRendererForTesting.takeCadence().handedOver > shown || engine.errorInfo != nil }
        #expect(engine.errorInfo == nil)
        #expect(engine.softwareHost === host)
        #expect(reader.seeks.count == seeks)
        #expect((host.clockRateForTesting ?? 0) > 0)
    }
}
