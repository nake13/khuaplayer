import AppKit
import Foundation
import Translation

// Translation adapter for macOS 26 and later. The headless session requires
// installed language packs; downloads use a separately loaded UI framework.
// Prefer high-fidelity translation where supported, batch complete sentences,
// and normalize Chinese output to the requested writing system.
@available(macOS 26.0, *)
final class CaptionTranslator {
    enum TranslatorError: LocalizedError {
        case notInstalled
        case unsupported

        var errorDescription: String? {
            switch self {
            case .notInstalled: return NSLocalizedString("captions.error.translationNotInstalled", comment: "")
            case .unsupported: return NSLocalizedString("captions.error.translationPairUnsupported", comment: "")
            }
        }
    }

    let source: Locale.Language
    let target: Locale.Language
    private var session: TranslationSession?
    private let normalizeTransform: StringTransform?
    // Evidence across the batches of one task (see translateBatchReliably).
    private var provenWorking = false   // the service has returned a real translation
    private var unprovenEchoLines = 0   // echoed lines accepted before any such proof

    init(source: Locale.Language, target: Locale.Language) {
        self.source = source
        self.target = target
        let t = target.minimalIdentifier.lowercased()
        if t == "zh" || t.hasPrefix("zh-hans") || t == "zh-cn" {
            normalizeTransform = StringTransform("Hant-Hans")
        } else if t.hasPrefix("zh-hant") || t == "zh-tw" || t == "zh-hk" {
            normalizeTransform = StringTransform("Hans-Hant")
        } else {
            normalizeTransform = nil
        }
    }

    // The Translation service runs out of process; every call is bounded so a
    // hung service surfaces as an error instead of an endless wait.
    static func supportedLanguages() async throws -> [Locale.Language] {
        try await CaptionServiceGuard.withTimeout(CaptionServiceGuard.queryTimeout) {
            await LanguageAvailability().supportedLanguages
        }
    }

    static func status(source: Locale.Language, target: Locale.Language) async throws -> LanguageAvailability.Status {
        try await CaptionServiceGuard.withTimeout(CaptionServiceGuard.queryTimeout) {
            CaptionUncheckedBox(await LanguageAvailability().status(from: source, to: target))
        }.value
    }

    private func makeSession() -> TranslationSession {
        if #available(macOS 26.4, *) {
            return TranslationSession(installedSource: source, target: target, preferredStrategy: .highFidelity)
        }
        return TranslationSession(installedSource: source, target: target)
    }

    /// Create and warm a session on demand. Missing assets throw notInstalled so
    /// the caller can present the download host.
    func prepare() async throws {
        try Task.checkCancellation()
        if session != nil { return }
        let st = try await Self.status(source: source, target: target)
        try Task.checkCancellation()
        switch st {
        case .installed: break
        case .supported: throw TranslatorError.notInstalled
        default: throw TranslatorError.unsupported
        }
        // The session is used only by this job; the only concurrent operation in the
        // cancellation handler is the framework's own cancel().
        // A transient failure (timeout, interrupted service, internal error) gets
        // one more attempt with a brand-new session.
        var attempt = 0
        var s: TranslationSession
        do {
            while true {
                nonisolated(unsafe) let candidate = makeSession()
                do {
                    try await CaptionServiceGuard.withTimeout(120) {
                        try await withTaskCancellationHandler {
                            try Task.checkCancellation()
                            try await candidate.prepareTranslation()
                            try Task.checkCancellation()
                        } onCancel: {
                            candidate.cancel()
                        }
                    }
                    s = candidate
                    break
                } catch where attempt == 0 && !Task.isCancelled && Self.isRetryable(error) {
                    candidate.cancel()
                    attempt += 1
                }
            }
        } catch TranslationError.notInstalled {
            // The availability query said installed, yet the session cannot load the
            // pack (interrupted install): name the fix instead of "Unable to Translate".
            throw TranslatorError.notInstalled
        }
        session = s
    }

    /// Translate in input order, using batches of at most 200 sentences.
    func translate(_ texts: [String]) async throws -> [String] {
        var out: [String] = []
        out.reserveCapacity(texts.count)
        var i = 0
        while i < texts.count {
            try Task.checkCancellation()
            let end = min(texts.count, i + 200)
            let batch = Array(texts[i..<end])
            out += try await translateBatchReliably(batch)
            i = end
        }
        return out
    }

    /// One batch with a deadline. A timeout, an interrupted service connection or
    /// an internal service error drops the session and retries once with a new one.
    ///
    /// A batch that comes back all empty or all unchanged is retried the same way.
    /// If the fresh session answers the same:
    /// - all empty is a service fault;
    /// - all unchanged is accepted once this task has seen the service translate
    ///   other lines, because then these lines simply need no translation (a scene
    ///   in the target language, names, interjections). Speech and embedded-track
    ///   jobs send one window per batch, so such a batch is only a few sentences;
    ///   treating it as a fault failed the whole task, and failed it again on every
    ///   rerun. Before any proof, echoed lines are accepted up to a small total, so
    ///   a service that never translates still fails early.
    private func translateBatchReliably(_ batch: [String]) async throws -> [String] {
        var retried = false
        while true {
            do {
                let out = try await translateBatch(batch)
                guard out.count == batch.count else { return out } // reported as incomplete by the engine
                switch CaptionTranslationCheck.verdict(sources: batch, answers: out) {
                case .served(let translated):
                    if translated { provenWorking = true }
                    return out
                case .empty:
                    if retried { throw CaptionTranslationUnserved() }
                case .echoed(let lines):
                    if retried {
                        if !provenWorking {
                            unprovenEchoLines += lines
                            if unprovenEchoLines >= CaptionTranslationCheck.unprovenEchoLimit {
                                throw CaptionTranslationUnserved()
                            }
                        }
                        return out
                    }
                }
                retried = true
                session?.cancel()
                session = nil
            } catch where !retried && !Task.isCancelled && Self.isRetryable(error) {
                retried = true
                session?.cancel()
                session = nil
            }
        }
    }

    private static func isRetryable(_ error: Error) -> Bool {
        CaptionServiceGuard.isTransient(error) || TranslationError.internalError ~= error
    }

    private func translateBatch(_ batch: [String]) async throws -> [String] {
        try await prepare()
        guard let session else { throw TranslatorError.notInstalled }
        nonisolated(unsafe) let active = session
        let reqs = batch.enumerated().map {
            TranslationSession.Request(sourceText: $0.element, clientIdentifier: "\($0.offset)")
        }
        nonisolated(unsafe) let requests = reqs
        let resps: [TranslationSession.Response]
        do {
            resps = try await CaptionServiceGuard.withTimeout(180) {
                CaptionUncheckedBox(try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    let result = try await active.translations(from: requests)
                    try Task.checkCancellation()
                    return result
                } onCancel: {
                    active.cancel()
                })
            }.value
        } catch TranslationError.notInstalled {
            // The languages were removed in System Settings while translating.
            throw TranslatorError.notInstalled
        }
        // Pair by the identifier we sent, not by position: the service does not
        // promise to keep order, and a missing answer must not shift every later
        // line onto the wrong subtitle. Missing answers leave a short result,
        // which the engine reports as an incomplete translation.
        var byID: [String: String] = [:]
        for r in resps { if let id = r.clientIdentifier { byID[id] = normalize(r.targetText) } }
        var out: [String] = []
        out.reserveCapacity(batch.count)
        for index in batch.indices {
            guard let text = byID["\(index)"] else { return out }
            out.append(text)
        }
        return out
    }

    func normalize(_ text: String) -> String {
        guard let normalizeTransform else { return text }
        return text.applyingTransform(normalizeTransform, reverse: false) ?? text
    }
}

