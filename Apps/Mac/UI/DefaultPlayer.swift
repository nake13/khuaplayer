import AppKit
import UniformTypeIdentifiers

/// A window content controller that can show a one-line, self-dismissing
/// notice (welcome list or playback area) instead of a modal alert.
@MainActor
protocol SPTransientNoticePresenting: AnyObject {
    func showTransientNotice(_ text: String)
}

// ── Set as Default Player (App-menu panel, no separate settings page) ──
//
// The selected formats are associated with this app one UTI at a time through
// NSWorkspace.setDefaultApplication. Keep this list synchronized with
// CFBundleDocumentTypes in project.yml; LaunchServices only permits types that
// the app declares in Info.plist.
//
// Default selection policy: leave formats with broad built-in system support
// unchecked (MP4/MOV/M4V/3GP and MP3/M4A/AAC/WAV/AIFF). Recommend formats that
// commonly require a dedicated media player (MKV/WebM/FLV/RMVB/FLAC/OGG and
// similar). Formats already associated with this app are always selected.
// Niche production and elementary-stream formats (MXF/DV/AV1/VVC/CAVS/DNx)
// stay declared and openable but are not recommended: raw elementary streams
// have no container timeline, so duration and seeking are incomplete, and a
// one-click default should not take them over.
@MainActor
enum SPDefaultPlayer {
    struct Format: Sendable {
        let label: String        // Format names are product terms, not localized.
        let exts: [String]
        let isVideo: Bool
        let recommended: Bool    // Initial state according to the policy above.
    }

    // Keep synchronized with CFBundleDocumentTypes in project.yml. The order
    // is also the consent order (video before audio, common before niche):
    // macOS asks once per changed type, so a user who stops midway keeps the
    // formats that matter most.
    nonisolated static let formats: [Format] = [
        Format(label: "MKV", exts: ["mkv"], isVideo: true, recommended: true),
        Format(label: "MP4 / M4V", exts: ["mp4", "m4v"], isVideo: true, recommended: false),
        Format(label: "MOV", exts: ["mov"], isVideo: true, recommended: false),
        Format(label: "WebM", exts: ["webm"], isVideo: true, recommended: true),
        Format(label: "AVI", exts: ["avi"], isVideo: true, recommended: true),
        Format(label: "TS / M2TS", exts: ["ts", "m2ts", "mts"], isVideo: true, recommended: true),
        Format(label: "FLV", exts: ["flv"], isVideo: true, recommended: true),
        Format(label: "WMV", exts: ["wmv"], isVideo: true, recommended: true),
        Format(label: "MPG / MPEG", exts: ["mpg", "mpeg"], isVideo: true, recommended: true),
        Format(label: "3GP", exts: ["3gp"], isVideo: true, recommended: false),
        Format(label: "RM / RMVB", exts: ["rm", "rmvb"], isVideo: true, recommended: true),
        Format(label: "MXF", exts: ["mxf"], isVideo: true, recommended: false),
        Format(label: "DV", exts: ["dv"], isVideo: true, recommended: false),
        Format(label: "AV1 / OBU", exts: ["av1", "obu"], isVideo: true, recommended: false),
        Format(label: "VVC / H.266", exts: ["vvc", "h266"], isVideo: true, recommended: false),
        Format(label: "CAVS", exts: ["cavs"], isVideo: true, recommended: false),
        Format(label: "DNxHD / DNxHR", exts: ["dnxhd", "dnxhr"], isVideo: true, recommended: false),
        Format(label: "MP3", exts: ["mp3"], isVideo: false, recommended: false),
        Format(label: "M4A / AAC", exts: ["m4a", "aac"], isVideo: false, recommended: false),
        Format(label: "FLAC", exts: ["flac"], isVideo: false, recommended: true),
        Format(label: "WAV / AIFF", exts: ["wav", "aiff", "aif"], isVideo: false, recommended: false),
        Format(label: "OGG / Opus", exts: ["ogg", "opus"], isVideo: false, recommended: true),
        Format(label: "APE / WavPack / TTA", exts: ["ape", "wv", "tta"], isVideo: false, recommended: true),
        Format(label: "AC3 / DTS", exts: ["ac3", "dts"], isVideo: false, recommended: true),
        Format(label: "MKA", exts: ["mka"], isVideo: false, recommended: true),
        Format(label: "AMR", exts: ["amr"], isVideo: false, recommended: true),
    ]

