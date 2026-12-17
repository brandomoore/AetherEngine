import AVFoundation

@MainActor
protocol StreamingGainOutput: AnyObject, Sendable {
    var appliedAmplitude: Float? { get }
    var nativeVolume: Float? { get }
    func setVolume(_ volume: Float)
    func set(_ amplitude: Float)
    func stop()
}

// The captured PCM is immutable; only the serial feeder invokes enqueue.
struct StreamingGainPacket: @unchecked Sendable {
    let start: Double
    let count: Int
    let restarted: Bool
    let render: (Int, Float, VideoVolumeGain, (CMSampleBuffer) -> Void) -> Bool
}

protocol StreamingGainSamples: AnyObject, Sendable {
    var itemOutput: AVPlayerItemOutput? { get }
    func next(at itemSeconds: Double) throws -> StreamingGainPacket?
    func reset()
}

/// Use the item clock to detect stalls, not as a new speed command on every
/// hardware clock adjustment. A timed setRate also moves the audio playhead.
struct StreamingGainClock {
    private var lastRate: Float?

    mutating func anchorRate(playerRate: Float, effectiveRate: Float, drift: Double) -> Float? {
        let speed: Float = effectiveRate == 0 ? 0 : playerRate
        guard speed != lastRate || abs(drift) > 0.040 else { return nil }
        lastRate = speed
        return speed
    }
}

/// AVPlayer keeps the picture and the master clock. Preroll decoded audio alongside
/// native playback before silencing just the native player's audio.
@MainActor
final class StreamingVideoGain: StreamingGainOutput {
    private let item: AVPlayerItem
    private let feeder: StreamingGainFeeder
    private nonisolated(unsafe) var jumpObserver: NSObjectProtocol?
    private var mixObserver: NSKeyValueObservation?
    private var preparation: Task<Void, Never>?

    var nativeVolume: Float? { feeder.queue.sync { feeder.nativeVolume } }
    var appliedAmplitude: Float? { feeder.queue.sync { feeder.appliedAmplitude } }
    var queuedAudioEnd: Double? { feeder.queue.sync { feeder.queuedUntil } }

    #if compiler(>=6.4)
    @available(iOS 27, tvOS 27, macOS 27, visionOS 27, *)
    convenience init?(player: AVPlayer, item: AVPlayerItem, sampleRate: Double, layout: AudioChannelLayoutTag,
          amplitude: Float, changed: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String) -> Void) {
        guard let channels = AVAudioChannelLayout(layoutTag: layout) else { return nil }
        self.init(player: player, item: item, format: AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate, interleaved: true, channelLayout: channels),
            amplitude: amplitude, changed: changed, failed: failed)
    }

    @available(iOS 27, tvOS 27, macOS 27, visionOS 27, *)
    convenience init(player: AVPlayer, item: AVPlayerItem, format: AVAudioFormat,
         amplitude: Float, changed: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String) -> Void) {
        self.init(player: player, item: item, source: PlayerGainSamples(format), sampleRate: format.sampleRate,
                  amplitude: amplitude, changed: changed, failed: failed)
    }
    #endif

    init(player: AVPlayer, item: AVPlayerItem, source: any StreamingGainSamples, sampleRate: Double,
         amplitude: Float, changed: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String) -> Void,
         prepareSource: (@MainActor () async throws -> Void)? = nil) {
        let feeder = StreamingGainFeeder(player: player, item: item, source: source, sampleRate: sampleRate,
            amplitude: amplitude, changed: changed, failed: failed)
        self.item = item
        self.feeder = feeder
        jumpObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification,
            object: item, queue: nil) { [weak feeder] _ in
            guard let feeder else { return }
            feeder.queue.async { feeder.source.reset(); feeder.resetQueue() }
        }
        mixObserver = item.observe(\.audioMix, options: [.new]) { [weak feeder] _, change in
            guard let feeder, change.newValue.flatMap({ $0 }) != nil else { return }
            feeder.queue.async { feeder.refuse("Playback audio mix changed") }
        }
        if source.itemOutput != nil || prepareSource != nil {
            preparation = Task {
                do {
                    let protected = try await item.asset.load(.hasProtectedContent)
                    guard !Task.isCancelled else { return }
                    guard !protected else {
                        feeder.queue.async { feeder.refuse("Protected playback") }
                        return
                    }
                    try await prepareSource?()
                    guard !Task.isCancelled else { return }
                    if let output = source.itemOutput { item.add(output) }
                    feeder.queue.async { feeder.pump() }
                } catch {
                    guard !Task.isCancelled else { return }
                    feeder.queue.async { feeder.refuse("Could not verify playback protection") }
                }
            }
        } else {
            feeder.queue.async { feeder.pump() }
        }
    }

    func set(_ amplitude: Float) {
        feeder.queue.sync { feeder.amplitude = amplitude; feeder.awaitingSelection = false }
    }

    func suspendForSelection() {
        feeder.queue.sync {
            feeder.awaitingSelection = true
            feeder.resetQueue()
        }
    }
    func setVolume(_ volume: Float) { feeder.queue.sync { feeder.setVolume(volume) } }

    func stop() {
        guard let jumpObserver else { return }
        NotificationCenter.default.removeObserver(jumpObserver)
        self.jumpObserver = nil
        preparation?.cancel()
        preparation = nil
        mixObserver = nil
        feeder.queue.sync { feeder.stop() }
        if let output = feeder.source.itemOutput, item.outputs.contains(output) { item.remove(output) }
    }

    deinit {
        guard let jumpObserver else { return }
        NotificationCenter.default.removeObserver(jumpObserver)
        preparation?.cancel()
        let cleanup: @MainActor @Sendable () -> Void = { [feeder, item] in
            feeder.queue.sync { feeder.stop() }
            if let output = feeder.source.itemOutput, item.outputs.contains(output) { item.remove(output) }
        }
        if Thread.isMainThread { MainActor.assumeIsolated { cleanup() } }
        else { Task { @MainActor in cleanup() } }
    }

    #if compiler(>=6.4)
    @available(iOS 27, tvOS 27, macOS 27, visionOS 27, *)
    nonisolated static func copyBoosted(_ input: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>,
        format: CMAudioFormatDescription, gain: VideoVolumeGain, skip: Int) -> CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>? {
        StreamingGainFeeder.copyBoosted(input, format: format, gain: gain, skip: skip)
    }
    #endif
}

