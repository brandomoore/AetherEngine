import AVFoundation

/// Gain on an AVPlayer item owned by the host. A progressive track uses the native audio graph;
/// HLS needs a clocked sample-buffer output. Neither path replaces the item or seeks.
@MainActor
public final class NativeItemVolumeGain {
    public let trackID: Int
    public let requiresSpatialChoice: Bool
    public var onChange: (@MainActor () -> Void)?
    public private(set) var refused = false
    private weak var player: AVPlayer?
    private let item: AVPlayerItem
    private let track: AVAssetTrack
    private let format: AVAudioFormat
    private let isHLS: Bool
    private var streaming: (any StreamingGainOutput)?
    private var tap: NormalizationTap?
    private var mix: AVAudioMix?
    private var installation: UUID?
    private var heardTap = false
    private var amplitude: Float = 1

    public static func read(player: AVPlayer, item: AVPlayerItem, isHLS: Bool) async throws -> NativeItemVolumeGain? {
        guard player.currentItem === item, item.status == .readyToPlay, !player.isExternalPlaybackActive,
              item.audioMix == nil, try await !item.asset.load(.hasProtectedContent) else { return nil }
        if isHLS {
            #if compiler(>=6.4)
            guard #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *) else { return nil }
            #else
            return nil
            #endif
        }
        func enabledAudio() -> [AVAssetTrack] {
            item.tracks.filter(\.isEnabled).compactMap(\.assetTrack).filter { $0.mediaType == .audio }
        }
        let audio = enabledAudio()
        guard audio.count == 1, let track = audio.first,
              let description = try await track.load(.formatDescriptions).first,
              let reading = RemoteHLSStreamDescription.audioReading(from: description, isEnabled: true, language: nil),
              let info = RemoteHLSStreamDescription.audioTracks([reading]).tracks.first,
              (1...768_000).contains(info.sampleRate),
              enabledAudio().map(\.trackID) == [track.trackID],
              player.currentItem === item, !Task.isCancelled else { return nil }
        let speakers: AVAudioChannelLayout?
        if let layout = CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: nil) {
            speakers = AVAudioChannelLayout(layout: layout)
        } else if [1, 2, 6, 8].contains(info.channels) {
            speakers = AVAudioChannelLayout(layoutTag: audioChannelLayoutTag(for: Int32(info.channels)))
        } else { return nil }
        guard let speakers, speakers.channelCount == info.channels else { return nil }
        return NativeItemVolumeGain(player: player, item: item, track: track, isHLS: isHLS,
                                    format: AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                        sampleRate: Double(info.sampleRate), interleaved: true, channelLayout: speakers),
                                    spatial: AetherEngine.requiresSurroundChoice(info))
    }

    private init(player: AVPlayer, item: AVPlayerItem, track: AVAssetTrack, isHLS: Bool,
                 format: AVAudioFormat, spatial: Bool) {
        self.player = player
        self.item = item
        self.track = track
        self.trackID = Int(track.trackID)
        self.format = format
        self.isHLS = isHLS
        self.requiresSpatialChoice = spatial
    }

    public var appliedAmplitude: Float? {
        streaming?.appliedAmplitude ?? (heardTap && mix != nil && item.audioMix === mix ? amplitude : nil)
    }

    @discardableResult public func set(_ level: Float, replacingSpatialAudio: Bool) -> Bool {
        guard (1...4).contains(level) else { return false }
        if level == 1 { stop(); return true }
        guard !refused, !requiresSpatialChoice || replacingSpatialAudio, let player,
              !player.isExternalPlaybackActive, player.currentItem === item, item.audioMix === mix else { return false }
        amplitude = level
        if let streaming { streaming.set(level); return true }
        if let tap { tap.context.videoGain?.set(level); return true }
        let id = UUID()
        installation = id
        let failed: @MainActor (String) -> Void = { [weak self] reason in
            guard let self, installation == id else { return }
            EngineLog.emit("[VideoGain] Restoring native audio: \(reason)", category: .engine)
            stop()
            refused = true
            onChange?()
        }
        if isHLS {
            #if compiler(>=6.4)
            if #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *) {
                streaming = StreamingVideoGain(player: player, item: item, format: format, amplitude: level,
                    changed: { [weak self] in self?.onChange?() }, failed: failed)
                return true
            }
            #endif
        } else if let tap = NormalizationTap(gainDB: 0, videoFormat: format.formatDescription,
            onVideoFormatFailure: { reason in Task { @MainActor in failed("Unsupported native PCM: \(reason)") } },
            onVideoSamples: { [weak self] in
                Task { @MainActor in
                    guard let self, self.installation == id else { return }
                    self.heardTap = true
                    self.onChange?()
                }
            }) {
            self.tap = tap
            tap.context.videoGain?.set(level)
            mix = tap.audioMix(for: track)
            item.audioMix = mix
            // AVPlayerItem copies the mix.
            mix = item.audioMix
            return true
        }
        failed("Native audio output unavailable")
        return false
    }

    public func stop() {
        installation = nil
        streaming?.stop()
        streaming = nil
        if mix != nil, item.audioMix === mix { item.audioMix = nil }
        mix = nil
        tap = nil
        heardTap = false
    }

    isolated deinit { stop() }
}
