import Foundation

// Caption data models and language conventions. These value types depend only
// on Foundation. The controller connects generated events and a read-only
// playback admission probe; generation advances sequentially from the beginning.

/// A recognized word with zero-based media times in seconds. Segment identity
/// preserves recognition boundaries when punctuation alone cannot split sentences.
struct CaptionWord: Codable, Equatable, Sendable {
    var start: Double
    var end: Double
    var text: String
    var confidence: Double
    var segment: Int
}

/// A source-language subtitle line associated with its translation sentence.
struct CaptionCue: Equatable, Sendable {
    var start: Double
    var end: Double
    var text: String
    var sentenceID: Int
}

/// A sentence is one translation unit. wordRange records membership in the
/// original word array; downstream code must use those indices rather than
/// infer membership from timestamp ranges that can share a boundary.
struct CaptionSentence: Equatable, Sendable {
    var id: Int
    var start: Double
    var end: Double
    var text: String
    var wordRange: Range<Int>
}

/// Writing systems determine segmentation budgets and word-joining rules.
enum CaptionScript: Sendable {
    case latin
    case cjk
    /// Korean uses CJK reading budgets while preserving spaces between words.
    case korean

    static func forLocale(_ locale: Locale) -> CaptionScript {
        let lang = (locale.language.languageCode?.identifier ?? locale.identifier).lowercased()
        if lang == "ko" { return .korean }
        return ["zh", "yue", "ja"].contains(where: { lang.hasPrefix($0) }) ? .cjk : .latin
    }

    static func forLanguageTag(_ tag: String) -> CaptionScript {
        let lower = tag.lowercased()
        if lower == "ko" || lower.hasPrefix("ko-") || lower.hasPrefix("ko_") { return .korean }
        return ["zh", "yue", "ja"].contains(where: { lower.hasPrefix($0) }) ? .cjk : .latin
    }
}

/// Translation targets describe written output; Speech locales describe a
/// regional recognition model. Do not use a minimized Chinese locale (zh/TW)
/// as a substitute for its script when displaying translation targets.
enum CaptionLanguageNames {
    static func target(_ language: Locale.Language, in displayLocale: Locale = .current) -> String {
        var identifier = language.minimalIdentifier
        if language.languageCode?.identifier == "zh", let script = language.script?.identifier {
            identifier = "zh-\(script)"
        }
        return displayLocale.localizedString(forIdentifier: identifier) ?? identifier
    }

    static func speech(_ locale: Locale, in displayLocale: Locale = .current) -> String {
        displayLocale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }
}

enum CaptionPunctuation {
    static let sentenceEnd: Set<Character> = [".", "?", "!", "。", "？", "！", "…"]
    static let clause: Set<Character> = [",", ";", ":", "，", "；", "：", "、"]

    static func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespaces).last else { return false }
        return sentenceEnd.contains(last)
    }

    static func endsClause(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespaces).last else { return false }
        return clause.contains(last)
    }
}

/// Tags are used for filenames and language comparison, not language detection.
/// Subtitle text and speech recognition determine the source language.
enum CaptionLanguageTags {
    /// Convert a recognition locale to a BCP 47 filename tag.
    static func fileTag(forTranscriberLocale locale: Locale) -> String {
        let language = locale.language
        if language.languageCode?.identifier == "zh", let script = language.script?.identifier,
           script == "Hans" || script == "Hant" { return "zh-\(script)" }
        let id = locale.identifier.replacingOccurrences(of: "_", with: "-")
        let lower = id.lowercased()
        switch lower {
        case "yue", "yue-cn", "yue-hk", "yue-hant", "yue-hans": return "yue"
        default:
            // Filename tags omit regional variants while retaining meaningful script distinctions.
            if let cut = lower.firstIndex(of: "-") { return String(lower[..<cut]) }
            return lower
        }
    }

    /// Extract the primary language from a filename tag.
    static func primaryLanguage(_ tag: String) -> String {
        let lower = tag.lowercased()
        if let cut = lower.firstIndex(where: { $0 == "-" || $0 == "_" }) { return String(lower[..<cut]) }
        return lower
    }

