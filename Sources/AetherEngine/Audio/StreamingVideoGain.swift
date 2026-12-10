import AVFoundation

@MainActor
protocol StreamingGainOutput: AnyObject {
    var appliedAmplitude: Float? { get }
    var nativeVolume: Float? { get }
    func setVolume(_ volume: Float)
    func set(_ amplitude: Float)
    func stop()
}

#if compiler(>=6.4)
/// AVPlayer keeps the picture and the master clock. Preroll decoded audio alongside
/// native playback before silencing just the native player's audio.
@available(iOS 27, tvOS 27, macOS 27, visionOS 27, *)
@MainActor
final class StreamingVideoGain: StreamingGainOutput {
    private let item: AVPlayerItem
    private let feeder: StreamingGainFeeder
    private var jumpObserver: NSObjectProtocol?
    private var mixObserver: NSKeyValueObservation?

    var nativeVolume: Float? { feeder.queue.sync { feeder.nativeVolume } }
    var appliedAmplitude: Float? { feeder.queue.sync { feeder.appliedAmplitude } }
    var queuedAudioEnd: Double? { feeder.queue.sync { feeder.queuedUntil } }

    convenience init?(player: AVPlayer, item: AVPlayerItem, sampleRate: Double, layout: AudioChannelLayoutTag,
          amplitude: Float, changed: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String) -> Void) {
        guard let channels = AVAudioChannelLayout(layoutTag: layout) else { return nil }
        self.init(player: player, item: item, format: AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate, interleaved: true, channelLayout: channels),
            amplitude: amplitude, changed: changed, failed: failed)
    }

    init(player: AVPlayer, item: AVPlayerItem, format: AVAudioFormat,
         amplitude: Float, changed: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String) -> Void) {
        let feeder = StreamingGainFeeder(player: player, item: item, format: format,
            amplitude: amplitude, changed: changed, failed: failed)
        self.item = item
        self.feeder = feeder
        item.add(feeder.output)
        jumpObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification,
            object: item, queue: nil) { [weak feeder] _ in
            guard let feeder else { return }
            feeder.queue.async { feeder.resetQueue() }
        }
        mixObserver = item.observe(\.audioMix, options: [.new]) { [weak feeder] _, change in
            guard let feeder, change.newValue.flatMap({ $0 }) != nil else { return }
            feeder.queue.async { feeder.refuse("Playback audio mix changed") }
        }
        feeder.queue.async { feeder.pump() }
    }

    func set(_ amplitude: Float) { feeder.queue.sync { feeder.amplitude = amplitude } }
    func setVolume(_ volume: Float) { feeder.queue.sync { feeder.setVolume(volume) } }

    func stop() {
        guard let jumpObserver else { return }
        NotificationCenter.default.removeObserver(jumpObserver)
        self.jumpObserver = nil
        mixObserver = nil
        feeder.queue.sync { feeder.stop() }
        if item.outputs.contains(feeder.output) { item.remove(feeder.output) }
    }

    isolated deinit { stop() }

    nonisolated static func copyBoosted(_ input: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>,
        format: CMAudioFormatDescription, gain: VideoVolumeGain, skip: Int) -> CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>? {
        StreamingGainFeeder.copyBoosted(input, format: format, gain: gain, skip: skip)
    }
}

/// All mutable state and renderer operations after construction belong to `queue`.
/// UI work must not hold up the only producer of audible samples after handoff.
@available(iOS 27, tvOS 27, macOS 27, visionOS 27, *)
private final class StreamingGainFeeder: @unchecked Sendable {
    let queue = DispatchQueue(label: "AetherEngine.streaming-gain", qos: .userInitiated)
    private let item: AVPlayerItem
    private weak var player: AVPlayer?
    private let format: AVAudioFormat
    let output: AVPlayerItemSampleBufferOutput
    private let renderer = AVSampleBufferAudioRenderer()
    private let sync = AVSampleBufferRenderSynchronizer()
    private let gain = VideoVolumeGain()
    var amplitude: Float
    private var enqueuedAmplitude: Float?
    private var stopped = false
    private var firstPTS: Double?
    private(set) var queuedUntil: Double?
    private var lastRate: Float?
    private var firstBuffer = true
    private var lastData = ContinuousClock.now
    private var waitingForClockSince: ContinuousClock.Instant?
    private let changed: @MainActor () -> Void
    private let failed: @MainActor (String) -> Void

    private(set) var nativeVolume: Float?
    var appliedAmplitude: Float? { nativeVolume == nil ? nil : enqueuedAmplitude }