    /// Resolve an extension to a UTI while anchoring its media semantics.
    /// A bare lookup for extensions such as "ts" can select an unrelated
    /// dynamic UTI; declared extensions resolve to the types imported by the
    /// app's Info.plist.
    nonisolated static func resolveType(ext: String, isVideo: Bool) -> UTType? {
        UTType(filenameExtension: ext,
               conformingTo: isVideo ? .movie : .audio)
    }

    private static func isCurrentDefault(_ format: Format) -> Bool {
        guard let type = resolveType(ext: format.exts[0], isVideo: format.isVideo),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: type)
        else { return false }
        return handler.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }

    // MARK: - Consent accounting
    //
    // Since macOS 26.4 every default-handler change asks the user through a
    // system dialog, one dialog per changed UTI, with no batch API (the
    // deprecated LSSetDefaultRoleHandlerForContentType asks too). A type that
    // already opens in this app changes nothing and is not asked. The count
    // shown before applying is therefore the number of selected types that
    // currently resolve elsewhere.

    /// Deduplicated UTIs for a selection, in selection order.
    nonisolated static func contentTypes(
        for picked: [Format]
    ) -> (types: [UTType], unresolved: Int) {
        var seen: Set<String> = []
        var types: [UTType] = []
        var unresolved = 0
        for f in picked {
            for ext in f.exts {
                guard let t = resolveType(ext: ext, isVideo: f.isVideo) else {
                    unresolved += 1
                    continue
                }
                if seen.insert(t.identifier).inserted { types.append(t) }
            }
        }
        return (types, unresolved)
    }

    /// Whether a type already opens in a registered copy of this app. Copies
    /// are matched by bundle identifier, as LaunchServices stores handlers.
    /// Queries LaunchServices (~0.5 ms per type).
    nonisolated static func opensInThisApp(_ type: UTType,
                                           bundleID: String?) -> Bool {
        guard let handler = NSWorkspace.shared.urlForApplication(toOpen: type),
              let info = CFBundleCopyInfoDictionaryForURL(handler as CFURL)
                as? [String: Any]
        else { return false }
        return (info["CFBundleIdentifier"] as? String) == bundleID
    }

    /// The prior-notice line for `count` pending consent dialogs, or "".
    static func consentNotice(_ count: Int) -> String {
        count > 0 ? L("defaultPlayer.consent.notice", count) : ""
    }

    /// The user declined a consent dialog ("Keep"): NSWorkspace reports
    /// userCanceledErr wrapped in a Cocoa error.
    nonisolated static func isDeclined(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain, e.code == NSUserCancelledError { return true }
        if e.domain == NSOSStatusErrorDomain, e.code == userCanceledErr { return true }
        if let underlying = e.userInfo[NSUnderlyingErrorKey] as? Error {
            return isDeclined(underlying)
        }
        return false
    }

    // MARK: - Welcome-page offer

    /// Records whether the app has applied a default-format selection.
    nonisolated static let appliedDefaultsKey = "sp.defaultPlayer.applied"
    /// Representative extensions for the most recently applied selection.
    nonisolated static let appliedExtsDefaultsKey = "sp.defaultPlayer.appliedExts"
    /// Legacy video-only snapshot; read as a fallback, never written.
    nonisolated static let appliedVideoExtsDefaultsKey =
        "sp.defaultPlayer.appliedVideoExts"

    /// The stored selection, or nil when the user never completed the panel.
    nonisolated private static func appliedExtsSnapshot(
        _ defaults: UserDefaults
    ) -> [String]? {
        defaults.stringArray(forKey: appliedExtsDefaultsKey)
            ?? defaults.stringArray(forKey: appliedVideoExtsDefaultsKey)
    }
    nonisolated static let welcomeDismissedDefaultsKey =
        "sp.defaultPlayer.welcomeDismissed"
    nonisolated static let promptShownDefaultsKey = "sp.defaultPlayer.promptShown"

    static func markWelcomeDismissed() {
        UserDefaults.standard.set(true, forKey: welcomeDismissedDefaultsKey)
    }

    /// Persist the requested selection for later status checks and restoration.
    private static func recordApplied(_ picked: [Format]) {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: appliedDefaultsKey)
        defaults.set(picked.map { $0.exts[0] }, forKey: appliedExtsDefaultsKey)
    }

    /// Completion feedback shared by the panel and the first-run prompt. Full
    /// success is a transient notice in the host window: the user just chose
    /// this, an alert that only says "done" adds a click. Partial failure still
    /// needs a readable alert.
    private static func presentCompletion(_ outcome: Outcome,
                                          over window: NSWindow?) {
        let summary = outcome.declined
            ? L("defaultPlayer.stopped.message", outcome.ok, outcome.unchanged)
            : L("defaultPlayer.done.message", outcome.ok)
        if outcome.failed == 0,
           let presenter = window?.contentViewController as? SPTransientNoticePresenting {
            presenter.showTransientNotice(summary)
            return
        }
        let done = NSAlert()
        done.alertStyle = outcome.failed == 0 ? .informational : .warning
        done.messageText = L("defaultPlayer.done.title")
        done.informativeText = outcome.failed == 0
            ? summary
            : summary + "\n" + L("defaultPlayer.fail.message", outcome.failed)
        done.addButton(withTitle: L("privacy.summary.ok"))
        if let window {
            done.beginSheetModal(for: window)
        } else {
            _ = done.runModal()
        }
    }

    // MARK: - First-run prompt

    /// The first-run prompt is shown at most once.
    static var shouldPresentFirstRunPrompt: Bool {
        !UserDefaults.standard.bool(forKey: promptShownDefaultsKey)
    }

    /// Present the first-run prompt and report when setup is deferred. The
    /// pending-consent count is probed off the main thread first; the prompt
    /// is skipped (and stays unshown) if the host window closes meanwhile.
    static func presentFirstRunPrompt(over window: NSWindow?,
                                      onDeferred: (() -> Void)? = nil) {
        let bundleID = Bundle.main.bundleIdentifier
        Task { @MainActor in
            let pending = await Task.detached(priority: .userInitiated) {
                contentTypes(for: formats).types
                    .filter { !opensInThisApp($0, bundleID: bundleID) }.count
            }.value
            guard let window, window.isVisible else { return }
            presentFirstRunPrompt(over: window, pendingConsents: pending,
                                  onDeferred: onDeferred)
        }
    }

    private static func presentFirstRunPrompt(over window: NSWindow,
                                              pendingConsents: Int,
                                              onDeferred: (() -> Void)?) {
        UserDefaults.standard.set(true, forKey: promptShownDefaultsKey)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L("defaultPlayer.prompt.title")
        let notice = consentNotice(pendingConsents)
        alert.informativeText = notice.isEmpty
            ? L("defaultPlayer.prompt.message")
            : L("defaultPlayer.prompt.message") + "\n\n" + notice
        alert.addButton(withTitle: L("defaultPlayer.apply"))
        alert.addButton(withTitle: L("defaultPlayer.prompt.customize"))
        alert.addButton(withTitle: L("defaultPlayer.prompt.later"))
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .alertFirstButtonReturn:
                associate(formats, over: window)
            case .alertSecondButtonReturn:
                presentDialog(over: window)
            default:
                onDeferred?()
            }
        }
        Task { @MainActor in
            handleResponse(await alert.beginSheetModal(for: window))
        }
    }

    enum WelcomeOffer: Sendable {
        case none
        case setup   // Never associated: offer initial setup.
        case restore // Applied formats were mostly taken over: offer restore.
    }

    /// How the current default handler of a video type relates to this app.
    ///
    /// LaunchServices prefers a claim that names the type (or its filename
    /// extension) over a generic public.movie claim, regardless of rank. A
    /// type that only this app names therefore resolves to this app on its
    /// own, without any user choice (for example app-private imported types,
    /// or MKV on a system with no other player that declares it). Such a
    /// binding is neither evidence that setup already happened nor a format
    /// that another app could take over.
    enum Ownership: Sendable, Equatable {
        case elsewhere    // Another app, or no app, opens the type.
        case chosen       // This app opens it although another app names it.
        case uncontested  // This app opens it because no other app names it.
    }

    /// Pure offer decision over probed ownerships; no LaunchServices access.
    /// Uncontested types are neutral: they neither mark a never-configured
    /// system as configured nor dilute the restore majority.
    nonisolated static func welcomeOffer(applied: Bool,
                                         ownerships: [Ownership]) -> WelcomeOffer {
        if applied {
            let tracked = ownerships.filter { $0 != .uncontested }
            let lost = tracked.filter { $0 == .elsewhere }.count
            return lost * 2 > tracked.count ? .restore : .none
        }
        return ownerships.contains(.chosen) ? .none : .setup
    }

    /// Whether CFBundleDocumentTypes entries name a content type directly. An
    /// entry that lists LSItemContentTypes is matched by those types only;
    /// filename extensions count only for extension-based entries.
    nonisolated static func documentTypes(_ docs: [[String: Any]],
                                          name identifier: String,
                                          extensions tags: Set<String>) -> Bool {
        docs.contains { doc in
            if let types = doc["LSItemContentTypes"] as? [String] {
                return types.contains(identifier)
            }
            let declared = doc["CFBundleTypeExtensions"] as? [String] ?? []
            return declared.contains { tags.contains($0.lowercased()) }
        }
    }

    /// Probe ownership for representative video extensions. This queries
    /// LaunchServices and may read other applications' Info.plist files, so
    /// it must run off the main thread. Registered copies are matched by
    /// bundle identifier rather than file URL.
    nonisolated static func probeOwnership(exts: [String],
                                           bundleID: String?) -> [Ownership] {
        let workspace = NSWorkspace.shared
        // Per-probe Info.plist cache. CFBundleCopyInfoDictionaryForURL does
        // not register process-wide bundle objects for other applications.
        var infoCache: [URL: [String: Any]] = [:]
        func info(_ app: URL) -> [String: Any] {
            let key = app.standardizedFileURL
            if let cached = infoCache[key] { return cached }
            let dict = CFBundleCopyInfoDictionaryForURL(key as CFURL)
                as? [String: Any] ?? [:]
            infoCache[key] = dict
            return dict
        }
        func isSelf(_ app: URL) -> Bool {
            (info(app)["CFBundleIdentifier"] as? String) == bundleID
        }
        func names(_ app: URL, _ type: UTType, _ tags: Set<String>) -> Bool {
            documentTypes(info(app)["CFBundleDocumentTypes"] as? [[String: Any]] ?? [],
                          name: type.identifier, extensions: tags)
        }
        var generic: Set<URL>?  // Applications that open public.movie itself.
        return exts.map { ext in
            guard let type = resolveType(ext: ext, isVideo: true),
                  let handler = workspace.urlForApplication(toOpen: type),
                  isSelf(handler)
            else { return .elsewhere }
            let genericApps = generic ?? Set(
                workspace.urlsForApplications(toOpen: .movie)
                    .map(\.standardizedFileURL))
            generic = genericApps
            let candidates = workspace.urlsForApplications(toOpen: type)
                .map(\.standardizedFileURL)
            // An app that opens this type but not generic movies claims the
            // type specifically; no declaration read is needed.
            if candidates.contains(where: { !genericApps.contains($0) && !isSelf($0) }) {
                return .chosen
            }
            // A generic claimant can also name the type itself (the system
            // player names AVI/MPEG/DV besides public.movie) and would then
            // win by rank unless the user chose this app.
            let tags = Set((type.tags[.filenameExtension] ?? [ext])
                .map { $0.lowercased() })
            let named = candidates.contains {
                genericApps.contains($0) && !isSelf($0) && names($0, type, tags)
            }
            return named ? .chosen : .uncontested
        }
    }

    /// Evaluate the welcome-page offer without blocking the main actor.
    /// Previously applied selections offer restoration after a majority of
    /// their contested video formats no longer resolve to this app.
    static func evaluateWelcomeOffer(
        completion: @escaping @MainActor (WelcomeOffer) -> Void
    ) {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: welcomeDismissedDefaultsKey) else {
            completion(.none)
            return
        }
        let applied = defaults.bool(forKey: appliedDefaultsKey)
        // Monitor video associations; retain audio entries for restoration.
        let videoExts = Set(formats.filter(\.isVideo).map { $0.exts[0] })
        let snapshot = applied
            ? (appliedExtsSnapshot(defaults) ?? []).filter(videoExts.contains)
            : []
        if applied, snapshot.isEmpty {
            completion(.none) // Audio-only association has nothing to guard.
            return
        }
        // Never-applied systems probe the recommended video formats; applied
        // systems probe the stored selection.
        let probeExts = applied
            ? snapshot
            : formats.filter { $0.isVideo && $0.recommended }.map { $0.exts[0] }
        let bundleID = Bundle.main.bundleIdentifier
        DispatchQueue.global(qos: .utility).async {
            let ownerships = probeOwnership(exts: probeExts, bundleID: bundleID)
            let offer = welcomeOffer(applied: applied, ownerships: ownerships)
            if ProcessInfo.processInfo.environment["SP_DEBUG"] != nil {
                NSLog("[DefaultPlayer] Welcome offer: applied=%d snapshot=%d uncontested=%d result=%@",
                      applied ? 1 : 0, snapshot.count,
                      ownerships.filter { $0 == .uncontested }.count,
                      String(describing: offer))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(offer) }
            }
        }
    }

    /// Present the format-selection panel from the App menu or the welcome
    /// link. `onApplied` fires after the user confirms a non-empty selection.
    static func presentDialog(over window: NSWindow?,
                              onApplied: (() -> Void)? = nil) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L("defaultPlayer.title")
        alert.informativeText = L("defaultPlayer.message")
        alert.addButton(withTitle: L("defaultPlayer.apply"))
        alert.addButton(withTitle: L("defaultPlayer.cancel"))

        // Preset buttons apply either the recommended set or every format;
        // every selection change refreshes the consent notice.
        @MainActor final class SelectionRelay: NSObject {
            var boxes: [NSButton] = []
            var recommendedStates: [Bool] = []
            var onChange: (() -> Void)?
            @objc func toggled(_ sender: Any?) { onChange?() }
            @objc func selectRecommended(_ sender: Any?) {
                for (box, on) in zip(boxes, recommendedStates) {
                    box.state = on ? .on : .off
                }
                onChange?()
            }
            @objc func selectAll(_ sender: Any?) {
                for box in boxes { box.state = .on }
                onChange?()
            }
        }
        let relay = SelectionRelay()

        var checkboxes: [(Format, NSButton)] = []
        // Prefer the stored selection; also retain current app associations.
        let savedExts = appliedExtsSnapshot(UserDefaults.standard).map(Set.init)
        func column(video: Bool, header: String) -> NSStackView {
            let col = NSStackView()
            col.orientation = .vertical
            col.alignment = .leading
            col.spacing = 4
            let title = NSTextField(labelWithString: header)
            title.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
            col.addArrangedSubview(title)
            for f in formats where f.isVideo == video {
                let box = NSButton(checkboxWithTitle: f.label, target: nil, action: nil)
                let preselected = savedExts?.contains(f.exts[0]) ?? f.recommended
                box.state = (preselected || isCurrentDefault(f)) ? .on : .off
                box.target = relay
                box.action = #selector(SelectionRelay.toggled(_:))
                col.addArrangedSubview(box)
                checkboxes.append((f, box))
            }
            return col
        }
        let columns = NSStackView(views: [
            column(video: true, header: L("defaultPlayer.video")),
            column(video: false, header: L("defaultPlayer.audio")),
        ])
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.spacing = 24

        relay.boxes = checkboxes.map(\.1)
        relay.recommendedStates = checkboxes.map(\.0.recommended)
        func presetButton(_ title: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, target: relay, action: action)
            b.controlSize = .small
            b.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            return b
        }
        let hint = NSTextField(labelWithString: L("defaultPlayer.recommendedHint"))
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        let presetRow = NSStackView(views: [
            presetButton(L("defaultPlayer.recommended"),
                         #selector(SelectionRelay.selectRecommended(_:))),
            presetButton(L("defaultPlayer.selectAll"),
                         #selector(SelectionRelay.selectAll(_:))),
            hint,
        ])
        presetRow.orientation = .horizontal
        presetRow.alignment = .centerY
        presetRow.spacing = 8

        // Types per checkbox that do not open here yet, i.e. one consent
        // dialog each. Probed once on panel construction (~10–25 ms).
        let bundleID = Bundle.main.bundleIdentifier
        let pendingIDs: [Set<String>] = checkboxes.map { f, _ in
            Set(contentTypes(for: [f]).types
                .filter { !opensInThisApp($0, bundleID: bundleID) }
                .map(\.identifier))
        }
        let consent = NSTextField(wrappingLabelWithString: consentNotice(99))
        consent.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        consent.textColor = .secondaryLabelColor
        consent.preferredMaxLayoutWidth = 420
        relay.onChange = {
            var ids: Set<String> = []
            for ((_, box), pending) in zip(checkboxes, pendingIDs) where box.state == .on {
                ids.formUnion(pending)
            }
            consent.stringValue = consentNotice(ids.count)
        }

        let root = NSStackView(views: [presetRow, columns, consent])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        // Size with the longest notice so later updates never shift layout.
        root.frame = NSRect(x: 0, y: 0, width: 420,
                            height: root.fittingSize.height)
        relay.onChange?()
        alert.accessoryView = root

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            withExtendedLifetime(relay) {}
            guard response == .alertFirstButtonReturn else { return }
            let picked = checkboxes.filter { $0.1.state == .on }.map(\.0)
            guard !picked.isEmpty else { return }
            associate(picked, over: window)
            onApplied?()
        }

        if let window, window.isVisible {
            Task { @MainActor in
                handleResponse(await alert.beginSheetModal(for: window))
            }
        } else {
            handleResponse(withExtendedLifetime(relay) { alert.runModal() })
        }
    }

    struct Outcome: Sendable {
        var ok = 0          // Associated now, or already opening here.
        var failed = 0      // Unresolved extensions and refused changes.
        var unchanged = 0   // Left as is after the user declined.
        var declined = false
        var associated: Set<String> = []  // Type identifiers opening here.
    }

    /// Record, apply and report a confirmed selection. When the user declines
    /// a consent dialog the remaining types are not asked, and the stored
    /// selection is narrowed to what was actually associated so the welcome
    /// page does not offer to "restore" formats the user chose to keep.
    private static func associate(_ picked: [Format], over window: NSWindow?) {
        recordApplied(picked)
        apply(formats: picked) { outcome in
            if outcome.declined {
                recordApplied(picked.filter { f in
                    resolveType(ext: f.exts[0], isVideo: f.isVideo)
                        .map { outcome.associated.contains($0.identifier) } ?? false
                })
            }
            presentCompletion(outcome, over: window)
        }
    }

    /// Associate deduplicated UTIs in selection order, one at a time, and
    /// complete on the main actor. Types already opening here are skipped
    /// (they would not prompt and change nothing). The first declined consent
    /// dialog stops the run: the user answered for the remaining types too.
    static func apply(formats picked: [Format],
                      completion: @escaping @MainActor (Outcome) -> Void) {
        let bundleID = Bundle.main.bundleIdentifier
        let appURL = Bundle.main.bundleURL
        DispatchQueue.global(qos: .userInitiated).async {
            let (types, unresolved) = contentTypes(for: picked)
            var outcome = Outcome(failed: unresolved)
            var pending: [UTType] = []
            for t in types {
                if opensInThisApp(t, bundleID: bundleID) {
                    outcome.ok += 1
                    outcome.associated.insert(t.identifier)
                } else {
                    pending.append(t)
                }
            }
            if ProcessInfo.processInfo.environment["SP_DEBUG"] != nil {
                NSLog("[DefaultPlayer] apply: types=%d already=%d pending=%d unresolved=%d",
                      types.count, outcome.ok, pending.count, unresolved)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    applyNext(pending[...], appURL: appURL, outcome: outcome,
                              completion: completion)
                }
            }
        }
    }

    private static func applyNext(_ pending: ArraySlice<UTType>, appURL: URL,
                                  outcome: Outcome,
                                  completion: @escaping @MainActor (Outcome) -> Void) {
        guard let type = pending.first else {
            completion(outcome)
            return
        }
        let identifier = type.identifier
        NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: type) { error in
            let declined = error.map(isDeclined) ?? false
            let errorDescription = error?.localizedDescription
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    var next = outcome
                    if declined {
                        next.declined = true
                        next.unchanged = pending.count
                        if ProcessInfo.processInfo.environment["SP_DEBUG"] != nil {
                            NSLog("[DefaultPlayer] %@ declined; %d types left unchanged",
                                  identifier, pending.count)
                        }
                        completion(next)
                        return
                    }
                    if let errorDescription {
                        NSLog("[DefaultPlayer] %@ failed: %@", identifier, errorDescription)
                        next.failed += 1
                    } else {
                        next.ok += 1
                        next.associated.insert(identifier)
                    }
                    applyNext(pending.dropFirst(), appURL: appURL, outcome: next,
                              completion: completion)
                }
            }
        }
    }

#if !SP_APP_STORE
    /// Headless test hook (`SP_SETDEFAULT_TEST=ext1,ext2`) for validating UTI
    /// resolution and LaunchServices association without presenting the panel.
    static func handleTestHook() {
        guard let spec = ProcessInfo.processInfo
            .environment["SP_SETDEFAULT_TEST"] else { return }
        let exts = spec.split(separator: ",").map(String.init)
        let picked = formats.filter { !Set($0.exts).isDisjoint(with: exts) }
        NSLog("[DefaultPlayer] test hook: exts=%@ picked=%d", spec, picked.count)
        apply(formats: picked) { outcome in
            NSLog("[DefaultPlayer] test hook finished: ok=%d failed=%d unchanged=%d declined=%d",
                  outcome.ok, outcome.failed, outcome.unchanged, outcome.declined ? 1 : 0)
        }
    }
#endif
}
