import Testing
@testable import AetherEngine

/// F4: the renderer paths rewrite their channel preference when the route's maximum changes. The
/// notification exists on iOS and tvOS only; the tests drive the reaction with injected session values.
@Suite("F4: output channel count change")
@MainActor
struct ChannelCountChangeTests {
    @Test("one HDMI return per wireless excursion, not per output configuration notification")
    func receiverReturn() throws {
        let player = try engine()
        defer { player.stop() }
        var options = LoadOptions()
        options.audioBitstreamPassthrough = true
        player.setLoadedOptionsForTesting(options)
        player.audioTracks = [.init(id: 2, name: "Mix", codec: "eac3", language: nil, isDefault: true)]
        player.activeAudioTrackIndex = 2
        player.noteBitstreamOutput(hdmiOnly: nil)
        #expect(!player.takeBitstreamReturn(hdmiOnly: true))
        player.noteBitstreamOutput(hdmiOnly: false)
        #expect(!player.takeBitstreamReturn(hdmiOnly: false))
        #expect(!player.takeBitstreamReturn(hdmiOnly: nil))
        player.desiredRate = 1.5
        #expect(!player.takeBitstreamReturn(hdmiOnly: true))
        player.desiredRate = 1
        #expect(player.takeBitstreamReturn(hdmiOnly: true))
        player.noteBitstreamOutput(hdmiOnly: true)
        #expect(!player.takeBitstreamReturn(hdmiOnly: true))
        player.noteBitstreamOutput(hdmiOnly: false)
        player.stop()
        #expect(!player.bitstreamWaitingForHDMI)
    }

    @Test("returning to HDMI only retries an eligible, opted-in track")
    func receiverEligibility() throws {
        let player = try engine()
        defer { player.stop() }
        for (codec, enabled, lossless, live, expected) in [
            ("truehd", true, false, false, false), ("truehd", true, true, false, true),
            ("ac3", false, false, false, false), ("dts", true, false, true, false),
            ("aac", true, true, false, false), ("dts", true, false, false, true)
        ] {
            var options = LoadOptions()
            options.audioBitstreamPassthrough = enabled
            options.audioBitstreamPassthroughLossless = lossless
            options.isLive = live
            player.setLoadedOptionsForTesting(options)
            player.audioTracks = [.init(id: 4, name: "Mix", codec: codec, language: nil, isDefault: true)]
            player.activeAudioTrackIndex = 4
            player.noteBitstreamOutput(hdmiOnly: false)
            #expect(player.takeBitstreamReturn(hdmiOnly: true) == expected)
        }
    }


    private func engine(software: Bool = true) throws -> AetherEngine {
        let engine = try AetherEngine()
        if software { engine.softwareHost = SoftwarePlaybackHost(videoGravity: .resizeAspect) }
        return engine
    }

    @Test("the preference is the source count capped by what the route can output")
    func preferenceMath() {
        #expect(preferredOutputChannels(sourceChannels: 8, maxOutput: 8) == 8)
        #expect(preferredOutputChannels(sourceChannels: 8, maxOutput: 2) == 2)
        #expect(preferredOutputChannels(sourceChannels: 2, maxOutput: 8) == 2)
        #expect(preferredOutputChannels(sourceChannels: nil, maxOutput: 6) == 6)
    }

    @Test("a 7.1 receiver switching to 2.0 speakers lowers the preference, and back")
    func routeFlips() {
        #expect(AetherEngine.channelPreferenceTarget(preferredNow: 8, sourceChannels: 8, maxOutput: 2) == 2)
        #expect(AetherEngine.channelPreferenceTarget(preferredNow: 2, sourceChannels: 8, maxOutput: 8) == 8)
    }

    @Test("an unchanged preference is not rewritten, so a repeated notification ends at the first no-op")
    func repeatedNotificationsAreNoOps() {
        var preferred = 8
        var writes = 0
        for _ in 0..<5 {
            if let wanted = AetherEngine.channelPreferenceTarget(preferredNow: preferred, sourceChannels: 8, maxOutput: 2) {
                preferred = wanted
                writes += 1
            }
        }
        #expect(writes == 1)
    }

    @Test("a stereo source is never presented as 8 channels, even on a 7.1 route")
    func stereoSourceStaysStereo() {
        #expect(AetherEngine.channelPreferenceTarget(preferredNow: 2, sourceChannels: 2, maxOutput: 8) == nil)
    }

    @Test("an unknown source follows the route maximum, as activation does")
    func unknownSource() {
        #expect(AetherEngine.channelPreferenceTarget(preferredNow: 2, sourceChannels: nil, maxOutput: 6) == 6)
    }

    @Test("only renderer paths own the preference")
    func ownership() throws {
        let native = try AetherEngine()
        defer { native.stop() }
        #expect(!native.ownsChannelPreference)
        let sw = try engine()
        defer { sw.stop() }
        #expect(sw.ownsChannelPreference)
        // A host that owns activation owns the route-change preference with it.
        sw.rendererAudioSessionActivationEnabled = false
        #expect(!sw.ownsChannelPreference)
    }
}
