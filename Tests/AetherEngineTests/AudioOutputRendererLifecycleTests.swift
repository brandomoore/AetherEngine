import AVFoundation
import Testing
@testable import AetherEngine

@Suite("AudioOutput renderer lifecycle", .timeLimit(.minutes(3)))
@MainActor
struct AudioOutputRendererLifecycleTests {
    private final class WeakOutput {
        weak var value: AudioOutput?
        init(_ value: AudioOutput?) { self.value = value }
    }

    @Test("a blocked renderer leaves main free and cannot queue more polls, even after timeout")
    func boundedPolls() async throws {
        let release = DispatchSemaphore(value: 0)
        let entered = AtomicBool(false)
        defer { release.signal(); release.signal() }
        let pool = AudioRendererReadPool(timeout: 0.1) { _, _, _ in
            #expect(!Thread.isMainThread)
            #expect(withUnsafeCurrentTask { $0 == nil })
            entered.set(true)
            release.wait()
            return AudioRendererReading(status: .failed, diagnostic: "failed/n/-", rate: 0)
        }
        let weakOutput = WeakOutput(nil)
        var delivered = false
        do {
            let output = AudioOutput()
            weakOutput.value = output
            let first = try #require(pool.sample(output, diagnostics: true) { _ in
                delivered = true
                return true
            })
            try await waitFor { entered.get() }
            #expect(await first.value == nil)
            for _ in 0..<100 {
                #expect(pool.sample(output, diagnostics: false) { _ in true } == nil)
            }
        }
        #expect(weakOutput.value == nil)
        let other = AudioOutput()
        let third = AudioOutput()
        let second = try #require(pool.sample(other, diagnostics: false) { _ in true })
        #expect(pool.sample(third, diagnostics: true) { _ in true } == nil)
        #expect(await second.value == nil)
        #expect(pool.sample(third, diagnostics: true) { _ in true } == nil)
        release.signal()
        release.signal()
        var next: Task<AudioRendererReading?, Never>?
        try await waitFor {
            next = pool.sample(third, diagnostics: true) { _ in true }
            return next != nil
        }
        release.signal()
        _ = await next?.value
        #expect(!delivered)
    }

    #if DEBUG
    @Test("a late failure cannot cross a queue flush, output replacement or stop")
    func stalePolls() async throws {
        enum Change: CaseIterable { case flush, replace, stop }
        for change in Change.allCases {
            let host = SoftwarePlaybackHost()
            let output = AudioOutput()
            host.installClockOutputForTesting(output)
            defer { host.stop() }
            let entered = AtomicBool(false)
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let pool = AudioRendererReadPool(timeout: 600) { _, _, diagnostics in
                #expect(diagnostics)
                entered.set(true)
                release.wait()
                return AudioRendererReading(status: .failed, diagnostic: "failed/n/-", rate: 0)
            }
            let task = try #require(host.sampleAudioRenderer(output, diagnostics: true, pool: pool))
            try await waitFor { entered.get() }
            switch change {
            case .flush: output.flush()
            case .replace: host.installClockOutputForTesting(AudioOutput())
            case .stop: host.stop()
            }
            release.signal()
            #expect(await task.value == nil)
        }
    }
    #endif

    @Test("only the diagnostic tick samples audio queue details and clock rate")
    func rendererDetails() async throws {
        let output = AudioOutput()
        for diagnostics in [false, true] {
            let pool = AudioRendererReadPool(timeout: 600)
            let task = try #require(pool.sample(output, diagnostics: diagnostics) { _ in true })
            let sample = try #require(await task.value)
            #expect((sample.diagnostic != nil) == diagnostics)
            #expect((sample.rate != nil) == diagnostics)
            if let line = sample.diagnostic { #expect(line.split(separator: "/").count >= 3) }
        }
    }

    @Test("a stopped synchronizer removes its renderer without waiting for its clock")
    func stoppedClockRemoval() async throws {
        let output = AudioOutput()
        let layer = AVSampleBufferDisplayLayer()
        output.attachVideoLayer(layer)
        output.stop()
        let retirement = try #require(output.detachVideoLayer(layer))
        await retirement.value
        #expect(!output.synchronizer.renderers.contains { $0 === layer.sampleBufferRenderer })
        // Reattachment is safe only after the completion.
        output.attachVideoLayer(layer)
        await output.detachVideoLayer(layer)?.value
    }

    @Test("retirement is nonblocking, deduplicated, and retains the output through cancellation")
    func lifetimeAndDuplicateRemoval() async throws {
        var output: AudioOutput? = AudioOutput()
        let weakOutput = WeakOutput(output)
        let layer = AVSampleBufferDisplayLayer()
        output?.attachVideoLayer(layer)
        var continuation: CheckedContinuation<Void, Never>?
        var removals = 0
        let retirement = try #require(output?.detachVideoLayer(layer) { _, _ in
            removals += 1
            await withCheckedContinuation { continuation = $0 }
        })
        let duplicate = try #require(output?.detachVideoLayer(layer) { _, _ in
            Issue.record("a duplicate detach must not start another removal")
        })
        try await waitFor { continuation != nil }
        #expect(removals == 1)
        // Reaching here on the main actor proves detach did not block on the completion.
        output = nil
        retirement.cancel()
        #expect(weakOutput.value != nil)
        continuation?.resume()
        continuation = nil
        await retirement.value
        await duplicate.value
        try await waitFor { weakOutput.value == nil }
    }

    @Test("detaching an unrelated layer leaves the owned attachment intact")
    func unrelatedLayerIsIgnored() async throws {
        let output = AudioOutput()
        let owned = AVSampleBufferDisplayLayer()
        output.attachVideoLayer(owned)
        #expect(output.detachVideoLayer(AVSampleBufferDisplayLayer()) == nil)
        #expect(output.synchronizer.renderers.contains { $0 === owned.sampleBufferRenderer })
        await output.detachVideoLayer(owned)?.value
    }
}
