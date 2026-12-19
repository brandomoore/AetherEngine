import Foundation

/// A passthrough session whose conditions change mid-playback. Bursts only survive at speed 1, on an HDMI
/// route, at the transport's rate: a speed change, a move to AirPods or a session that comes back at
/// another rate would play them as noise. Each rebuilds at the playhead, where `bitstreamPolicy` decides
/// again, the way a shaping change does. Until the rebuild lands, `AudioOutput` keeps stretched bursts
/// silent.
extension AetherEngine {

    /// The current renderer is configured for IEC 61937 output. This does not
    /// confirm that a downstream TV or receiver accepted or decoded the signal.
    public var isHDMIPassthroughActive: Bool {
        isSessionReady && sessionSendsBitstream && !bitstreamWaitingForHDMI
            && !bitstreamReanchorInFlight && (desiredRate ?? 1) == 1
    }

    /// Whether the audio playing now leaves as IEC 61937 bursts.
    var sessionSendsBitstream: Bool {
        if let host = softwareHost, case .bitstream = host.audioRoute { return true }
        if let host = audioHost, case .bitstream = host.audioRoute { return true }
        return false
    }

    func noteBitstreamOutput(hdmiOnly: Bool?) {
        guard loadedOptions.audioBitstreamPassthrough, !loadedOptions.isLive, hdmiOnly == false else { return }
        if sessionSendsBitstream {
            // Mute the departing renderer, not the volume remembered by its replacement.
            softwareHost?.volume = 0
            audioHost?.volume = 0
        }
        bitstreamWaitingForHDMI = true
    }

    /// Consume a real non-HDMI excursion once. The silent lead-in itself can cause
    /// empty routes and HDMI configuration changes, which must never arm a retry.
    func takeBitstreamReturn(hdmiOnly: Bool?) -> Bool {
        guard bitstreamWaitingForHDMI, hdmiOnly == true, (desiredRate ?? 1) == 1 else { return false }
        bitstreamWaitingForHDMI = false
        guard !sessionSendsBitstream, !loadedOptions.isLive, !loadedOptions.audioShaping.isActive,
              loadedOptions.nativeSourcePlaybackRange == nil, videoRoute != .remoteBypass,
              let track = bitstreamTrack(audioSourceStreamIndex: nil) else { return false }
        let policy = BitstreamPassthroughPolicy(enabled: true, lossless: loadedOptions.audioBitstreamPassthroughLossless)
        return policy.candidate(for: track) != nil
    }

    func reconcileBitstreamRoute(reason: String) {
        guard loadedOptions.audioBitstreamPassthrough else { return }
        guard state != .loading, !bitstreamReanchorInFlight, !bitstreamPrepareInFlight else {
            bitstreamReconcileOwed = true
            return
        }
        bitstreamReconcileOwed = false
        let sends = sessionSendsBitstream
        let stop = sends && (bitstreamWaitingForHDMI || !bitstreamPassthroughCandidate())
        let returning = bitstreamWaitingForHDMI && takeBitstreamReturn(hdmiOnly: BitstreamOutput.hdmiOnly)
        let start = returning || (!sends && bitstreamYieldedToSpeed && (desiredRate ?? 1) == 1)
        guard stop || start else { return }
        guard Self.audioDelayRecutIsPossible(state: state, isLive: isLive, liveWindow: liveWindow),
              sessionReloadRefusal == nil else {
            EngineLog.emit("[Passthrough] \(reason): would \(stop ? "stop" : "start") the bursts, but this "
                           + "session cannot rebuild at the playhead; the next load decides", category: .engine)
            return
        }
        bitstreamYieldedToSpeed = stop && (desiredRate ?? 1) != 1
        bitstreamReanchorInFlight = true
        let generation = loadGeneration
        EngineLog.emit("[Passthrough] \(reason): rebuilding at the playhead to \(stop ? "decode" : "send bursts")",
                       category: .engine)
        Task { @MainActor in
            defer {
                self.bitstreamReanchorInFlight = false
                if self.bitstreamReconcileOwed { self.reconcileBitstreamRoute(reason: "after the rebuild") }
            }
            guard generation == self.loadGeneration,
                  Self.audioDelayRecutIsPossible(state: self.state, isLive: self.isLive, liveWindow: self.liveWindow)
            else { return }
            if returning {
                self.bitstreamCheckedTransports.removeAll()
                self.bitstreamContinuousAudio = nil
                await self.resolveBitstreamContinuousAudio()
                guard generation == self.loadGeneration, self.bitstreamPolicy.enabled,
                      let track = self.bitstreamTrack(audioSourceStreamIndex: nil) else { return }
                await self.checkBitstreamTransport(for: self.bitstreamPolicy.candidate(for: track),
                                                  sourceSampleRate: track.sampleRate > 0 ? track.sampleRate : 48_000)
                guard generation == self.loadGeneration, self.bitstreamPassthroughCandidate() else { return }
            }
            do {
                if returning, self.isCustomSource, self.videoRoute == .loopback {
                    // A retained reader otherwise keeps the backend chosen on the wireless route.
                    _ = try await self.reloadAtCurrentPosition { $0.preferredDecodePath = .software }
                } else {
                    try await self.reloadAtCurrentPosition()
                }
            } catch {
                EngineLog.emit("[Passthrough] rebuild for \(reason) did not finish: \(error)", category: .engine)
            }
        }
    }
}
