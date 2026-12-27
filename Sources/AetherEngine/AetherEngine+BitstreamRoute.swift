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

    /// The active producer's IEC 61937 channel count after fallback, not the receiver's speaker layout.
    public var hdmiPassthroughCarrierChannels: Int? {
        isHDMIPassthroughActive ? sessionCarrierChannels : nil
    }

    private var sessionCarrierChannels: Int? {
        if let host = softwareHost, case .bitstream(_, let channels) = host.audioRoute { return channels }
        if let host = audioHost, case .bitstream(_, let channels) = host.audioRoute { return channels }
        return nil
    }

    var sessionSendsBitstream: Bool { sessionCarrierChannels != nil }

    func noteBitstreamOutput(hdmiOnly: Bool?) {
        guard loadedOptions.sendsAnyBitstream, !loadedOptions.isLive, hdmiOnly == false else { return }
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
        let policy = BitstreamPassthroughPolicy(codecs: loadedOptions.audioBitstreamPassthroughCodecs)
        return policy.candidate(for: track) != nil
    }

    func reconcileBitstreamRoute(reason: String) {
        guard loadedOptions.sendsAnyBitstream else { return }
        guard state != .loading, !bitstreamReanchorInFlight, !bitstreamPrepareInFlight else {
            bitstreamReconcileOwed = true
            return
        }
        bitstreamReconcileOwed = false
        if playbackBackend == .software { updateUpscalerHoldsSoftwarePath() }
        let sends = sessionSendsBitstream
        let candidate = bitstreamPassthroughCandidate()
        let stop = sends && (bitstreamWaitingForHDMI || !candidate)
        let returning = bitstreamWaitingForHDMI && takeBitstreamReturn(hdmiOnly: BitstreamOutput.lastKnownHDMIOnly)
        let start = returning || (!sends && bitstreamYieldedToSpeed && (desiredRate ?? 1) == 1)
        let retransport = sends && candidate && bitstreamTransportChangedUnderHost
        guard stop || start || retransport else { return }
        guard Self.audioDelayRecutIsPossible(state: state, isLive: isLive, liveWindow: liveWindow),
              sessionReloadRefusal == nil else {
            EngineLog.emit("[Passthrough] \(reason): would \(stop ? "stop" : retransport ? "move" : "start") the bursts, but this "
                           + "session cannot rebuild at the playhead; the next load decides", category: .engine)
            return
        }
        bitstreamYieldedToSpeed = stop && (desiredRate ?? 1) != 1
        bitstreamTransportChangedUnderHost = false
        let refused = bitstreamStepDownRefusals
        bitstreamStepDownRefusals = []
        let generation = loadGeneration
        bitstreamReanchorInFlight = true
        let goal = stop ? "decode" : retransport ? "send bursts on another transport" : "send bursts"
        EngineLog.emit("[Passthrough] \(reason): rebuilding at the playhead to \(goal)", category: .engine)
        Task { @MainActor in
            defer {
                self.bitstreamRefusedForRebuild = []
                self.bitstreamReanchorInFlight = false
                if self.bitstreamReconcileOwed { self.reconcileBitstreamRoute(reason: "after the rebuild") }
            }
            // Building an item before the audio server recovered failed instead of decoding (AE#1302).
            guard await self.waitForMediaServices(generation: generation), generation == self.loadGeneration,
                  Self.audioDelayRecutIsPossible(state: self.state, isLive: self.isLive, liveWindow: self.liveWindow),
                  self.sessionReloadRefusal == nil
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
            // The dying Remote IO may have asked for this same rebuild meanwhile.
            self.bitstreamTransportChangedUnderHost = false
            self.bitstreamRefusedForRebuild = refused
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

    /// Where an audio switch rebuilds: the software host when the host prefers it, when the new track goes
    /// as bursts (AE#1338), or when the AirPlay transcode no longer applies.
    nonisolated static func audioSwitchTargetsSoftwarePath(preferenceRoutesSoftware: Bool, switchSendsBitstream: Bool,
                                                           transcodeDropped: Bool) -> Bool {
        preferenceRoutesSoftware || switchSendsBitstream || transcodeDropped
    }

    /// Whether an audio switch on the native host should move to the software host because the new track
    /// goes to the receiver as bursts (AE#1338). Asks tvOS what `load` asks before it decides. Never for a
    /// picture only the native route shows (Dolby Vision the software path cannot represent), a live or
    /// transcoded session, or any session but a picture on the native host: the software host decides in
    /// its factory, and an audio-only session keeps its own host. The native item pauses before tvOS is
    /// asked, so the probe's session calls do not land under audio that is still playing.
    func audioSwitchTakesBitstream(to streamIndex: Int32?, onNativeVideoHost: Bool, transcodes: Bool) async -> Bool {
        guard onNativeVideoHost, !transcodes, loadedOptions.sendsAnyBitstream, !loadedOptions.isLive,
              let streamIndex, let track = audioTracks.first(where: { $0.id == Int(streamIndex) }) else { return false }
        let generation = loadGeneration
        await BitstreamOutput.refreshRoute()
        guard loadGeneration == generation, bitstreamPolicy.candidate(for: track) != nil else { return false }
        guard !VideoRoutingPolicy.softwarePathCannotRepresent(
            codecID: lastDetectedVideoCodec, dvProfile: routedDVProfile, dvBlCompatID: sourceDVBLCompatID,
            presentsDolbyVisionBaseLayer: false, opensProfile5: sourceOpensProfile5InSoftware) else {
            EngineLog.emit("[AetherEngine] bitstream passthrough: track \(streamIndex) stays decoded, the picture "
                           + "needs the native route", category: .engine)
            return false
        }
        nativeHost?.pause()
        // The load's answer stands: a paused AVPlayer can still hold its MAT link, which reads like the
        // setting, so asking again here would keep the AE#1302 case native.
        if bitstreamContinuousAudio == nil { await resolveBitstreamContinuousAudio() }
        guard loadGeneration == generation else { return false }
        await checkBitstreamTransport(for: bitstreamPolicy.candidate(for: track),
                                      sourceSampleRate: track.sampleRate > 0 ? track.sampleRate : 48_000)
        guard loadGeneration == generation, let codec = bitstreamPolicy.codec(for: track) else { return false }
        EngineLog.emit("[AetherEngine] bitstream passthrough: track \(streamIndex) goes as \(codec), the switch "
                       + "takes the software host (AE#1338)", category: .engine)
        return true
    }

    /// The first Remote IO failure rebuilds at the playhead; the second decodes this source.
    /// An interruption rebuilds when it ends. A reset or failure while media services are down
    /// rebuilds without counting. Reports from a retired host are dropped.
    func bitstreamOutputFailureReporter(for host: AnyObject) -> @Sendable (BurstOutputFailure) -> Void {
        let id = ObjectIdentifier(host)
        return { [weak self] failure in
            Task { @MainActor in self?.noteBitstreamOutputFailure(failure, from: id) }
        }
    }

    func noteBitstreamOutputFailure(_ failure: BurstOutputFailure, from host: ObjectIdentifier) {
        let current = softwareHost.map(ObjectIdentifier.init) ?? audioHost.map(ObjectIdentifier.init)
        guard current == host, sessionSendsBitstream, let source = trackLedgerSource else { return }
        if failure.kind == .interrupted {
            bitstreamRemoteIORetryOwed = true
            EngineLog.emit("[Passthrough] \(failure.reason); rebuilding when it ends", category: .engine)
            return
        }
        guard failure.counts, !mediaServicesAreDown else {
            bitstreamTransportChangedUnderHost = true
            reconcileBitstreamRoute(reason: "\(failure.reason), rebuilding")
            return
        }
        let count = Self.bitstreamFailureCount(after: bitstreamOutputFailures, on: source)
        bitstreamOutputFailures = (source, count)
        if count == 1 { bitstreamTransportChangedUnderHost = true }
        reconcileBitstreamRoute(reason: count == 1 ? "\(failure.reason), trying Remote IO again"
                                                   : "\(failure.reason) again, decoding this source")
    }

    /// The count after one more counted failure on `source`: up by one on the same source, 1 on another.
    nonisolated static func bitstreamFailureCount(after previous: (source: String, count: Int)?, on source: String) -> Int {
        previous?.source == source ? (previous?.count ?? 0) + 1 : 1
    }

    /// The interruption that took Remote IO ended: the bursts get a fresh one at the playhead.
    func settleBitstreamRetryAfterInterruption() {
        guard bitstreamRemoteIORetryOwed else { return }
        bitstreamRemoteIORetryOwed = false
        guard sessionSendsBitstream else { return }
        bitstreamTransportChangedUnderHost = true
        reconcileBitstreamRoute(reason: "the interruption that took Remote IO ended")
    }

    /// Whether Remote IO failed this source twice (`noteBitstreamOutputFailure`).
    var bitstreamOutputGaveUp: Bool {
        guard let failures = bitstreamOutputFailures else { return false }
        return failures.count >= 2 && failures.source == trackLedgerSource
    }
}
