import Foundation
import Testing
@testable import AetherEngine

/// A panel opens with a burst and then delivers in lumps, or serves a looping clip at download speed.
@Suite(.serialized, .timeLimit(.minutes(3)))
@MainActor
struct LiveBurstCushionTests {
    // MARK: - Burst cushion & stall escalation

    @Test func test_joinsRingFast_onlyAHostCushionOrASegmentedSourceDecidesOtherwise() {
        #expect(SoftwarePlaybackHost.joinsRingFast(liveFastJoin: true, isSegmented: false, edgeCushionSeconds: nil))
        #expect(!SoftwarePlaybackHost.joinsRingFast(liveFastJoin: false, isSegmented: false, edgeCushionSeconds: nil))
        #expect(!SoftwarePlaybackHost.joinsRingFast(liveFastJoin: true, isSegmented: true, edgeCushionSeconds: nil))
        #expect(!SoftwarePlaybackHost.joinsRingFast(liveFastJoin: true, isSegmented: false, edgeCushionSeconds: 4))
    }

    @Test func test_ringStallEscalation_disabledWhileBurstCushionGovernsRebuffering() {
        // Active burst cushion (including 0s capped cushion): repeated stalls never increment stallCount
        // and both resume lead and pump target remain unescalated.
        for cushion in [0.0, 6.0] {
            var stalls = 0
            for _ in 0..<5 {
                stalls = SoftwarePlaybackHost.nextRingStallCount(
                    current: stalls, fastRingJoin: true, steadyLeadReached: true, cushionSeconds: cushion)
                #expect(stalls == 0)
                #expect(SoftwarePlaybackHost.ringResumeLeadSeconds(
                    fastRingJoin: true, cushionSeconds: cushion, stallCount: stalls) == nil)
                #expect(SoftwarePlaybackHost.ringTargetLeadSeconds(
                    fastRingJoin: true, cushionSeconds: cushion, stallCount: stalls) == AudioLookaheadPolicy.targetLeadSeconds)
            }
        }

        // Without a cushion, repeated stalls escalate resume lead (2 -> 4 -> 6 -> 8 s) and pump target (4 -> 6 -> 8 -> 10 s).
        var stalls = 0
        let expectedResumes = [2.0, 4.0, 6.0, 8.0, 8.0]
        let expectedTargets = [4.0, 6.0, 8.0, 10.0, 10.0]
        for (expectedResume, expectedTarget) in zip(expectedResumes, expectedTargets) {
            stalls = SoftwarePlaybackHost.nextRingStallCount(
                current: stalls, fastRingJoin: true, steadyLeadReached: true, cushionSeconds: nil)
            #expect(SoftwarePlaybackHost.ringResumeLeadSeconds(
                fastRingJoin: true, cushionSeconds: nil, stallCount: stalls) == expectedResume)
            #expect(SoftwarePlaybackHost.ringTargetLeadSeconds(
                fastRingJoin: true, cushionSeconds: nil, stallCount: stalls) == expectedTarget)
        }

        // Once a burst cushion takes over after prior stalls, further stalls freeze stallCount and keep target at base.
        var priorStalls = 2
        for _ in 0..<3 {
            priorStalls = SoftwarePlaybackHost.nextRingStallCount(
                current: priorStalls, fastRingJoin: true, steadyLeadReached: true, cushionSeconds: 6.0)
            #expect(priorStalls == 2)
            #expect(SoftwarePlaybackHost.ringResumeLeadSeconds(
                fastRingJoin: true, cushionSeconds: 6.0, stallCount: priorStalls) == nil)
            #expect(SoftwarePlaybackHost.ringTargetLeadSeconds(
                fastRingJoin: true, cushionSeconds: 6.0, stallCount: priorStalls) == AudioLookaheadPolicy.targetLeadSeconds)
        }

        // Non-fast-join and pre-steady-lead stalls do not increment stallCount.
        #expect(SoftwarePlaybackHost.nextRingStallCount(
            current: 0, fastRingJoin: false, steadyLeadReached: true, cushionSeconds: nil) == 0)
        #expect(SoftwarePlaybackHost.nextRingStallCount(
            current: 0, fastRingJoin: true, steadyLeadReached: false, cushionSeconds: nil) == 0)
        #expect(SoftwarePlaybackHost.ringResumeLeadSeconds(
            fastRingJoin: false, cushionSeconds: nil, stallCount: 4) == nil)
        #expect(SoftwarePlaybackHost.ringTargetLeadSeconds(
            fastRingJoin: false, cushionSeconds: nil, stallCount: 4) == AudioLookaheadPolicy.targetLeadSeconds)
    }

    // MARK: - Session

    private func load(_ data: Data, reads: ProbeTestBox<Int>) async throws -> AetherEngine {
        let engine = try AetherEngine()
        var options = LoadOptions(isLive: true, autoplay: false, preferredDecodePath: .software)
        options.liveFastJoin = true
        options.softwareDVRRetention = .init(
            startupMaximumBytes: 48 << 20, playbackCushionBytes: 48 << 20, playbackCushionSeconds: 16,
            promotionWindowSeconds: 1_800)
        let reader = ProbeRecordingReader(data: data, chunkSize: 4_096, afterRead: { reads.update { $0 += 4_096 } })
        try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
        return engine
    }

    /// 32 s of media at download speed: the picture starts at once, never moves, and the rest stays unread.
    @Test func test_sourceAtDownloadSpeed_keepsThePictureAndStaysNearRealTime() async throws {
        let data = try LongGOPTransportStreamFixture.data()
        let reads = ProbeTestBox(0)
        let engine = try await load(data, reads: reads)
        defer { engine.stop() }
        let host = try #require(engine.softwareHost)
        #expect(host.directLiveReadAheadForTesting == nil)
        engine.play()
        try await Task.sleep(for: .seconds(4))
        #expect(engine.errorInfo == nil)
        #expect(!host.isRebuffering)
        #expect((host.clockRateForTesting ?? 0) > 0)
        #expect(host.videoRendererForTesting.takeCadence().handedOver > 0)
        // Per-host ring check rather than process-global EngineLogCapture, which sees sibling suites' evictions.
        #expect(host.dvrRingFirstSeqForTesting == 0)
        let readSeconds = 32 * Double(reads.value) / Double(data.count)
        #expect(readSeconds < 26, "read \(readSeconds) s of media in 4 s")
        #expect(readSeconds > 8, "the burst is the cushion")
    }

    @Test func fastJoinReadsPastTheCushionForLateAudio() async throws {
        let data = try LiveAudioProgramFixture.program(audio: [257], mark: 0xF0, silent: (257, 0, 18))
        let engine = try await load(Data(data), reads: ProbeTestBox(0))
        defer { engine.stop() }
        let host = try #require(engine.softwareHost)
        engine.play()
        let started = try await waitFor(upTo: .seconds(10)) { (host.clockRateForTesting ?? 0) > 0 }
        #expect(started)
        #expect(engine.errorInfo == nil)
        #expect(host.videoRendererForTesting.takeCadence().handedOver > 0)
    }

    /// The burst has landed before the host plays, as after a load that waits for its view. All of it stays
    /// the cushion, and promotion lets the rest in.
    @Test func test_burstLandedBeforePlay_isKept_andPromotionReadsOn() async throws {
        let data = try LongGOPTransportStreamFixture.data()
        let reads = ProbeTestBox(0)
        let log = EngineLogCapture()
        let engine = try await load(data, reads: reads)
        defer { engine.stop(); log.end() }
        let host = try #require(engine.softwareHost)
        func readSeconds() -> Double { 32 * Double(reads.value) / Double(data.count) }
        try await waitFor { readSeconds() > 10 || engine.errorInfo != nil }
        engine.play()
        try await waitFor { (host.clockRateForTesting ?? 0) > 0 || engine.errorInfo != nil }
        #expect(engine.errorInfo == nil)
        #expect(log.matching("live join placed").isEmpty)
        #expect(engine.promoteSoftwareLiveDVR())
        try await waitFor { readSeconds() > 28 || engine.errorInfo != nil }
        #expect(engine.errorInfo == nil)
    }
}
