import AVFoundation

extension AetherEngine {
    /// The audio-only host keeps its own AVPlayer for Now Playing. Do not
    /// publish it as a video surface just to attach a selected-track audio mix.
    public var nativeAudioOnlyPlayer: AVPlayer? {
        playbackBackend == .audio && audioAVPlayerActive ? audioAVPlayerHost?.avPlayer : nil
    }

    private var decodedGainOutput: AudioOutput? {
        softwareHost?.videoGainOutput ?? audioHost?.gainOutput
    }

    /// A gain stage on the current output, never a reason to change the delivery route.
    public var supportsVideoVolumeGain: Bool {
        guard isSessionReady else { return false }
        if decodedGainOutput != nil { return true }
        return canMixVideoAudio && spatialGainChoice == false && streamingFormat != nil
    }

    /// Only an explicit viewer choice may replace native object playback with channel PCM.
    public var supportsSurroundVideoVolumeGain: Bool {
        canMixVideoAudio && surroundGainTrack != nil
    }

    private var surroundGainTrack: TrackInfo? {
        guard let track = gainTrack, spatialGainChoice == true,
              streamingFormat != nil else { return nil }
        return track
    }

    private var gainTrack: TrackInfo? {
        Self.selectedGainTrack(audioTracks, active: activeAudioTrackIndex)
    }

    public var selectedSpatialGainTrackID: Int? {
        spatialGainChoice == true ? gainTrack?.id : nil
    }

    private var spatialGainChoice: Bool? {
        guard let track = gainTrack else { return nil }
        if let choice = Self.requiresSurroundChoice(track) { return choice }
        guard videoRoute == .loopback, let session = nativeVideoSession,
              session.activeAudioSourceStreamIndex == track.id else { return nil }
        // Stream-copy writes the selected track's dec3 into the local init segment.
        // Read it without opening the provider or probing other language tracks.
        if audioDelivery == .bridged { return false }
        guard audioDelivery == .streamCopy, let item = currentAVPlayerItem,
              let data = session.gainInitialization(at: item.currentTime().seconds + (isLive ? liveItemAxisOffsetSeconds : 0)) else { return nil }
        if gainInitJOC?.data != data {
            let box = data.withUnsafeBytes { SoftwareEAC3Passthrough.findBox("dec3", in: $0.bindMemory(to: UInt8.self)) }
            gainInitJOC = (data, box.flatMap { RemoteHLSStreamDescription.eac3JOC(dec3: $0) })
        }
        return gainInitJOC?.joc
    }

    private var streamingFormat: (layout: AudioChannelLayoutTag, rate: Int)? {
        guard let track = gainTrack else { return nil }
        let channels: Int, name: String?, rate: Int
        if videoRoute == .loopback {
            guard let session = nativeVideoSession, session.activeAudioSourceStreamIndex == track.id,
                  let served = session.servedGainFormat else { return nil }
            (channels, name, rate) = served
        } else {
            (channels, name, rate) = (track.channels, track.channelLayout, track.sampleRate)
        }
        guard let layout = Self.gainLayout(channels: channels, name: name), (0...768_000).contains(rate) else { return nil }
        // AVPlayer converts to the requested PCM rate; 48 kHz is a request, not a source format claim.
        return (layout, rate > 0 ? rate : 48_000)
    }

    nonisolated static func selectedGainTrack(_ tracks: [TrackInfo], active: Int?) -> TrackInfo? {
        if let active { return tracks.first { $0.id == active } }
        return tracks.count == 1 ? tracks.first : nil
    }

    public var appliedStreamingVideoGain: Float? { streamingGain?.appliedAmplitude }
    public var appliedSoftwareVideoGain: Float? { decodedGainOutput?.appliedVideoGain }
    public var hasStreamingVideoGainOutput: Bool { streamingGain != nil }