// The download UI framework is embedded but not linked into the startup path.
// Load it on demand and invoke its Objective-C download entry point.
@available(macOS 26.0, *)
enum CaptionDownloadHostLoader {
    enum LoadError: LocalizedError {
        case frameworkMissing, classMissing
        var errorDescription: String? { NSLocalizedString("captions.error.downloadHostMissing", comment: "") }
    }

    private typealias DownloadIMP = @convention(c) (AnyObject, Selector, NSString, NSString, NSWindow?, NSString,
                                                    @escaping (NSError?) -> Void) -> Void
    private typealias CancelIMP = @convention(c) (AnyObject, Selector, NSString) -> Void

    @MainActor
    private static func cancel(_ requestID: String) {
        guard let cls = NSClassFromString("SPCaptionDownloadHost") else { return }
        let sel = NSSelectorFromString("cancelWithRequestID:")
        guard let method = class_getClassMethod(cls, sel) else { return }
        let imp = unsafeBitCast(method_getImplementation(method), to: CancelIMP.self)
        imp(cls, sel, requestID as NSString)
    }

    @MainActor
    static func download(source: Locale.Language, target: Locale.Language, window: NSWindow?) async throws {
        try Task.checkCancellation()
        guard let url = Bundle.main.privateFrameworksURL?
            .appendingPathComponent("KhuaPlayerCaptionsUI.framework"),
              let bundle = Bundle(url: url) else { throw LoadError.frameworkMissing }
        if !bundle.isLoaded { try bundle.loadAndReturnError() }
        guard let cls = bundle.classNamed("SPCaptionDownloadHost") ?? NSClassFromString("SPCaptionDownloadHost")
        else { throw LoadError.classMissing }
        let sel = NSSelectorFromString("downloadWithSource:target:window:requestID:completion:")
        guard let method = class_getClassMethod(cls, sel) else { throw LoadError.classMissing }
        let imp = unsafeBitCast(method_getImplementation(method), to: DownloadIMP.self)
        let requestID = UUID().uuidString
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                imp(cls, sel, source.minimalIdentifier as NSString, target.minimalIdentifier as NSString, window,
                    requestID as NSString) { err in
                    if let err, err.domain == NSCocoaErrorDomain, err.code == NSUserCancelledError {
                        cont.resume(throwing: CancellationError())
                    } else if let err, err.domain == "SPCaptionDownloadHost" {
                        cont.resume(throwing: CaptionServiceTimeout())
                    } else if let err {
                        cont.resume(throwing: err)
                    } else {
                        cont.resume()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in cancel(requestID) }
        }
        try Task.checkCancellation()
    }
}