    /// Convert a translation target identifier to a filename tag.
    static func fileTag(forTargetLanguage identifier: String) -> String {
        fileTag(forTranscriberLocale: Locale(identifier: identifier))
    }
}

/// The container does not declare a usable duration, so the timeline cannot be walked.
struct CaptionUnknownDurationError: LocalizedError, Sendable {
    var errorDescription: String? { NSLocalizedString("captions.error.unknownDuration", comment: "") }
}

/// A completed pass with no usable text is a no-result outcome, never a newly
/// generated empty sidecar. Sparse but valid speech is not rejected by density.
struct CaptionNoContentError: LocalizedError, Sendable {
    var speech: Bool
    var errorDescription: String? {
        if speech { return NSLocalizedString("captions.error.noSpeech", comment: "") }
        return NSLocalizedString("captions.error.noSubtitleText", comment: "")
    }
}

// ── External service guard ───────────────────────────────────────────
//
// Speech, AssetInventory and Translation run in system processes. Any call can
// stall (service hung, XPC peer gone, network download frozen) without ever
// throwing. Callers must never wait on one forever: the single caption slot,
// the reservation gate and the download wait would all be held hostage.

/// A system speech/translation service stopped answering.
struct CaptionServiceTimeout: LocalizedError, Sendable {
    var errorDescription: String? { NSLocalizedString("captions.error.serviceUnresponsive", comment: "") }
}

/// A model download made no progress for too long (network stalled or lost).
struct CaptionDownloadStalled: LocalizedError, Sendable {
    var errorDescription: String? { NSLocalizedString("captions.error.network", comment: "") }
}

enum CaptionServiceGuard {
    /// Seconds a metadata query (locale lists, availability, reservations) may take.
    static let queryTimeout: Double = 30

    /// Every deadline and stall measurement uses this clock. It stops while the
    /// Mac sleeps: closing the lid mid-job must not read as an unresponsive
    /// service or a lost network the moment the Mac wakes.
    static let clock = SuspendingClock()

    /// Resolve with whichever finishes first: `operation`, or `watchdog` returning
    /// an error. The loser is cancelled and left to finish on its own; the caller
    /// is never held by an operation that ignores cancellation. Caller
    /// cancellation resolves immediately with CancellationError.
    static func race<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T,
                                  watchdog: @escaping @Sendable () async -> Error?) async throws -> T {
        let gate = CaptionResolveOnce<T>()
        let work = Task { do { gate.resolve(.success(try await operation())) } catch { gate.resolve(.failure(error)) } }
        let dog = Task {
            if let error = await watchdog(), !Task.isCancelled { gate.resolve(.failure(error)) }
        }
        defer { dog.cancel() }
        return try await withTaskCancellationHandler {
            do {
                return try await withCheckedThrowingContinuation { gate.install($0) }
            } catch {
                work.cancel()
                throw error
            }
        } onCancel: {
            gate.resolve(.failure(CancellationError()))
            work.cancel()
            dog.cancel()
        }
    }

    /// `operation` with a fixed deadline; a stall becomes CaptionServiceTimeout.
    static func withTimeout<T: Sendable>(_ seconds: Double,
                                         _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await race(operation) {
            do { try await Task.sleep(for: .seconds(seconds), clock: CaptionServiceGuard.clock) } catch { return nil }
            return CaptionServiceTimeout()
        }
    }

    /// Read errors that a network volume or a waking disk produces for a moment:
    /// worth reopening the file and reading the same window again. A missing
    /// file, a permission error, damaged data or an incomplete source is not.
    static func isTransientRead(_ error: Error?) -> Bool {
        guard let ns = error as NSError?,
              ns.domain == "SPCaptionAudioReader" || ns.domain == "SPCaptionSubtitleReader" else { return false }
        let transient: [Int32] = [EIO, ETIMEDOUT, ENOTCONN, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH,
                                  ENETRESET, ECONNRESET, ECONNABORTED, ESTALE, ENXIO, EAGAIN, EINTR]
        return transient.contains { -Int($0) == ns.code }
    }

    /// Waits before each reopen-and-retry of a window after a transient read error.
    /// Long enough for an SMB reconnect or a sleeping disk to spin up.
    static let readRetryDelays: [Double] = [2, 5, 15]

    static func pauseBeforeReadRetry(_ attempt: Int) async throws {
        try await Task.sleep(for: .seconds(readRetryDelays[attempt]), clock: clock)
    }

    /// One more attempt after a transient service failure (timeout, interrupted
    /// connection); any other error, or a second failure, is final.
    static func retryingOnce<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        do { return try await operation() } catch where isTransient(error) && !Task.isCancelled {
            return try await operation()
        }
    }

    /// Transient service failures worth one retry with a fresh session/analyzer:
    /// a timeout, or the XPC connection to the service being interrupted.
    static func isTransient(_ error: Error) -> Bool {
        if error is CaptionServiceTimeout { return true }
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain && (ns.code == 4097 || ns.code == 4099) // XPC interrupted / invalid
    }
}

