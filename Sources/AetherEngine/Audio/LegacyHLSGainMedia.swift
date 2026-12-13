import AVFoundation
import os

/// Index the requests made by the native HLS player without changing its adaptive selection.
final class LegacyHLSGainMedia: @unchecked Sendable {
    struct Resource: Hashable {
        let url: URL
        let range: HLSByteRange?
    }

    struct Fragment: Equatable {
        struct Key: Equatable {
            let resource: Resource
            let iv: Data
        }
        let id: Resource
        let initialization: Resource?
        let key: Key?
        let initializationKey: Key?
        let start: Double
        let duration: Double
        let discontinuity: Int
        let date: Date?
    }

    struct Payload {
        let fragment: Fragment
        let bytes: Data
        let initialization: Data?
        let playlist: URL
    }

    struct Window {
        let firstSequence: Int
        let fragments: [Fragment]
        let resources: Set<URL>
        let dependencies: Set<Resource>
        let relativeToSeekableStart: Bool
    }

    private struct Storage {
        var windows: [URL: Window] = [:]
        var audioNames: [URL: String] = [:]
        var embeddedNames = Set<String>()
        var excluded = Set<URL>()
        var variants = Set<URL>()
        var protectedPlaylists = Set<URL>()
        var bodies: [Resource: Data] = [:]
        var order: [Resource] = []
        var size = 0
        var readers = 0
        var inFlight = 0
        var selectedAudio: URL?
        var selectedVideo: URL?
    }
    private let state = OSAllocatedUnfairLock(initialState: Storage())
    private let byteLimit: Int
    // The host's repaired init has no upstream URL to recover after eviction.
    private let repairedInitialization: (url: URL, bytes: Data)?
    weak var relay: HLSOriginRelay?
    init(byteLimit: Int = 64 << 20, repairedInitialization: (URL, Data)? = nil) {
        self.byteLimit = byteLimit
        self.repairedInitialization = repairedInitialization
    }

    @MainActor private var renditionObservation: Task<Void, Never>?
    @MainActor private weak var observedItem: AVPlayerItem?

    @MainActor func followRenditions(of item: AVPlayerItem) {
        guard observedItem !== item else { return }
        renditionObservation?.cancel()
        observedItem = item
        rendition(audio: nil, video: nil)
        if #available(iOS 26, tvOS 26, macOS 26, visionOS 26, *) {
            let events = item.metrics(forType: AVMetricPlayerItemVariantSwitchEvent.self)
            renditionObservation = Task { [weak self, weak item] in
                do {
                    for try await event in events {
                        guard !Task.isCancelled, let self, observedItem === item, event.didSucceed else { continue }
                        func upstream(_ url: URL?) -> URL? {
                            guard let url else { return nil }
                            return url.query.flatMap { relay?.originURL(fromQuery: $0) } ?? url
                        }
                        rendition(audio: upstream(event.audioRendition.url),
                                  video: upstream(event.videoRendition.url ?? event.toVariant.url))
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.rendition(audio: nil, video: nil)
                    EngineLog.emit("[VideoGain] Rendition observation ended; requiring an unambiguous playlist", category: .engine)
                }
            }
        }
    }

    deinit { renditionObservation?.cancel() }

