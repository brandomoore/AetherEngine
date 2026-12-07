import AVFoundation

extension AetherEngine {
    /// A gain stage on the current output, never a reason to change the delivery route.
    public var supportsVideoVolumeGain: Bool {
        guard isSessionReady, playbackBackend != .audio else { return false }
        if softwareHost?.videoVolumeGain != nil { return true }
        return canMixVideoAudio && Self.videoMixLayout(audioTracks) != nil
    }

    /// Only an explicit viewer choice may replace native object playback with channel PCM.
    public var supportsSurroundVideoVolumeGain: Bool {
        canMixVideoAudio && audioDelivery == .streamCopy && surroundGainTrack != nil
    }

    private var surroundGainTrack: TrackInfo? {
        guard let track = audioTracks.first(where: { $0.id == activeAudioTrackIndex }),
              track.codec == "eac3", track.isAtmos, track.sampleRate > 0,
              (track.channels == 6 && ["5.1", "5.1(side)"].contains(track.channelLayout ?? "")
                || track.channels == 8 && track.channelLayout == "7.1") else { return nil }
        return track
    }

    public var isUsingSurroundVideoVolumeGain: Bool {
        guard surroundGainTrackID != nil, let item = videoGainItem else { return false }
        return item === currentAVPlayerItem && ownsVideoGainMix(item)
    }

    private var canMixVideoAudio: Bool {
        #if compiler(>=6.4)
        guard #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *),
              isSessionReady, playbackBackend != .audio,
              videoRoute == .loopback, audioDelivery == .streamCopy || audioDelivery == .bridged,
              let player = currentAVPlayer, !externalPlaybackHoldsThePicture,
              let item = player.currentItem, item === currentAVPlayerItem, item !== refusedVideoGainItem,
              item.audioMix == nil || item === videoGainItem && ownsVideoGainMix(item) else { return false }
        if case .unsupported = videoGainTap?.context.preparation { return false }
        return true
        #else
        return false
        #endif
    }

    // A track-mix tap requests a specific layout. Never make an object stream,
    // an unknown alternate, or a different speaker bed negotiate a new layout for gain.
    nonisolated static func videoMixLayout(_ tracks: [TrackInfo]) -> AudioChannelLayoutTag? {
        guard let first = tracks.first, first.sampleRate > 0,
              tracks.allSatisfy({ $0.channels == first.channels && $0.channelLayout == first.channelLayout &&
                  $0.sampleRate == first.sampleRate && !$0.isAtmos && !$0.isDTSX &&
                  ["aac", "ac3", "flac", "alac", "mp2", "mp3", "opus", "vorbis"].contains($0.codec)
              }) else { return nil }
        switch (first.channels, first.channelLayout) {
        case (1, nil), (1, "mono"), (2, "stereo"), (6, "5.1"), (8, "7.1"):
            return audioChannelLayoutTag(for: Int32(first.channels))
        default: return nil
        }
    }

    /// Linear amplitude: 1 means original samples; 4 means +300%. No seek or item reload.
    @discardableResult public func setVideoVolumeGain(_ amplitude: Float) -> Bool {
        guard (1...4).contains(amplitude) else { return false }
        if let stage = softwareHost?.videoVolumeGain {
            stage.set(amplitude)
            return true
        }
        guard supportsVideoVolumeGain, let item = currentAVPlayerItem else {
            if amplitude == 1 { clearVideoGainMix() }
            return false
        }
        guard let track = audioTracks.first, let layout = Self.videoMixLayout(audioTracks) else { return false }
        return setStreamingGain(amplitude, on: item, track: track, layout: layout, surround: false)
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
                                layout: audioChannelLayoutTag(for: Int32(track.channels)), surround: true)
    }

    private func setStreamingGain(_ amplitude: Float, on item: AVPlayerItem, track: TrackInfo,
                                  layout: AudioChannelLayoutTag, surround: Bool) -> Bool {
        if item !== videoGainItem { clearVideoGainMix() }
        if let stage = videoGainTap?.context.videoGain {
            stage.set(amplitude)
            return true
        }
        guard amplitude != 1 else { return true }
        guard let channelLayout = AVAudioChannelLayout(layoutTag: layout) else { return false }
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(track.sampleRate), channelLayout: channelLayout)
        let installation = UUID()
        guard let tap = NormalizationTap(gainDB: 0, videoFormat: format.formatDescription, onVideoFormatFailure: { [weak self, weak item] in
            Task { @MainActor in
                guard let self, let item, self.videoGainItem === item, self.videoGainInstallation == installation else { return }
                self.refuseVideoGain(on: item)
            }
        }),
              let stage = tap.context.videoGain else {
            refuseVideoGain(on: item)
            return false
        }

        stage.set(amplitude)
        surroundGainTrackID = surround ? track.id : nil
        videoGainInstallation = installation
        videoGainTap = tap
        videoGainItem = item
        item.audioMix = tap.audioMix(for: nil)
        return true
    }

    private func refuseVideoGain(on item: AVPlayerItem) {
        refusedVideoGainItem = item
        clearVideoGainMix()
        EngineLog.emit("[VideoGain] Streaming output refused the gain tap; leaving audio unchanged", category: .engine)
        onVideoVolumeGainUnavailable?()
    }

    private func ownsVideoGainMix(_ item: AVPlayerItem) -> Bool {
        guard let tap = videoGainTap?.tap, let params = item.audioMix?.inputParameters,
              params.count == 1 else { return false }
        return params[0].audioTapProcessor === tap
    }

    func clearVideoGainMix() {
        if let item = videoGainItem, ownsVideoGainMix(item) { item.audioMix = nil }
        videoGainItem = nil
        videoGainTap = nil
        surroundGainTrackID = nil
        videoGainInstallation = nil
    }
}