    private var canMixVideoAudio: Bool {
        guard isSessionReady, playbackBackend != .audio,
              ((videoRoute == .loopback && (audioDelivery == .streamCopy || audioDelivery == .bridged))
                  || (videoRoute == .remoteBypass && audioDelivery == .playerManaged)),
              let player = currentAVPlayer, !externalPlaybackHoldsThePicture,
              let item = player.currentItem, item === currentAVPlayerItem,
              !(item === refusedVideoGainItem && gainTrack?.id == refusedVideoGainTrackID),
              item.audioMix == nil else { return false }
        #if compiler(>=6.4)
        if #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *) { return true }
        #endif
        return (videoRoute == .remoteBypass && remoteHLSSubtitleProxy?.server.relay?.gainMedia != nil)
            || (videoRoute == .loopback && nativeVideoSession != nil && (!isLive || liveGainOffset != nil))
    }

    private var liveGainOffset: Double? {
        guard isLive, let host = nativeHost, liveItemAxisStatedGeneration == host.itemGeneration else { return nil }
        return liveItemAxisOffsetSeconds
    }

    nonisolated static func requiresSurroundChoice(_ track: TrackInfo) -> Bool? {
        if track.isAtmos || track.isDTSX || (track.codec == "truehd" && track.trueHDAtmos != .noAtmos)
            || track.profile?.localizedCaseInsensitiveContains("Atmos") == true { return true }
        guard track.codec == "eac3" else { return false }
        return track.eac3JOC ?? ((1...5).contains(track.channels) ? false : nil)
    }

    nonisolated static func gainLayout(channels: Int, name: String?) -> AudioChannelLayoutTag? {
        switch (channels, name) {
        case (1, "mono"), (2, "stereo"), (3, "2.1"), (4, "4.0"), (5, "5.0"), (5, "5.0(side)"),
             (6, "5.1"), (6, "5.1(side)"), (7, "6.1(back)"), (8, "7.1"):
            return audioChannelLayoutTag(for: Int32(channels))
        case (3, "3.0"): return kAudioChannelLayoutTag_MPEG_3_0_A
        case (4, "quad"): return kAudioChannelLayoutTag_Quadraphonic
        case (1, nil), (2, nil), (6, nil), (8, nil):
            return audioChannelLayoutTag(for: Int32(channels))
        default: return nil
        }
    }

    /// Linear amplitude: 1 means original samples; 4 means +300%. No seek or item reload.
    @discardableResult public func setVideoVolumeGain(_ amplitude: Float) -> Bool {
        guard (1...4).contains(amplitude) else { return false }
        if let output = decodedGainOutput {
            return output.setVideoGain(amplitude)
        }
        if amplitude == 1 { clearVideoGainMix(); return true }
        guard supportsVideoVolumeGain, let item = currentAVPlayerItem else { return false }
        guard let track = gainTrack, let format = streamingFormat else { return false }
        return setStreamingGain(amplitude, on: item, track: track, format: format)
    }

    /// At unity remove the mix itself so Apple can render the original spatial presentation again.
    @discardableResult public func setSurroundVideoVolumeGain(_ amplitude: Float) -> Bool {
        guard (1...4).contains(amplitude), supportsSurroundVideoVolumeGain,
              let item = currentAVPlayerItem, let track = surroundGainTrack, let format = streamingFormat else { return false }
        if amplitude == 1 {
            clearVideoGainMix()
            return true
        }
        return setStreamingGain(amplitude, on: item, track: track, format: format)
    }

