import AVFoundation
import ObjectiveC

/// Gain on an AVPlayer item owned by the host. A progressive track uses the native audio graph;
/// HLS needs a clocked sample-buffer output. Neither path replaces the item or seeks.
@MainActor
public final class NativeItemVolumeGain {
    nonisolated static var needsLegacyMedia: Bool {
        if #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *) { return false }
        return true
    }

    private static var association: UInt8 = 0
    private static let streamingOwners = NSMapTable<AVPlayerItem, NativeItemVolumeGain>.weakToWeakObjects()

    static func setPlaybackVolume(_ volume: Float, on player: AVPlayer) {
        if let item = player.currentItem, let output = streamingOwners.object(forKey: item)?.streaming {
            output.setVolume(volume)
        } else {
            player.volume = volume
        }
    }
    private final class RelayOwner {
        let relay: RemoteHLSSubtitleProxy.Prepared
        init(_ relay: RemoteHLSSubtitleProxy.Prepared) { self.relay = relay }
        deinit { relay.tearDown() }
    }
    private final class RepairedMedia {
        let relay: HLSOriginRelay
        init(_ relay: HLSOriginRelay) { self.relay = relay }
        deinit { relay.stop() }
    }

    public static func prepareGain(on asset: AVURLAsset, progressive url: URL) {
        guard needsLegacyMedia, HLSOriginRelay.originKey(for: url) != nil else { return }
        objc_setAssociatedObject(asset, &association, AVURLAsset(url: url), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    public static func prepareGain(on asset: AVURLAsset, origin: URL, playlist: Data,
                                   initializationURL: URL, initialization: Data) {
        guard needsLegacyMedia, HLSOriginRelay.originKey(for: origin) != nil else { return }
        let media = LegacyHLSGainMedia(repairedInitialization: (initializationURL, initialization))
        let relay = HLSOriginRelay(gainMedia: media)
        relay.allow(origin)
        media.observe(playlist: String(decoding: playlist, as: UTF8.self), url: asset.url, base: origin)
        objc_setAssociatedObject(asset, &association, RepairedMedia(relay), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// Keep the native HLS item and its adaptive rendition choice. The relay
    /// lives exactly as long as the asset, including while AVPlayer retains it.
    public static func makeHLSAsset(url: URL, httpHeaders: [String: String] = [:]) -> AVURLAsset? {
        guard needsLegacyMedia, HLSOriginRelay.originKey(for: url) != nil,
              let relay = RemoteHLSSubtitleProxy.relayOnly(originURL: url, httpHeaders: httpHeaders,
                                                           timelineOrigin: nil, captureAudio: true,
                                                           proxied: EngineNetwork.keepsFromAVPlayer(url)) else {
            return nil
        }
        let external = HLSLocalServer.localActiveIPAddress().flatMap {
            AirPlayPlaylistDecision.receiverURL(base: relay.masterURL, lanIP: $0, playlist: .master)
        }
        let asset = AVURLAsset(url: external ?? relay.masterURL)
        objc_setAssociatedObject(asset, &association, RelayOwner(relay), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return asset
    }

    private static func legacyMedia(of item: AVPlayerItem) -> LegacyHLSGainMedia? {
        let owner = objc_getAssociatedObject(item.asset, &association)
        return (owner as? RelayOwner)?.relay.server.relay?.gainMedia ?? (owner as? RepairedMedia)?.relay.gainMedia
    }

    public static func isHLS(_ item: AVPlayerItem) -> Bool {
        guard let asset = item.asset as? AVURLAsset else { return false }
        return objc_getAssociatedObject(asset, &association) != nil
            || RemoteHLSMediaSelection.isKnownLivePlaylist(asset.url)
            || (asset.url.isFileURL && asset.url.pathExtension.lowercased() == "movpkg"
                && (try? asset.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)
    }
    public private(set) var trackID: Int
    public private(set) var requiresSpatialChoice: Bool
    public var onChange: (@MainActor () -> Void)?
    public private(set) var refused = false
    private weak var player: AVPlayer?
    private let item: AVPlayerItem
    private var track: AVAssetTrack
    private let format: AVAudioFormat
    private let isHLS: Bool
    private var streaming: (any StreamingGainOutput)?
    private var tap: NormalizationTap?
    private var mix: AVAudioMix?
    private var removeMix: (@MainActor @Sendable () -> Void)?
    private var installation: UUID?
    private var heardTap = false
    private var amplitude: Float = 1

    public static func read(player: AVPlayer, item: AVPlayerItem, isHLS: Bool,
                            progressiveTrack: AVAssetTrack? = nil) async throws -> NativeItemVolumeGain? {
        legacyMedia(of: item)?.followRenditions(of: item)
        guard player.currentItem === item, item.status == .readyToPlay, !player.isExternalPlaybackActive,
              item.audioMix == nil, try await !item.asset.load(.hasProtectedContent) else { return nil }
        let isHLS = isHLS || legacyMedia(of: item) != nil
        if isHLS && needsLegacyMedia && objc_getAssociatedObject(item.asset, &association) == nil { return nil }
        func enabledAudio() -> [AVAssetTrack] {
            item.tracks.filter(\.isEnabled).compactMap(\.assetTrack).filter { $0.mediaType == .audio }
        }
        if let progressiveTrack, isHLS || progressiveTrack.asset !== item.asset || progressiveTrack.mediaType != .audio { return nil }
        let audio = enabledAudio()
        guard let track = progressiveTrack ?? (audio.count == 1 ? audio.first : nil),
              let description = try await track.load(.formatDescriptions).first,
              let reading = RemoteHLSStreamDescription.audioReading(from: description, isEnabled: true, language: nil),
              let info = RemoteHLSStreamDescription.audioTracks([reading]).tracks.first,
              let spatial = AetherEngine.requiresSurroundChoice(info),
              (1...768_000).contains(info.sampleRate),
              progressiveTrack != nil || enabledAudio().map(\.trackID) == [track.trackID],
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
                                    spatial: spatial)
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

    /// An HLS seek can replace AVAssetTrack identities without replacing the
    /// item's decoded output. Return audio to the player while checking the
    /// new selection, but keep the native sample sequence attached.
    public func suspendForSelection() -> Bool {
        guard !Self.needsLegacyMedia, isHLS, let output = streaming as? StreamingVideoGain else { return false }
        output.suspendForSelection()
        return true
    }

    public func adoptSelection(_ next: NativeItemVolumeGain) -> Bool {
        guard !refused, streaming != nil, item === next.item, isHLS, next.isHLS,
              !Self.needsLegacyMedia, format == next.format else { return false }
        track = next.track
        trackID = next.trackID
        requiresSpatialChoice = next.requiresSpatialChoice
        return true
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
            defer {
                if streaming != nil { Self.streamingOwners.setObject(self, forKey: item) }
            }
            #if compiler(>=6.4)
            if #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *) {
                streaming = StreamingVideoGain(player: player, item: item, format: format, amplitude: level,
                    changed: { [weak self] in self?.onChange?() }, failed: failed)
                return true
            }
            #endif
            if let original = objc_getAssociatedObject(item.asset, &Self.association) as? AVURLAsset,
               let layout = format.channelLayout?.layoutTag {
                streaming = LegacyProgressiveGainCursor.output(original: original, player: player, item: item,
                    format: format, layout: layout, amplitude: level, changed: { [weak self] in self?.onChange?() }, failed: failed)
                return true
            }
            if let media = Self.legacyMedia(of: item), let layout = format.channelLayout?.layoutTag {
                streaming = LegacyHLSGainCursor.output(media: media, player: player, item: item, rate: Int(format.sampleRate),
                    layout: layout, amplitude: level, changed: { [weak self] in self?.onChange?() }, failed: failed)
                return true
            }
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
            removeMix = { [item, mix] in
                if let mix, item.audioMix === mix { item.audioMix = nil }
            }
            return true
        }
        failed("Native audio output unavailable")
        return false
    }

    public func stop() {
        installation = nil
        streaming?.stop()
        streaming = nil
        removeMix?()
        removeMix = nil
        mix = nil
        tap = nil
        heardTap = false
    }

    deinit {
        let cleanup: @MainActor @Sendable () -> Void = { [streaming, removeMix] in
            streaming?.stop()
            removeMix?()
        }
        if Thread.isMainThread { MainActor.assumeIsolated { cleanup() } }
        else { Task { @MainActor in cleanup() } }
    }
}