    func observe(playlist text: String, url: URL, base: URL? = nil) {
        let base = base ?? url
        guard let parsed = try? HLSPlaylistParser.parse(text) else { return }
        switch parsed {
        case .master(let master):
            let variants = master.variants.compactMap { HLSPlaylistParser.resolve(uri: $0.uri, against: base) }
            var names: [URL: String] = [:], embedded = Set<String>(), excluded = Set<URL>()
            for line in text.split(whereSeparator: \.isNewline).map(String.init)
                where line.hasPrefix("#EXT-X-MEDIA:") || line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                let audio = HLSPlaylistParser.attribute("TYPE", in: line) == "AUDIO"
                let name = HLSPlaylistParser.attribute("NAME", in: line)
                guard let uri = HLSPlaylistParser.attribute("URI", in: line),
                      let target = HLSPlaylistParser.resolve(uri: uri, against: base) else {
                    if audio, let name { embedded.insert(name) }
                    continue
                }
                if audio, let name { names[target] = name }
                else { excluded.insert(target) }
            }
            state.withLock { [names, embedded, excluded] state in
                state.audioNames.merge(names) { _, new in new }
                state.embeddedNames.formUnion(embedded)
                state.excluded.formUnion(excluded)
                state.variants.formUnion(variants)
            }
        case .media(let media):
            guard !media.hasUnsupportedEncryption, media.invalidMap == nil else {
                state.withLock {
                    $0.windows.removeValue(forKey: url)
                    $0.protectedPlaylists.insert(url)
                }
                return
            }
            let old = state.withLock { $0.windows[url] }
            // The gain relay requests complete windows. A delta alone does not
            // declare earlier discontinuities, initialization and encryption state.
            guard !text.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix("#EXT-X-SKIP:") }) else { return }
            let sequence = media.mediaSequence
            var start = 0.0
            var relative = !media.hasEndList && media.mediaSequence > 0
            var discontinuity = text.split(whereSeparator: \.isNewline)
                .first { $0.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:") }
                .flatMap { Int($0.dropFirst("#EXT-X-DISCONTINUITY-SEQUENCE:".count)) } ?? 0
            if let old {
                let delta = sequence - old.firstSequence
                if delta < 0 { return }
                if old.relativeToSeekableStart { relative = true }
                else if old.fragments.indices.contains(delta) { start = old.fragments[delta].start; relative = false }
                else if delta == old.fragments.count, let last = old.fragments.last { start = last.start + last.duration; relative = false }
                else if let date = media.segments.first?.programDateTime,
                        let last = old.fragments.last, let priorDate = last.date {
                    start = last.start + date.timeIntervalSince(priorDate)
                    relative = false
                } else if !media.hasEndList {
                    // The index no longer overlaps. Re-anchor this window from the
                    // item's seekable range; never extend the old axis by guessed durations.
                    start = 0
                    relative = true
                }
            }
            func key(_ crypt: HLSSegmentCrypt?) -> Fragment.Key? {
                guard let crypt, let keyURL = HLSPlaylistParser.resolve(uri: crypt.keyURI, against: base),
                      HLSOriginRelay.originKey(for: keyURL) != nil else { return nil }
                return .init(resource: .init(url: keyURL, range: nil), iv: crypt.iv)
            }
            var fragments = [Fragment]()
            for segment in media.segments {
                guard segment.duration.isFinite, segment.duration > 0,
                      let target = HLSPlaylistParser.resolve(uri: segment.uri, against: base),
                      segment.crypt == nil || key(segment.crypt) != nil,
                      segment.initSection?.crypt == nil || key(segment.initSection?.crypt) != nil else { return }
                if segment.discontinuityBefore { discontinuity = discontinuity &+ 1 }
                let initialization = segment.initSection.flatMap { map in
                    HLSPlaylistParser.resolve(uri: map.uri, against: base).map { Resource(url: $0, range: map.byteRange) }
                }
                guard segment.initSection == nil || initialization != nil else { return }
                fragments.append(.init(id: .init(url: target, range: segment.byteRange), initialization: initialization,
                    key: key(segment.crypt), initializationKey: key(segment.initSection?.crypt),
                    start: start, duration: segment.duration, discontinuity: discontinuity, date: segment.programDateTime))
                start += segment.duration
            }
            let dependencies = Set(fragments.compactMap(\.initialization) + fragments.compactMap(\.key?.resource)
                                   + fragments.compactMap(\.initializationKey?.resource))
            let window = Window(firstSequence: sequence, fragments: fragments,
                resources: Set(fragments.map(\.id.url)).union(dependencies.map(\.url)), dependencies: dependencies,
                relativeToSeekableStart: relative)
            state.withLock {
                if !$0.excluded.contains(url), ($0.windows[url]?.firstSequence ?? 0) <= sequence {
                    $0.protectedPlaylists.remove(url)
                    $0.windows[url] = window
                }
            }
        }
    }

    func accepts(_ url: URL, length: Int64) -> Bool {
        guard length <= byteLimit else { return false }
        return state.withLock { state in state.windows.values.contains { $0.resources.contains(url) } }
    }

    private func budget(_ state: Storage) -> Int { state.readers > 0 ? byteLimit : min(byteLimit, 4 << 20) }

    func beginReading() { state.withLock { $0.readers += 1 } }

    func endReading() {
        state.withLock { state in
            state.readers -= 1
            evict(&state, reserving: 0)
        }
    }

    func reserve(_ url: URL, length: Int64) -> Bool {
        guard length > 0, let count = Int(exactly: length) else { return false }
        return state.withLock { state in
            guard count <= budget(state) - state.inFlight,
                  state.windows.values.contains(where: { $0.resources.contains(url) }) else { return false }
            state.inFlight += count
            evict(&state, reserving: 0)
            return true
        }
    }

    func release(_ length: Int64) { state.withLock { $0.inFlight -= Int(length) } }

    private func evict(_ state: inout Storage, reserving bytes: Int) {
        let remaining = budget(state) - max(bytes, state.inFlight)
        while !state.order.isEmpty && (state.size > remaining || (bytes > 0 && state.order.count >= 256)) {
            let i = state.order.firstIndex { resource in
                !state.windows.values.contains { $0.dependencies.contains(resource) }
            } ?? 0
            let oldest = state.order.remove(at: i)
            state.size -= state.bodies.removeValue(forKey: oldest)?.count ?? 0
        }
    }

    func store(_ data: Data, url: URL, range: HLSByteRange?, reservation: Int = 0) {
        guard !data.isEmpty, data.count <= byteLimit, range.map({ $0.length == data.count }) != false else { return }
        let key = Resource(url: url, range: range)
        state.withLock { state in
            guard data.count <= budget(state) - (state.inFlight - reservation) else { return }
            if let prior = state.bodies.removeValue(forKey: key) {
                state.size -= prior.count
                state.order.removeAll { $0 == key }
            }
            evict(&state, reserving: state.inFlight - reservation + data.count)
            state.bodies[key] = data
            state.order.append(key)
            state.size += data.count
        }
    }

    func rendition(audio: URL?, video: URL?) {
        state.withLock { $0.selectedAudio = audio; $0.selectedVideo = video }
    }

    func payload(at seconds: Double, date: Date?, audioName: String?, picture: Bool = false,
                 seekableStart: Double? = nil) throws -> Payload? {
        let choice: (Fragment, URL)? = state.withLock { state in
            var matches: [(Fragment, URL)] = []
            let externalAudio = !picture && (audioName.map { state.audioNames.values.contains($0) } == true
                || state.selectedAudio.flatMap { state.audioNames[$0] } != nil)
            if !picture, !externalAudio, !state.audioNames.isEmpty,
               audioName.map({ state.embeddedNames.contains($0) }) != true { return nil }
            for (url, window) in state.windows {
                if let name = state.audioNames[url] {
                    guard externalAudio, name == audioName || (audioName == nil && url == state.selectedAudio) else { continue }
                } else if externalAudio { continue }
                let fragments = window.fragments
                if window.relativeToSeekableStart && seekableStart == nil && date == nil { continue }
                let shift = window.relativeToSeekableStart ? seekableStart ?? 0 : 0
                var lo = 0, hi = fragments.count
                while lo < hi {
                    let mid = lo + (hi - lo) / 2
                    let f = fragments[mid]
                    let offset = date.flatMap { now in f.date.map { now.timeIntervalSince($0) } } ?? seconds - (f.start + shift)
                    if offset < 0 { hi = mid }
                    else if offset >= f.duration { lo = mid + 1 }
                    else {
                        matches.append((.init(id: f.id, initialization: f.initialization, key: f.key,
                            initializationKey: f.initializationKey, start: f.start + shift,
                            duration: f.duration, discontinuity: f.discontinuity, date: f.date), url))
                        break
                    }
                }
            }
            if externalAudio, let preferred = state.selectedAudio, let name = state.audioNames[preferred],
               audioName == nil || name == audioName { return matches.first { $0.1 == preferred } }
            if !externalAudio, let preferred = state.selectedVideo,
               state.variants.contains(preferred) || state.windows[preferred] != nil || state.protectedPlaylists.contains(preferred) {
                return matches.first { $0.1 == preferred }
            }
            guard !state.protectedPlaylists.contains(where: {
                !state.excluded.contains($0) && (externalAudio ? state.audioNames[$0] == audioName : state.audioNames[$0] == nil)
            }), let first = matches.first, matches.allSatisfy({ $0.0 == first.0 }) else { return nil }
            return first
        }
        guard let (fragment, url) = choice else { return nil }
        func bytes(_ resource: Resource) throws -> Data? {
            if let repairedInitialization, resource.url == repairedInitialization.url, resource.range == nil {
                return repairedInitialization.bytes
            }
            let cached = state.withLock { state -> Data? in
                if let data = state.bodies[resource] { return data }
                for (key, data) in state.bodies where key.url == resource.url {
                    guard let range = resource.range, range.offset >= (key.range?.offset ?? 0) else { continue }
                    let lo = range.offset - (key.range?.offset ?? 0)
                    guard lo <= data.count - range.length else { continue }
                    return data.subdata(in: lo..<(lo + range.length))
                }
                return nil
            }
            if let cached { return cached }
            return try relay?.recoverGainResource(resource, limit: byteLimit)
        }
        func clear(_ resource: Resource, key: Fragment.Key?, isInitSection: Bool = false) throws -> Data? {
            guard let body = try bytes(resource) else { return nil }
            guard let key else { return body }
            // A packager can put the key before a clear init. A ciphertext init, unlike a segment,
            // has no sequence number to use instead of a missing explicit IV.
            if isInitSection {
                if LiveSegmentFormat.isFragmentedMP4(body) { return body }
                guard !key.iv.isEmpty else { throw HLSIngestError.encryptedNotSupported }
            }
            guard let value = try bytes(key.resource) else { return nil }
            guard value.count == 16,
                  let decoded = HLSSegmentDecryptor.decryptAES128CBC(body, key: value, iv: key.iv) else {
                throw HLSIngestError.playlistInvalid(reason: "invalid AES-128 audio fragment")
            }
            return decoded
        }
        guard let body = try clear(fragment.id, key: fragment.key) else { return nil }
        let header = try fragment.initialization.flatMap {
            try clear($0, key: fragment.initializationKey, isInitSection: true)
        }
        guard fragment.initialization == nil || header != nil else { return nil }
        return .init(fragment: fragment, bytes: body, initialization: header, playlist: url)
    }
}
