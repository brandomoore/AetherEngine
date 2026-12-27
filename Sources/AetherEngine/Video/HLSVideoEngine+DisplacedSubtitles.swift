import Foundation

/// The displaced text tracks of one session: which streams the pump leaves alone, and the lines
/// collected for them. Planned by `prepare()` before the first producer exists, filled by one task.
final class DisplacedSubtitleState: @unchecked Sendable {
    private let lock = NSLock()
    private var plan = DisplacedSubtitleTracks.Plan.none
    private var packets: [Int32: [StoredSubtitlePacket]] = [:]
    private var complete = false
    private var task: Task<Void, Never>?
    private var started = false
    private var stopped = false

    var streams: Set<Int32> { lock.withLock { plan.streams } }
    var collected: [Int32: [StoredSubtitlePacket]] { lock.withLock { packets } }
    var isComplete: Bool { lock.withLock { complete } }

    func adopt(_ plan: DisplacedSubtitleTracks.Plan) { lock.withLock { self.plan = plan } }

    func keep(_ new: [Int32: [StoredSubtitlePacket]]) {
        lock.withLock { packets.merge(new) { $0 + $1 } }
    }

    func markComplete() { lock.withLock { complete = true } }

    /// Runs `make` on the first call that has something to collect.
    func startOnce(_ make: ([DisplacedSubtitleTracks.Run]) -> Task<Void, Never>) {
        lock.withLock {
            guard !started, !stopped, !plan.runs.isEmpty else { return }
            started = true
            task = make(plan.runs)
        }
    }

    func stop() {
        let running = lock.withLock { () -> Task<Void, Never>? in
            stopped = true
            defer { task = nil }
            return task
        }
        running?.cancel()
    }
}

extension HLSVideoEngine {
    private static let displacedSubtitleSession = EngineNetwork.SharedSession {
        URLSession(configuration: AVIOReader.makeSessionConfig(), delegate: EngineTLS.sessionDelegate,
                   delegateQueue: AVIOReader.makePlaybackDelegateQueue())
    }

    /// Decides which text tracks leave the pump. Only a source whose ranges can be fetched beside the
    /// playing connection qualifies; everything else keeps reading its subtitles in line.
    func planDisplacedSubtitles(from demuxer: Demuxer) {
        guard !isLiveSession, let scheme = sourceURL.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !OriginRequestBudget.shared.requiresSerialRequests(sourceURL),
              !OriginRequestBudget.shared.isPaced(sourceURL) else { return }
        let tracks = demuxer.displacedSubtitleSamples()
        guard !tracks.isEmpty else { return }
        let plan = DisplacedSubtitleTracks.plan(tracks: tracks)
        displacedSubtitles.adopt(plan)
        EngineLog.emit(
            "[HLSVideoEngine] displaced subtitle tracks \(tracks.keys.sorted()): \(plan.streams.sorted()) leave the "
            + "main read, \(plan.runs.count) request(s) for \(plan.runs.reduce(0) { $0 + $1.length }) B",
            category: .session)
    }

    /// Called for every delivered segment, so none of these requests competes with the first one.
    func collectDisplacedSubtitles() {
        displacedSubtitles.startOnce { runs in
            BlockingWork.detached(priority: .utility) { [weak self] in
                await self?.fetchDisplacedSubtitles(runs)
            }
        }
    }

    private func fetchDisplacedSubtitles(_ runs: [DisplacedSubtitleTracks.Run]) async {
        let lease = Self.displacedSubtitleSession.lease()
        defer { withExtendedLifetime(lease) {} }
        var pending = runs[...]
        var target = sourceURL
        // These lines have no other way in, so a refused request is asked again for as long as the
        // session plays. One pause per refusal, less and less often, keeps a refusing origin quiet.
        var pause: Duration = .milliseconds(500)
        while !Task.isCancelled, let run = pending.popFirst() {
            do {
                let headers = target == sourceURL ? sourceHTTPHeaders
                    : RedirectHeaderPolicy.headersToReplay(
                        extraHeaders: sourceHTTPHeaders, originalURL: sourceURL, redirectURL: target)
                let fetched = try await RangeFetch.run(
                    url: target, extraHeaders: headers, requestedStart: run.start,
                    requestedLength: run.length, label: "displaced subtitles", session: lease.session)
                guard let packets = DisplacedSubtitleTracks.packets(
                    of: run, body: fetched.body, bodyStart: fetched.range.start) else {
                    throw PrewarmDecline(reason: "short body")
                }
                if let responded = fetched.respondedURL { target = responded }
                deliverDisplacedSubtitles(packets)
                pause = .milliseconds(500)
            } catch {
                guard !Task.isCancelled else { return }
                // A redirect target can expire; the URL the host gave is the one that lasts.
                target = sourceURL
                pending.append(run)
                // A rendition request is answered with what is there instead of being held each time.
                nativeStores(of: displacedSubtitles.streams).forEach { $0.store.markExternalFillFailed() }
                try? await Task.sleep(for: pause)
                pause = min(pause * 2, .seconds(30))
            }
        }
        guard !Task.isCancelled else { return }
        displacedSubtitles.markComplete()
        nativeStores(of: displacedSubtitles.streams).forEach { $0.store.markFinished() }
        EngineLog.emit("[HLSVideoEngine] displaced subtitle lines collected in \(runs.count) request(s)",
                       category: .session)
    }

    private func deliverDisplacedSubtitles(_ packets: [(sample: DisplacedSubtitleTracks.Sample, payload: Data)]) {
        guard !Task.isCancelled else { return }
        var byStream: [Int32: [StoredSubtitlePacket]] = [:]
        for (sample, payload) in packets {
            subtitlePacketStore.append(streamIndex: sample.streamIndex, ptsSeconds: sample.ptsSeconds,
                                       durationSeconds: sample.durationSeconds, payload: payload)
            byStream[sample.streamIndex, default: []].append(StoredSubtitlePacket(
                ptsSeconds: sample.ptsSeconds, durationSeconds: sample.durationSeconds, flags: 0, payload: payload))
        }
        displacedSubtitles.keep(byStream)
        fillNativeStores(with: byStream)
        onDisplacedSubtitlesCollected?(Set(byStream.keys))
    }

    /// A store attached after the collection gets what is already here.
    func refillNativeStoresWithDisplacedLines() {
        let collected = displacedSubtitles.collected
        guard !collected.isEmpty else { return }
        fillNativeStores(with: collected)
        if displacedSubtitles.isComplete {
            nativeStores(of: displacedSubtitles.streams).forEach { $0.store.markFinished() }
        }
    }

    /// Own decoders, never the tap's: those belong to the pump thread.
    private func fillNativeStores(with lines: [Int32: [StoredSubtitlePacket]]) {
        guard let dem = demuxer else { return }
        for (stream, store) in nativeStores(of: Set(lines.keys)) {
            guard let packets = lines[stream],
                  let made = dem.withStream(at: stream, {
                      EmbeddedSubtitleDecoder(stream: $0, sourceVideoWidth: 1920, sourceVideoHeight: 1080,
                                              preserveASSMarkup: preserveASSMarkupForSubtitleTap)
                  }), let decoder = made else { continue }
            store.appendCues(packets.flatMap {
                AetherEngine.decodeStoredSubtitlePacket($0, with: decoder)?.cues ?? []
            })
        }
    }
}
