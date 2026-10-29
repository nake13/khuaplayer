import AVFoundation
import CoreMedia
import Foundation
import Speech

// SpeechAnalyzer adapter for macOS 26 and later. Convert 16 kHz mono Int16
// reader input when the analyzer requests another format. Finalize inference
// before releasing the app execution slot, and explicitly release locale leases.
@available(macOS 26.0, *)
final class CaptionTranscriber {
    struct Segment: Sendable {
        var start: Double
        var end: Double
        var words: [CaptionWord]
    }

    enum TranscriberError: LocalizedError {
        case unsupportedLocale
        case assetUnavailable
        case audioFormat

        var errorDescription: String? {
            switch self {
            case .unsupportedLocale: return NSLocalizedString("captions.error.speechUnsupported", comment: "")
            case .assetUnavailable: return NSLocalizedString("captions.error.speechModelUnavailable", comment: "")
            case .audioFormat: return NSLocalizedString("captions.error.speechAudioFormat", comment: "")
            }
        }
    }

    let locale: Locale
    private var analyzerFormat: AVAudioFormat?
    private var reservation: CaptionSpeechReservations.Lease?
    // Every backend call is bounded: the reservation manager serializes them, so
    // one hung AssetInventory call would otherwise block every later speech task.
    // A timed-out listing reads as empty (nothing is claimed or released from
    // it); a timed-out release is abandoned and reclaimed as stale later.
    private static let reservations = CaptionSpeechReservations(backend: .init(
        reserved: {
            (try? await CaptionServiceGuard.withTimeout(CaptionServiceGuard.queryTimeout) {
                await AssetInventory.reservedLocales
            }) ?? []
        },
        reserve: { locale in
            try await CaptionServiceGuard.withTimeout(CaptionServiceGuard.queryTimeout) {
                try await AssetInventory.reserve(locale: locale)
            }
        },
        release: { locale in
            _ = try? await CaptionServiceGuard.withTimeout(CaptionServiceGuard.queryTimeout) {
                await AssetInventory.release(reservedLocale: locale)
            }
        },
        capacity: { AssetInventory.maximumReservedLocales }))
    private let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                            channels: 1, interleaved: true)!

    init(locale: Locale) {
        self.locale = locale
    }

    static func supportedLocales() async throws -> [Locale] {
        try await CaptionServiceGuard.withTimeout(CaptionServiceGuard.queryTimeout) { await SpeechTranscriber.supportedLocales }
    }

    static func installedLocales() async throws -> [Locale] {
        try await CaptionServiceGuard.withTimeout(CaptionServiceGuard.queryTimeout) { await SpeechTranscriber.installedLocales }
    }

    static func isSupported(_ locale: Locale) async throws -> Bool {
        try await supportedLocales().contains { $0.identifier == locale.identifier }
    }

    private func makeTranscriber() -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                          attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    /// Install assets and reserve a locale. Download progress is in [0, 1].
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        do {
            try await prepareAssets(progress: progress)
        } catch {
            await close()
            throw error
        }
    }

    /// Only called after all this instance's analyzers have finished. Callers
    /// await this on success, failure and cancellation before returning a slot.
    func close() async {
        analyzerFormat = nil
        guard let held = reservation else { return }
        reservation = nil
        await Self.reservations.release(held)
    }

    private func prepareAssets(progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        guard try await Self.isSupported(locale) else { throw TranscriberError.unsupportedLocale }
        try Task.checkCancellation()
        if reservation == nil { reservation = try await Self.reservations.acquire(locale) }
        try Task.checkCancellation()
        let t = makeTranscriber()
        let module = t
        let request = try await CaptionServiceGuard.retryingOnce {
            try await CaptionServiceGuard.withTimeout(60) {
                try await AssetInventory.assetInstallationRequest(supporting: [module])
            }
        }
        if let req = request {
            // Announce the download synchronously before it starts: the caller's
            // stop decision must not depend on when the first poll tick lands.
            progress(0)
            // The watchdog doubles as the progress poller. A download whose
            // progress does not move for stallSeconds is treated as a lost
            // network rather than waited on forever; the system keeps the
            // partial download, so a retry resumes it.
            try await CaptionServiceGuard.race({
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    try await req.downloadAndInstall()
                } onCancel: {
                    req.progress.cancel()
                }
            }, watchdog: {
                var last = -1.0
                var lastChange = CaptionServiceGuard.clock.now
                while !Task.isCancelled {
                    let fraction = req.progress.fractionCompleted
                    progress(fraction)
                    if fraction != last { last = fraction; lastChange = CaptionServiceGuard.clock.now }
                    else if CaptionServiceGuard.clock.now - lastChange > .seconds(Self.stallSeconds) { return CaptionDownloadStalled() }
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return nil }
                }
                return nil
            })
            try Task.checkCancellation()
            progress(1)
        }
        let format = try await CaptionServiceGuard.retryingOnce {
            try await CaptionServiceGuard.withTimeout(CaptionServiceGuard.queryTimeout) {
                CaptionUncheckedBox(await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]))
            }
        }
        analyzerFormat = format.value
        try Task.checkCancellation()
        if analyzerFormat == nil { throw TranscriberError.assetUnavailable }
    }

    /// No progress for this long during a model download means the network is gone.
    static let stallSeconds = 180

    /// One analysis window with a deadline and a single retry. A crashed or hung
    /// speech service can leave the result stream open forever; a fresh analyzer
    /// usually works once the service restarts. The deadline is generous: real
    /// analysis runs many times faster than real time.
    func transcribeReliably(pcm16k: Data, startSeconds: Double, segmentBase: Int) async throws -> [Segment] {
        let audioSeconds = Double(pcm16k.count / 2) / 16000
        let limit = 120 + 2 * audioSeconds
        nonisolated(unsafe) let me = self
        var retried = false
        while true {
            do {
                return try await CaptionServiceGuard.withTimeout(limit) {
                    try await me.transcribe(pcm16k: pcm16k, startSeconds: startSeconds, segmentBase: segmentBase)
                }
            } catch where !retried && !Task.isCancelled && Self.isRetryable(error) {
                retried = true
                if spDebugEnabled { NSLog("[Captions] 转录窗口失败，换新分析器重试一次：%@", "\(error)") }
            }
        }
    }

    private static func isRetryable(_ error: Error) -> Bool {
        if CaptionServiceGuard.isTransient(error) { return true }
        let ns = error as NSError
        return ns.domain == "SFSpeechErrorDomain" && ns.code == 1 // internal service error
    }

    /// Transcribe mono 16 kHz Int16 PCM. startSeconds is the first sample's
    /// zero-based media time. Returned words use media timestamps; segmentBase
    /// keeps recognition segment identities distinct across jobs.
    func transcribe(pcm16k: Data, startSeconds: Double, segmentBase: Int) async throws -> [Segment] {
        try Task.checkCancellation()
        guard let fmt = analyzerFormat else { throw TranscriberError.assetUnavailable }
        let transcriber = makeTranscriber()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () -> [Segment] in
            var out: [Segment] = []
            for try await r in transcriber.results where r.isFinal {
                try Task.checkCancellation()
                let segmentStart = CMTimeGetSeconds(r.range.start)
                let segmentEnd = CMTimeGetSeconds(r.range.end)
                guard CaptionSpeechTiming.validRange(start: segmentStart, end: segmentEnd) else { continue }
                var words: [CaptionWord] = []
                for run in r.text.runs {
                    let text = String(r.text[run.range].characters)
                    guard let tr = run.audioTimeRange else {
                        // Attach untimed text to the preceding timed word.
                        if !words.isEmpty, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                            words[words.count - 1].text += text
                        }
                        continue
                    }
                    let wordStart = CMTimeGetSeconds(tr.start)
                    let wordEnd = CMTimeGetSeconds(tr.end)
                    if wordStart.isFinite, wordStart >= 0, wordEnd == wordStart {
                        // A point-timed suffix (for example punctuation) carries
                        // text but no additional audio evidence, just like an
                        // untimed run. Preserve it on the preceding timed word.
                        if !words.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            words[words.count - 1].text += text
                        }
                        continue
                    }
                    guard CaptionSpeechTiming.validRange(start: wordStart, end: wordEnd) else { continue }
                    let conf = run.transcriptionConfidence ?? -1
                    words.append(CaptionWord(start: wordStart, end: wordEnd,
                                             text: text, confidence: conf.isFinite ? conf : -1,
                                             segment: segmentBase + out.count))
                }
                out.append(Segment(start: segmentStart, end: segmentEnd, words: words))
            }
            return out
        }
        let (stream, cont) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let cleanup = CaptionCancellationCleanup()
        return try await withTaskCancellationHandler {
            do {
                try feed(pcm16k: pcm16k, startSeconds: startSeconds, format: fmt, into: cont)
                cont.finish()
                try Task.checkCancellation()
                try await analyzer.start(inputSequence: stream)
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                let result = try await collector.value
                try Task.checkCancellation()
                return result
            } catch {
                cont.finish()
                collector.cancel()
                cleanup.request { await analyzer.cancelAndFinishNow() }
                // Task cancellation alone does not finish system inference. Await system
                // cleanup before returning the app-wide execution slot.
                await cleanup.wait()
                _ = try? await collector.value
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            cont.finish()
            collector.cancel()
            cleanup.request { await analyzer.cancelAndFinishNow() }
        }
    }

    // Feed one-second chunks with integer sample timestamps to avoid accumulated drift.
    private func feed(pcm16k: Data, startSeconds: Double, format: AVAudioFormat,
                      into cont: AsyncStream<AnalyzerInput>.Continuation) throws {
        let totalFrames = pcm16k.count / 2
        guard totalFrames > 0 else { return }
        let chunk = 16000
        let direct = format.commonFormat == .pcmFormatInt16 && format.sampleRate == 16000
            && format.channelCount == 1 && format.isInterleaved
        let converter = direct ? nil : AVAudioConverter(from: inputFormat, to: format)
        if !direct, converter == nil { throw TranscriberError.audioFormat }
        converter?.primeMethod = .none
        guard let baseSample = CaptionSpeechTiming.samplePosition(seconds: startSeconds, rate: 16000),
              baseSample <= Int64.max - Int64(totalFrames) else { throw TranscriberError.audioFormat }
        var off = 0
        try pcm16k.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let src = raw.bindMemory(to: Int16.self)
            while off < totalFrames {
                try Task.checkCancellation()
                let n = min(chunk, totalFrames - off)
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(n)) else {
                    throw TranscriberError.audioFormat
                }
                inBuf.frameLength = AVAudioFrameCount(n)
                memcpy(inBuf.int16ChannelData![0], src.baseAddress! + off, n * 2)
                let ts = CMTime(value: baseSample + Int64(off), timescale: 16000)
                if let converter {
                    let capacity = Double(n) * format.sampleRate / 16000 + 64
                    guard capacity.isFinite, capacity > 0, capacity < Double(UInt32.max),
                          format.sampleRate > 0, format.sampleRate < Double(Int32.max) else {
                        throw TranscriberError.audioFormat
                    }
                    let outCap = AVAudioFrameCount(capacity)
                    guard let outBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: outCap) else {
                        throw TranscriberError.audioFormat
                    }
                    // The converter invokes this input callback synchronously. Its initialized
                    // buffer and consumed flag belong only to this conversion.
                    nonisolated(unsafe) let conversionInput = inBuf
                    nonisolated(unsafe) var consumed = false
                    var err: NSError? = nil
                    converter.convert(to: outBuf, error: &err) { _, status in
                        if consumed { status.pointee = .noDataNow; return nil }
                        consumed = true
                        status.pointee = .haveData
                        return conversionInput
                    }
                    if let err { throw err }
                    if outBuf.frameLength > 0 {
                        guard let outputSample = CaptionSpeechTiming.samplePosition(
                            seconds: Double(baseSample + Int64(off)) / 16000, rate: format.sampleRate)
                        else { throw TranscriberError.audioFormat }
                        let tsOut = CMTime(value: outputSample, timescale: CMTimeScale(format.sampleRate))
                        cont.yield(AnalyzerInput(buffer: outBuf, bufferStartTime: tsOut))
                    }
                } else {
                    cont.yield(AnalyzerInput(buffer: inBuf, bufferStartTime: ts))
                }
                off += n
            }
        }
    }
}

/// Start asynchronous cancellation once and await it before task completion.
private final class CaptionCancellationCleanup: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func request(_ operation: @escaping @Sendable () async -> Void) {
        lock.withLock {
            if task == nil { task = Task.detached(priority: .utility, operation: operation) }
        }
    }

    func wait() async {
        let pending = lock.withLock { task }
        await pending?.value
    }
}

enum CaptionSpeechTiming {
    static func validRange(start: Double, end: Double) -> Bool {
        start.isFinite && end.isFinite && start >= 0 && end > start
    }

    static func samplePosition(seconds: Double, rate: Double) -> Int64? {
        guard seconds.isFinite, seconds >= 0, rate.isFinite, rate > 0 else { return nil }
        let value = (seconds * rate).rounded()
        // Double(Int64.max) rounds up to 2^63, which must remain excluded.
        guard value.isFinite, value >= 0, value < Double(Int64.max) else { return nil }
        return Int64(value)
    }
}

/// Carries a non-Sendable system value (an AVAudioFormat) out of a guarded call.
/// It is created once and only read after the call returns.
struct CaptionUncheckedBox<V>: @unchecked Sendable {
    let value: V
    init(_ value: V) { self.value = value }
}