    private func setStreamingGain(_ amplitude: Float, on item: AVPlayerItem, track: TrackInfo,
                                  format: (layout: AudioChannelLayoutTag, rate: Int)) -> Bool {
        if item !== videoGainItem || track.id != videoGainTrackID || videoGainLayout != format.layout
            || videoGainSampleRate != format.rate { clearVideoGainMix() }
        if let streamingGain {
            streamingGain.set(amplitude)
            return true
        }
        guard amplitude != 1 else { return true }
        guard let player = currentAVPlayer else { return false }
        let id = UUID()
        let changed: @MainActor () -> Void = { [weak self] in
            guard let self, self.videoGainInstallation == id else { return }
            self.onStreamingVideoGainChanged?()
        }
        let failed: @MainActor (String) -> Void = { [weak self, weak item] reason in
            guard let self, let item, self.videoGainInstallation == id else { return }
            self.refuseVideoGain(on: item, reason: reason)
        }
        let output: StreamingVideoGain?
        #if compiler(>=6.4)
        // Even a stream-copied multichannel track may yield no decoded audio
        // from AVPlayer. The local remux already has the selected mix.
        let useCache = Self.usesCachedMovieGain(route: videoRoute, live: isLive, delivery: audioDelivery,
                                                channels: Int(format.layout & 0xffff), spatial: spatialGainChoice == true)
        if #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *), !useCache {
            output = StreamingVideoGain(player: player, item: item, sampleRate: Double(format.rate),
                layout: format.layout, amplitude: amplitude, changed: changed, failed: failed)
        } else {
            output = remuxGain(player: player, item: item, format: format, amplitude: amplitude, changed: changed, failed: failed)
        }
        #else
        output = remuxGain(player: player, item: item, format: format, amplitude: amplitude, changed: changed, failed: failed)
        #endif
        guard let output else {
            refuseVideoGain(on: item, reason: "Unsupported audio format")
            return false
        }
        videoGainTrackID = track.id
        videoGainLayout = format.layout
        videoGainSampleRate = format.rate
        videoGainInstallation = id
        videoGainItem = item
        streamingGain = output
        return true
    }

    nonisolated static func usesCachedMovieGain(route: VideoRoute, live: Bool, delivery: AudioDelivery,
                                                channels: Int, spatial: Bool) -> Bool {
        guard route == .loopback, !live else { return false }
        return delivery == .bridged || (delivery == .streamCopy && (channels > 2 || spatial))
    }

    private func remuxGain(player: AVPlayer, item: AVPlayerItem, format: (layout: AudioChannelLayoutTag, rate: Int),
                           amplitude: Float, changed: @escaping @MainActor () -> Void,
                           failed: @escaping @MainActor (String) -> Void) -> StreamingVideoGain? {
        if videoRoute == .remoteBypass, let relay = remoteHLSSubtitleProxy?.server.relay, let media = relay.gainMedia {
            return LegacyHLSGainCursor.output(media: media, player: player, item: item, rate: format.rate,
                layout: format.layout, amplitude: amplitude, origin: relay.timelineOrigin ?? 0, changed: changed, failed: failed)
        }
        guard videoRoute == .loopback, let session = nativeVideoSession else { return nil }
        let timeline: RemuxGainSamples.Timeline
        if isLive {
            // Live fragments are stamped on the producer output clock. Each item's
            // first playlist states the fixed offset from its own zero to that clock.
            guard let offset = liveGainOffset else { return nil }
            timeline = .live(itemOffset: offset)
        } else {
            timeline = .onDemand(item, planOrigin: session.firstKeyframeSeconds, axis: presentationAxisMirror)
        }
        let samples = RemuxGainSamples(session: session, timeline: timeline, sampleRate: format.rate, layout: format.layout)
        return StreamingVideoGain(player: player, item: item, source: samples, sampleRate: Double(format.rate),
                                  amplitude: amplitude, changed: changed, failed: failed)
    }

    private func refuseVideoGain(on item: AVPlayerItem, reason: String) {
        refusedVideoGainItem = item
        refusedVideoGainTrackID = gainTrack?.id
        clearVideoGainMix()
        EngineLog.emit("[VideoGain] Restoring native audio: \(reason)", category: .engine)
        onVideoVolumeGainUnavailable?()
    }

    func clearVideoGainMix() {
        streamingGain?.stop()
        streamingGain = nil
        videoGainItem = nil
        videoGainTrackID = nil
        videoGainInstallation = nil
    }
}