#if compiler(>=6.4)
@available(iOS 27, tvOS 27, macOS 27, visionOS 27, *)
private final class PlayerGainSamples: StreamingGainSamples, @unchecked Sendable {
    let output: AVPlayerItemSampleBufferOutput
    let format: AVAudioFormat
    var itemOutput: AVPlayerItemOutput? { output }
    init(_ format: AVAudioFormat) {
        self.format = format
        let config = AVPlayerItemSampleBufferOutputAudioConfiguration()
        config.requestedAudioFormat = format.formatDescription
        output = AVPlayerItemSampleBufferOutput(configuration: config)
    }
    func reset() {}
    func next(at itemSeconds: Double) -> StreamingGainPacket? {
        guard let result = output.nextAvailableSampleBuffer() else { return nil }
        let sample = result.sampleBuffer
        return StreamingGainPacket(start: sample.withUnsafeSampleBuffer { $0.outputPresentationTimeStamp.seconds },
            count: sample.sampleCount, restarted: result.sequenceWasRestarted) { [format] skip, _, gain, consume in
            guard let pcm = StreamingVideoGain.copyBoosted(sample, format: format.formatDescription, gain: gain,
                                                           skip: skip) else { return false }
            pcm.withUnsafeSampleBuffer { consume($0) }
            return true
        }
    }
}
#endif

/// All mutable state and renderer operations after construction belong to `queue`.
/// UI work must not hold up the only producer of audible samples after handoff.
private final class StreamingGainFeeder: @unchecked Sendable {
    let queue = DispatchQueue(label: "AetherEngine.streaming-gain", qos: .userInitiated)
    private let item: AVPlayerItem
    private weak var player: AVPlayer?
    let source: any StreamingGainSamples
    let sampleRate: Double
    private let renderer = AVSampleBufferAudioRenderer()
    private let sync = AVSampleBufferRenderSynchronizer()
    private let gain = VideoVolumeGain()
    var amplitude: Float
    var awaitingSelection = false
    private var enqueuedAmplitude: Float?
    private var stopped = false
    private var firstPTS: Double?
    private(set) var queuedUntil: Double?
    private var clock = StreamingGainClock()
    private var lastItemTime: Double?
    private var firstBuffer = true
    private var lastData = ContinuousClock.now
    private var waitingForClockSince: ContinuousClock.Instant?
    #if DEBUG
    private var loggedHandoff = false
    private var clockUpdates = 0
    private func noteHandoff(_ reason: String) {
        guard !loggedHandoff, nativeVolume != nil else { return }
        loggedHandoff = true
        EngineLog.emit("[VideoGain] \(reason); playhead=\(item.currentTime().seconds) tail=\(queuedUntil ?? .nan) renderer=\(sync.currentTime().seconds) rate=\(sync.rate)", category: .engine)
    }
    #endif
    private let changed: @MainActor () -> Void
    private let failed: @MainActor (String) -> Void

    private(set) var nativeVolume: Float?
    var appliedAmplitude: Float? { nativeVolume == nil ? nil : enqueuedAmplitude }