    init(player: AVPlayer, item: AVPlayerItem, format: AVAudioFormat,
          amplitude: Float, changed: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String) -> Void) {
        self.format = format
        self.player = player
        self.item = item
        self.changed = changed
        self.failed = failed
        self.amplitude = amplitude
        gain.set(amplitude)
        let config = AVPlayerItemSampleBufferOutputAudioConfiguration()
        config.requestedAudioFormat = format.formatDescription
        output = AVPlayerItemSampleBufferOutput(configuration: config)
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
        sync.rate = 0
        renderer.flush()
    }

    func resetQueue() {
        guard !stopped else { return }
        let wasActive = nativeVolume != nil
        restoreNative()
        renderer.flush()
        firstPTS = nil
        queuedUntil = nil
        lastRate = nil
        enqueuedAmplitude = nil
        if wasActive { notifyChange() }
    }

    private func feed() -> DispatchTimeInterval? {
        guard let player, player.currentItem === item, !player.isExternalPlaybackActive,
              item.status != .failed, renderer.status != .failed, item.outputs.contains(output) else {
            refuse("Playback route or renderer changed")
            return nil
        }
        guard let base = item.timebase else { return waitForClock() }
        let time = CMTimebaseGetTime(base)
        let now = time.seconds
        let rate = Float(CMTimebaseGetEffectiveRate(base))
        guard now.isFinite, now >= 0 else { return waitForClock() }
        guard rate.isFinite, rate >= 0 else {
            refuse("Unsupported playback clock")
            return nil
        }
        if waitingForClockSince != nil {
            waitingForClockSince = nil
            lastData = .now
        }
        let drift = abs(sync.currentTime().seconds - now)
        if rate != lastRate || drift > 0.040 {
            sync.setRate(rate, time: time)
            lastRate = rate
        }
        let muted = nativeVolume == nil || player.isMuted
        if renderer.isMuted != muted { renderer.isMuted = muted }

        // A seek may move outside the queued range before the output delivers its
        // restart marker. Never leave pre-seek audio running across that jump.
        if let end = queuedUntil, now < end - 1 || now > end + 0.4 {
            resetQueue()
        }
        if let end = queuedUntil, rate > 0, nativeVolume != nil, end - now < 0.045 * Double(rate) {
            restoreNative()
            notifyChange()
        }
        if let first = firstPTS, let end = queuedUntil, appliedAmplitude == nil,
           renderer.status == .rendering, first <= now, end - now >= 0.14 * max(1, Double(rate)) {
            nativeVolume = player.volume
            renderer.volume = player.volume
            player.volume = 0
            renderer.isMuted = player.isMuted
            notifyChange()
        }
        if (queuedUntil ?? -.infinity) < now + 0.28 * max(1, Double(rate)), renderer.isReadyForMoreMediaData,
           let result = output.nextAvailableSampleBuffer() {
            if result.sequenceWasRestarted && !firstBuffer {
                resetQueue()
                lastData = .now
            }
            firstBuffer = false
            if result.sampleBuffer.sampleCount == 0 { return .milliseconds(5) }
            let sample = result.sampleBuffer
            let start = sample.withUnsafeSampleBuffer { $0.outputPresentationTimeStamp.seconds }
            guard start.isFinite else { refuse("Invalid audio timestamp"); return nil }
            if let tail = queuedUntil, start - tail > 1.5 / format.sampleRate {
                resetQueue()
            }
            let end = start + Double(sample.sampleCount) / format.sampleRate
            // Drop expired or overlapping frames without replaying earlier audio.
            let floor = max(now, queuedUntil ?? -.infinity)
            guard end > floor else { return .milliseconds(1) }
            let skip = min(sample.sampleCount, Int(max(0, (floor - start) * format.sampleRate).rounded()))
            guard skip < sample.sampleCount else { return .milliseconds(1) }
            let level = amplitude
            gain.set(level)
            guard let processed = Self.copyBoosted(sample, format: format.formatDescription, gain: gain, skip: skip) else {
                refuse("Decoded PCM does not match the requested speaker format")
                return nil
            }
            processed.withUnsafeSampleBuffer { renderer.enqueue($0) }
            let old = appliedAmplitude
            enqueuedAmplitude = level
            if old != appliedAmplitude { notifyChange() }
            if firstPTS == nil { firstPTS = start + Double(skip) / format.sampleRate }
            queuedUntil = end
            lastData = .now
            return .nanoseconds(0)
        }
        if rate == 0 { lastData = .now }
        if ContinuousClock.now - lastData > .seconds(3) {
            refuse("No playable decoded audio")
            return nil
        }
        return .milliseconds(rate == 0 ? 80 : 15)
    }

    // A ready live item can still have an unanchored timebase during preroll.
    // Keep native audio in charge until its item clock is usable.
    private func waitForClock() -> DispatchTimeInterval? {
        if let since = waitingForClockSince {
            if ContinuousClock.now - since >= .seconds(3) {
                refuse("No playable item clock")
                return nil
            }
        } else {
            waitingForClockSince = .now
            resetQueue()
        }
        return .milliseconds(20)
    }

    /// Never mutate the decoder's shared storage. Preserve any supplied speaker
    /// layout; when AVFoundation supplies only the requested ASBD, use the
    /// corresponding standard AudioUnit mono/stereo/5.1/7.1 layout.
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
}
#endif
