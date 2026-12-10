import AVFoundation

extension AetherEngine {
    /// A gain stage on the current output, never a reason to change the delivery route.
    public var supportsVideoVolumeGain: Bool {
        guard isSessionReady, playbackBackend != .audio else { return false }
        if softwareHost?.videoGainOutput != nil { return true }
        return canMixVideoAudio && gainTrack.flatMap(Self.videoMixLayout) != nil
    }

    /// Only an explicit viewer choice may replace native object playback with channel PCM.
    public var supportsSurroundVideoVolumeGain: Bool {
        canMixVideoAudio && surroundGainTrack != nil
    }

    private var surroundGainTrack: TrackInfo? {
        guard let track = gainTrack, Self.requiresSurroundChoice(track),
              Self.channelLayout(for: track) != nil else { return nil }
        return track
    }

    private var gainTrack: TrackInfo? {
        Self.selectedGainTrack(audioTracks, active: activeAudioTrackIndex)
    }

    /// The selected track can move to live PCM gain with one playhead-preserving reload.
    /// Never change a receiver's picture, stop a recording, or move an unrepresentable source.
    public var videoGainReloadTrack: TrackInfo? {
        guard isSessionReady, videoRoute == .loopback, canSeek, sessionReloadRefusal == nil,
              !externalPlaybackHoldsThePicture, activeRecording == nil,
              audioDelivery == .streamCopy || audioDelivery == .bridged,
              !supportsVideoVolumeGain, !supportsSurroundVideoVolumeGain,
              let track = gainTrack, !Self.requiresSurroundChoice(track) else { return nil }
        var proposed = loadedOptions
        proposed.preferredDecodePath = .software
        return decodePathRefusal(for: proposed) == nil ? track : nil
    }

    nonisolated static func selectedGainTrack(_ tracks: [TrackInfo], active: Int?) -> TrackInfo? {
        if let active { return tracks.first { $0.id == active } }
        return tracks.count == 1 ? tracks.first : nil
    }

    public var appliedStreamingVideoGain: Float? { streamingGain?.appliedAmplitude }
    public var appliedSoftwareVideoGain: Float? { softwareHost?.videoGainOutput?.appliedVideoGain }
    public var hasStreamingVideoGainOutput: Bool { streamingGain != nil }

    private var canMixVideoAudio: Bool {
        #if compiler(>=6.4)
        guard #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *),
              isSessionReady, playbackBackend != .audio,
              ((videoRoute == .loopback && (audioDelivery == .streamCopy || audioDelivery == .bridged))
                  || (videoRoute == .remoteBypass && audioDelivery == .playerManaged)),
              let player = currentAVPlayer, !externalPlaybackHoldsThePicture,
              let item = player.currentItem, item === currentAVPlayerItem,
              !(item === refusedVideoGainItem && gainTrack?.id == refusedVideoGainTrackID),
              item.audioMix == nil else { return false }
        return true
        #else
        return false
        #endif
    }

    nonisolated static func requiresSurroundChoice(_ track: TrackInfo) -> Bool {
        track.isAtmos || track.isDTSX || (track.codec == "truehd" && track.trueHDAtmos != .noAtmos)
            || track.profile?.localizedCaseInsensitiveContains("Atmos") == true
            || (track.codec == "eac3" && track.channels >= 6)
    }

    nonisolated static func videoMixLayout(_ track: TrackInfo) -> AudioChannelLayoutTag? {
        requiresSurroundChoice(track) ? nil : channelLayout(for: track)
    }

    private nonisolated static func channelLayout(for track: TrackInfo) -> AudioChannelLayoutTag? {
        guard [1, 2, 6, 8].contains(track.channels) else { return nil }
        return audioChannelLayoutTag(for: Int32(track.channels))
    }

    /// Linear amplitude: 1 means original samples; 4 means +300%. No seek or item reload.
    @discardableResult public func setVideoVolumeGain(_ amplitude: Float) -> Bool {
        guard (1...4).contains(amplitude) else { return false }
        if let output = softwareHost?.videoGainOutput {
            return output.setVideoGain(amplitude)
        }
        if amplitude == 1 { clearVideoGainMix(); return true }
        guard supportsVideoVolumeGain, let item = currentAVPlayerItem else { return false }
        guard let track = gainTrack, let layout = Self.videoMixLayout(track) else { return false }
        return setStreamingGain(amplitude, on: item, track: track, layout: layout)
    }

    /// At unity remove the mix itself so Apple can render the original spatial presentation again.
    @discardableResult public func setSurroundVideoVolumeGain(_ amplitude: Float) -> Bool {
        guard (1...4).contains(amplitude), supportsSurroundVideoVolumeGain,
              let item = currentAVPlayerItem, let track = surroundGainTrack else { return false }
        if amplitude == 1 {
            clearVideoGainMix()
            return true
        }
        return setStreamingGain(amplitude, on: item, track: track,
                                layout: audioChannelLayoutTag(for: Int32(track.channels)))
    }

    private func setStreamingGain(_ amplitude: Float, on item: AVPlayerItem, track: TrackInfo,
                                  layout: AudioChannelLayoutTag) -> Bool {
        if item !== videoGainItem || track.id != videoGainTrackID { clearVideoGainMix() }
        if let streamingGain {
            streamingGain.set(amplitude)
            return true
        }
        guard amplitude != 1 else { return true }
        #if compiler(>=6.4)
        guard #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *), let player = currentAVPlayer else { return false }
        let id = UUID()
        let rate = track.sampleRate > 0 ? track.sampleRate : 48_000
        guard let output = StreamingVideoGain(player: player, item: item, sampleRate: Double(rate),
                                              layout: layout, amplitude: amplitude, changed: { [weak self] in
            guard let self, self.videoGainInstallation == id else { return }
            self.onStreamingVideoGainChanged?()
        }, failed: { [weak self, weak item] reason in
            guard let self, let item, self.videoGainInstallation == id else { return }
            self.refuseVideoGain(on: item, reason: reason)
        }) else {
            refuseVideoGain(on: item, reason: "Unsupported audio format")
            return false
        }
        videoGainTrackID = track.id
        videoGainInstallation = id
        videoGainItem = item
        streamingGain = output
        return true
        #else
        return false
        #endif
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