    init(player: AVPlayer, item: AVPlayerItem, source: any StreamingGainSamples, sampleRate: Double,
          amplitude: Float, changed: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String) -> Void) {
        self.source = source
        self.sampleRate = sampleRate
        self.player = player
        self.item = item
        self.changed = changed
        self.failed = failed
        self.amplitude = amplitude
        gain.set(amplitude)
        renderer.isMuted = true
        renderer.allowedAudioSpatializationFormats = .multichannel
        AudioRatePolicy.apply(to: renderer)
        sync.delaysRateChangeUntilHasSufficientMediaData = false
        sync.addRenderer(renderer)
    }

    func pump() {
        guard !stopped, let delay = feed() else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.pump() }
    }

    private func notifyChange() {
        Task { @MainActor [changed] in changed() }
    }

    func refuse(_ reason: String) {
        guard !stopped else { return }
        stop()
        Task { @MainActor [failed] in failed(reason) }
    }

    func setVolume(_ volume: Float) {
        if nativeVolume != nil { nativeVolume = volume; renderer.volume = volume }
        else { player?.volume = volume }
    }

    private func restoreNative() {
        renderer.isMuted = true
        if let nativeVolume {
            player?.volume = nativeVolume
            self.nativeVolume = nil
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        restoreNative()
        source.reset()
        sync.rate = 0
        renderer.flush()
    }

    func resetQueue() {
        guard !stopped else { return }
        #if DEBUG
        noteHandoff("Audio queue reset")
        #endif
        let wasActive = nativeVolume != nil
        restoreNative()
        renderer.flush()
        firstPTS = nil
        queuedUntil = nil
        clock = StreamingGainClock()
        enqueuedAmplitude = nil
        if wasActive { notifyChange() }
    }

    private func feed() -> DispatchTimeInterval? {
        if awaitingSelection { return .milliseconds(15) }
        guard let player, player.currentItem === item, !player.isExternalPlaybackActive,
              item.status != .failed, renderer.status != .failed,
              source.itemOutput.map({ item.outputs.contains($0) }) != false else {
            refuse("Playback route or renderer changed")
            return nil
        }
        guard let base = item.timebase else { return waitForClock() }
        let hostClock = CMClockGetHostTimeClock()
        let hostTime = CMClockGetTime(hostClock)
        let time = CMSyncConvertTime(hostTime, from: hostClock, to: base)
        let now = time.seconds
        let rate = Float(CMTimebaseGetEffectiveRate(base))
        let playerRate = player.rate
        guard now.isFinite, now >= 0 else { return waitForClock() }
        guard rate.isFinite, rate >= 0, playerRate.isFinite, playerRate >= 0 else {
            refuse("Unsupported playback clock")
            return nil
        }
        if waitingForClockSince != nil {
            waitingForClockSince = nil
            lastData = .now
        }
        // Compare both clocks at the same instant, even if this worker was descheduled.
        let drift = CMSyncConvertTime(hostTime, from: hostClock, to: sync.timebase).seconds - now
        if let speed = clock.anchorRate(playerRate: playerRate, effectiveRate: rate, drift: drift) {
            sync.setRate(speed, time: time, atHostTime: hostTime)
            #if DEBUG
            clockUpdates += 1
            if clockUpdates <= 6 || clockUpdates.isMultiple(of: 30) {
                EngineLog.emit("[VideoGain] anchor #\(clockUpdates) speed=\(speed) effective=\(rate)"
                    + " drift=\(drift) lead=\((queuedUntil ?? now) - now)", category: .engine)
            }
            #endif
        }
        let muted = nativeVolume == nil || player.isMuted
        if renderer.isMuted != muted { renderer.isMuted = muted }

        // A seek may move outside the queued range before the output delivers its
        // restart marker. Never leave pre-seek audio running across that jump.
        if now < (lastItemTime ?? now) - 0.04 || queuedUntil.map({ now > $0 + 0.4 }) == true {
            source.reset()
            resetQueue()
        }
        lastItemTime = now
        if let end = queuedUntil, rate > 0, nativeVolume != nil, end - now < 0.045 * Double(rate) {
            #if DEBUG
            noteHandoff("Low queued audio")
            #endif
            restoreNative()
            notifyChange()
        }
        if let first = firstPTS, let end = queuedUntil, appliedAmplitude == nil,
           renderer.status == .rendering, first <= now + 1 / sampleRate, end - now >= 0.14 * max(1, Double(rate)) {
            nativeVolume = player.volume
            renderer.volume = player.volume
            player.volume = 0
            renderer.isMuted = player.isMuted
            notifyChange()
        }
        let packet: StreamingGainPacket?
        do {
            packet = (queuedUntil ?? -.infinity) < now + 0.28 * max(1, Double(rate)) && renderer.isReadyForMoreMediaData
                ? try source.next(at: now) : nil
        } catch {
            let detail = (error as? RemuxGainSamples.Failure)?.rawValue ?? "\((error as NSError).domain)/\((error as NSError).code)"
            refuse("Could not decode the selected audio: \(detail)")
            return nil
        }
        if let packet {
            if packet.restarted && !firstBuffer {
                resetQueue()
                lastData = .now
            }
            firstBuffer = false
            if packet.count == 0 { return .milliseconds(5) }
            let start = packet.start
            guard start.isFinite else { refuse("Invalid audio timestamp"); return nil }
            if let tail = queuedUntil, start - tail > 1.5 / sampleRate {
                #if DEBUG
                noteHandoff("Noncontiguous audio at \(start)")
                #endif
                resetQueue()
            }
            let end = start + Double(packet.count) / sampleRate
            // Drop expired or overlapping frames without replaying earlier audio.
            let floor = max(now, queuedUntil ?? -.infinity)
            guard end > floor else { return .milliseconds(1) }
            let skip = Int(min(Double(packet.count), max(0, (floor - start) * sampleRate).rounded()))
            guard skip < packet.count else { return .milliseconds(1) }
            let level = amplitude
            gain.set(level)
            guard packet.render(skip, level, gain, renderer.enqueue) else {
                refuse("Decoded PCM does not match the requested speaker format")
                return nil
            }
            let old = appliedAmplitude
            enqueuedAmplitude = level
            if old != appliedAmplitude { notifyChange() }
            if firstPTS == nil { firstPTS = start + Double(skip) / sampleRate }
            queuedUntil = end
            lastData = .now
            return .nanoseconds(0)
        }
        if rate == 0 { lastData = .now }
        // A missing run or a stalled provider can become playable on the same
        // item. Native audio is in charge; back off rather than blacklist it.
        if nativeVolume == nil, ContinuousClock.now - lastData > .seconds(3) { return .milliseconds(150) }
        return .milliseconds(rate == 0 ? 80 : 15)
    }

    // A ready live item can still have an unanchored timebase during preroll.
    // Keep native audio in charge until its item clock is usable.
    private func waitForClock() -> DispatchTimeInterval? {
        if waitingForClockSince == nil {
            waitingForClockSince = .now
            source.reset()
            resetQueue()
        }
        return .milliseconds(80)
    }

    /// Never mutate the decoder's shared storage. Preserve any supplied speaker
    /// layout; when AVFoundation supplies only the requested ASBD, use the
    /// corresponding standard AudioUnit mono/stereo/5.1/7.1 layout.
    #if compiler(>=6.4)
    @available(iOS 27, tvOS 27, macOS 27, visionOS 27, *)
    static func copyBoosted(_ input: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>,
                            format: CMAudioFormatDescription, gain: VideoVolumeGain, skip: Int)
        -> CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>? {
        input.withUnsafeSampleBuffer { sample in
            guard let desc = sample.formatDescription,
                  let actual = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
                  let expected = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  actual.mFormatID == expected.mFormatID, actual.mFormatFlags == expected.mFormatFlags,
                  actual.mSampleRate == expected.mSampleRate, actual.mChannelsPerFrame == expected.mChannelsPerFrame,
                  actual.mBytesPerFrame == expected.mBytesPerFrame, actual.mBitsPerChannel == 32,
                  let data = sample.dataBuffer, skip >= 0, skip < sample.numSamples,
                  sample.numSamples <= Int(expected.mSampleRate),
                  data.dataLength == sample.numSamples * Int(expected.mBytesPerFrame) else { return nil }
            let frames = sample.numSamples - skip, channels = Int(expected.mChannelsPerFrame)
            let outputFormat = CMAudioFormatDescriptionGetChannelLayout(desc, sizeOut: nil) == nil ? format : desc
            let seconds = sample.outputPresentationTimeStamp.seconds + Double(skip) / expected.mSampleRate
            var samples = [Float](repeating: 0, count: frames * channels)
            return samples.withUnsafeMutableBufferPointer { values in
                guard let first = values.baseAddress,
                      CMBlockBufferCopyDataBytes(data, atOffset: skip * Int(expected.mBytesPerFrame),
                                                 dataLength: values.count * 4, destination: first) == noErr else { return nil }
                gain.process(first, frames: frames, channels: channels, rate: expected.mSampleRate)
                return .init(audioDataBuffer: CMReadOnlyDataBlockBuffer(Data(buffer: values)),
                             formatDescription: outputFormat, sampleCount: frames,
                             presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: Int32(expected.mSampleRate)))
            }
        }
    }
    #endif
}