/// Resumes a throwing continuation exactly once; a result that arrives before the
/// continuation is installed is replayed on install.
final class CaptionResolveOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var early: Result<T, Error>?
    private var done = false

    func install(_ c: CheckedContinuation<T, Error>) {
        let replay: Result<T, Error>? = lock.withLock {
            if done { let r = early; early = nil; return r }
            continuation = c
            return nil
        }
        if let replay { c.resume(with: replay) }
    }

    func resolve(_ result: Result<T, Error>) {
        let target: CheckedContinuation<T, Error>? = lock.withLock {
            guard !done else { return nil }
            done = true
            if let c = continuation { continuation = nil; return c }
            early = result
            return nil
        }
        target?.resume(with: result)
    }
}

/// The translation service answered, but with nothing usable for the batch.
struct CaptionTranslationUnserved: LocalizedError, Sendable {
    var errorDescription: String? { NSLocalizedString("captions.error.serviceUnresponsive", comment: "") }
}

enum CaptionTranslationCheck {
    /// A faulty service can "succeed" with empty strings or by echoing the input.
    /// Judge the batch, not single lines: one empty or unchanged line is legitimate
    /// (names, numbers, interjections). Only text with letters counts as evidence.
    enum Verdict: Equatable {
        /// Usable. `translated` = at least one lettered line came back non-empty and
        /// changed, which proves the service translates this language pair.
        case served(translated: Bool)
        /// Two or more lettered lines, every one empty. Never a usable answer.
        case empty
        /// Three or more lettered lines, every one unchanged. A broken service does
        /// this, but so does content that needs no translation (names, dialogue
        /// already in the target language), so the caller weighs it against what
        /// the service has done earlier in the same task.
        case echoed(lines: Int)
    }

    static func verdict(sources: [String], answers: [String]) -> Verdict {
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let pairs = zip(sources, answers)
            .filter { $0.0.unicodeScalars.contains(where: CharacterSet.letters.contains) }
            .map { (trimmed($0.0), trimmed($0.1)) }
        guard !pairs.isEmpty else { return .served(translated: false) }
        let unchanged: (String, String) -> Bool = { $0.caseInsensitiveCompare($1) == .orderedSame }
        if pairs.count >= 2, pairs.allSatisfy({ $0.1.isEmpty }) { return .empty }
        if pairs.count >= 3, pairs.allSatisfy({ unchanged($0.0, $0.1) }) { return .echoed(lines: pairs.count) }
        return .served(translated: pairs.contains { !$0.1.isEmpty && !unchanged($0.0, $0.1) })
    }

    /// Echoed lines tolerated before the service has translated anything in this
    /// task. Speech and embedded-track jobs translate one window at a time, so a
    /// batch is often only a handful of sentences: a few echoed ones are ordinary
    /// content, while a service that never translates crosses this within the
    /// first minutes (a subtitle-file batch of 100-200 lines crosses it at once).
    static let unprovenEchoLimit = 20
}
