import AVFoundation
import CallKit
import QuartzCore
import SwiftUI
import UIKit

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    enum Phase { case setup, stage }

    enum LoadState: Equatable {
        case idle
        case searching
        case downloading
        case ready
        case failed(String)
    }

    @Published var phase: Phase = .setup
    @Published var query = ""
    @Published private(set) var results: [PreviewTrack] = []
    @Published private(set) var selected: PreviewTrack?
    /// Last track that reached `.ready` in `select()` — survives brief clears before library record.
    private(set) var lastReadyTrack: PreviewTrack?
    /// Last song locked/loaded during Voice Perform — shown on Home after disarm until the next Perform.
    @Published private(set) var performSessionDisplayTrack: PreviewTrack?
    @Published private(set) var loadState: LoadState = .idle
    @Published private(set) var isArmed = false
    @Published private(set) var isAudible = false
    @Published private(set) var timings = ""
    @Published var showDebugOverlay = false
    /// Mid-perform Manual input: quick song search overlay after the input rail commits to Manual.
    @Published var performManualQuickEntryPresented = false
    @Published private(set) var probeResults: [PrivateProbes.Result] = []

    let previews = PreviewService()
    let audio = RingtoneAudioEngine()
    let calls = CallMonitor()
    /// Interference ringtone in Perform (Song card › Interference ringtone): ringtone → hand → song.
    let interferenceShow = InterferenceShowController()

    private var observers: [NSObjectProtocol] = []
    private var volumeObservation: NSKeyValueObservation?
    private var ignoreVolumeChangesUntil: CFTimeInterval = 0
    /// Camera OCR: ignore side-volume until Perform UI + MPVolumeView are ready (separate from playback boost grace).
    private var cameraVolumeScanReadyAt: CFTimeInterval = 0
    private var cardVolumeHeadroomTask: Task<Void, Never>?
    private var postSpectatorCallVolumeHeadroomTask: Task<Void, Never>?
    /// Ignore non-user volume **up** KVO briefly after Phone returns from Unknown outgoing call.
    private var postOutgoingSpectatorSuppressVolumeUpUntil: CFTimeInterval = 0

    /// Deep link `magiccall://start-perform?song1=…&song2=…` — consumed when Perform arms.
    private(set) var pendingPerformURLSongQueries: [String]?
    private(set) var isLoadingPerformURLSongs = false
    /// Song(s) loaded from URL; skip Voice/Camera/API song inputs for this Perform.
    private(set) var performSongsPreloadedFromURL = false

    func setPendingPerformURLSongQueries(_ queries: [String]?) {
        pendingPerformURLSongQueries = queries
    }

    func takePendingPerformURLSongQueries() -> [String]? {
        defer { pendingPerformURLSongQueries = nil }
        guard let pendingPerformURLSongQueries, !pendingPerformURLSongQueries.isEmpty else { return nil }
        return pendingPerformURLSongQueries
    }

    func resetPerformURLSongState() {
        pendingPerformURLSongQueries = nil
        isLoadingPerformURLSongs = false
        performSongsPreloadedFromURL = false
    }

    func setPerformURLSongLoading(_ loading: Bool) {
        isLoadingPerformURLSongs = loading
    }

    func markPerformSongsPreloadedFromURL() {
        performSongsPreloadedFromURL = true
    }
    private var postSpectatorCallScanHeadroomPending = false
    private var incomingCallID: UUID?
    private var incomingDetectedAt: CFTimeInterval = 0
    private var callPollTimer: Timer?
    private var lastLoggedCallCount = 0
    private var autoTriggerCooldownUntil: CFTimeInterval = 0
    private var callSignalActive = false
    private var hadCallWhileArmed = false
    /// Interference ringtone could not start for this call: stay on the normal ringtone until the call ends.
    private var interferenceFallbackThisCall = false
    /// Ringing-call watchdog: consecutive polls where `isAudible` is true but nothing is actually playing.
    private var stalledAudioPolls = 0
    private var lastWatchdogPlayerTime: TimeInterval = -1
    private var audioRestartsThisCall = 0
    /// Perform log lines already written for the current call (keeps retries from flooding the log).
    private var callAudioLogKeys: Set<String> = []
    /// Flash interference with 2 songs: calls in this Perform where the hand already switched to a song.
    /// The first such call plays song 1, every later call plays song 2.
    private var flashHandCallsThisPerform = 0
    private(set) var performed = false
    private var currentAudio: (data: Data, hint: String)?
    private var auditionEndWork: DispatchWorkItem?
    private var voicePerformTask: Task<Void, Never>?
    /// Album-art download + Contacts/Photos — must finish; not cancelled by `pauseVoiceAndAudioForSetupUI`.
    private var albumArtContactWorkTask: Task<Void, Never>?
    @Published private(set) var exportedRingtone: URL?
    @Published var showingDiscreetRingtonePrep = false
    @Published private(set) var ringtoneStaged = false
    @Published private(set) var voiceOpenAIPreflightInProgress = false
    @Published var voiceOpenAIPreflightAlert: String?
    @Published var openAIMissingKeySheet = false

    /// Prevents opening auto-share more than once per Perform.
    var autoSharePresentedThisPerform = false
    /// Auto-Perform on open: armed at cold launch or when leaving Home for background; cleared once Perform starts.
    var autoPerformAllowedOnNextForeground = false
    /// Stage (or Unknown dial) shown before Perform armed so the app opens without a Home frame.
    var autoPerformCoverShown = false

    @Published var wordSpectatorDialSheet = false
    @Published var wordKnownContactPicker = false
    /// Digits copied from Carphone CALL (App Group handoff); editable on the live dial cover.
    @Published var carphoneHandoffDialDigits = ""
    /// Full-screen Carphone dial on stage (non-Unknown Perform inputs).
    @Published var carphoneHandoffLiveDialVisible = false

    /// Stage, armed perform, Unknown dial, or Known contact picker — no OpenAI/status hints on screen.
    var isPerformTrickUIActive: Bool {
        phase == .stage || isArmed || wordSpectatorDialSheet || wordKnownContactPicker
    }

    /// Home-only setup chrome (Perform bar, missing-key sheet, preflight alert).
    var showsHomePerformSetupChrome: Bool {
        phase == .setup && !isArmed && !wordSpectatorDialSheet && !wordKnownContactPicker
    }

    func setVoiceOpenAIPreflightInProgress(_ inProgress: Bool) {
        voiceOpenAIPreflightInProgress = inProgress
    }

    /// Evita auto-lock mientras la app está visible (setup, Perform, overlays). En background se restaura.
    static func setScreenAwakeWhileInForeground(_ awake: Bool) {
        UIApplication.shared.isIdleTimerDisabled = awake
    }

    private init() {
        #if DEBUG
        FakePostCallVolumeGateSelfTest.run()
        #endif
        Prefs.registerDefaults()
        VoiceSettings.registerDefaults()
        NotesSettings.registerDefaults()
        CardSettings.registerDefaults()
        #if DEBUG
        DebugLog.shared.logDeviceHeader()
        #endif
        calls.onEvent = { [weak self] event, call in
            MainActor.assumeIsolated { self?.handle(event, call: call) }
        }
        calls.start()
        audio.onFinishedClip = { [weak self] in
            MainActor.assumeIsolated { self?.isAudible = false }
        }
        interferenceShow.onEngineLost = { [weak self] reason in
            self?.interferenceEngineLost(reason)
        }
        interferenceShow.onFirstHand = { [weak self] in
            self?.flashHandCallsThisPerform += 1
        }
        installObservers()
        if autoPerformOnOpenEligible {
            autoPerformAllowedOnNextForeground = true
            autoPerformCoverShown = true
            phase = .stage
            dlog("[PERFORM] auto-Perform on open · cold launch → stage cover")
        }
        Task { await previews.warmUp() }
        #if MAGIC_PRIVATE_PROBES
        if Prefs.darwinSignals { _ = PrivateProbes.darwinSignalsStart() }
        #endif
    }

    // MARK: Canción

    /// User-picked file from Files (Library → Import audio). App Store–safe: sandbox copy only, no Music library.
    func importAudioFromFiles(_ url: URL) async {
        do {
            let track = try ImportedAudioStore.importTrack(from: url)
            query = track.title
            await select(track)
            dlog("Imported audio: \(track.title) → \(track.previewURL.lastPathComponent)")
        } catch {
            loadState = .failed(error.localizedDescription)
            dlog("✗ Import audio: \(error.localizedDescription)")
        }
    }

    /// Tries store queries in order (title-only variants, inferred artist, etc.) and loads the top hit.
    func prepareSongFromQueries(_ rawQueries: [String]) async -> Bool {
        var seen = Set<String>()
        let queries = rawQueries.compactMap { raw -> String? in
            let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard q.count >= 2 else { return nil }
            let key = PreviewService.normalize(q)
            guard seen.insert(key).inserted else { return nil }
            return q
        }
        guard !queries.isEmpty else { return false }
        dropPreviewForNewLookup()
        loadState = .searching
        let t0 = CACurrentMediaTime()
        guard let hit = await previews.searchWithQueryVariants(queries) else {
            query = queries[0]
            results = []
            loadState = .failed(PreviewError.noResults(queries[0]).localizedDescription)
            dlog("✗ Búsqueda (variantes) “\(queries.joined(separator: " · "))”: sin resultados")
            return false
        }
        query = hit.query
        results = hit.tracks
        let searchMs = PreviewService.ms(since: t0)
        dlog("Búsqueda (variantes) → “\(hit.query)” · \(hit.tracks.count) candidatos en \(searchMs) ms. Mejor: \(hit.tracks[0].title) — \(hit.tracks[0].artist) [\(hit.tracks[0].source.rawValue)]")
        await select(hit.tracks[0], searchMs: searchMs)
        return loadState == .ready
    }

    func search() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        loadState = .searching
        let t0 = CACurrentMediaTime()
        do {
            let found = try await previews.search(q)
            results = found
            let searchMs = PreviewService.ms(since: t0)
            dlog("Búsqueda “\(q)” → \(found.count) candidatos en \(searchMs) ms. Mejor: \(found[0].title) — \(found[0].artist) [\(found[0].source.rawValue)]")
            await select(found[0], searchMs: searchMs)
        } catch {
            results = []
            loadState = .failed(error.localizedDescription)
            dlog("✗ Búsqueda “\(q)”: \(error.localizedDescription)")
        }
    }

    /// Library / picker UI — list candidates without auto-loading the first hit.
    func searchForPicker() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        dropPreviewForNewLookup()
        query = q
        results = []
        loadState = .searching
        let t0 = CACurrentMediaTime()
        do {
            let found = try await previews.search(q)
            results = found
            let searchMs = PreviewService.ms(since: t0)
            dlog("[LIBRARY] search “\(q)” → \(found.count) in \(searchMs) ms")
            if found.isEmpty {
                loadState = .failed("No songs found — try different words")
            } else {
                loadState = .idle
            }
        } catch {
            results = []
            loadState = .failed(error.localizedDescription)
            dlog("[LIBRARY] ✗ search “\(q)”: \(error.localizedDescription)")
        }
    }

    /// Drops loaded preview bytes while a new lookup is in flight (AI / Notes / API). Keeps `query`.
    func dropPreviewForNewLookup() {
        audio.unload()
        selected = nil
        currentAudio = nil
        exportedRingtone = nil
        ringtoneStaged = false
        timings = ""
        if case .idle = loadState { return }
        loadState = .idle
    }

    func select(_ track: PreviewTrack, searchMs: Int? = nil) async {
        selected = track
        loadState = .downloading
        let t0 = CACurrentMediaTime()
        do {
            let data = try await previews.audioData(for: track)
            try audio.load(data: data, fileTypeHint: track.fileTypeHint)
            currentAudio = (data, track.fileTypeHint)
            exportedRingtone = nil
            ringtoneStaged = false
            let downloadMs = PreviewService.ms(since: t0)
            timings = [searchMs.map { "búsqueda \($0) ms" }, "audio listo \(downloadMs) ms"].compactMap { $0 }.joined(separator: " · ")
            loadState = .ready
            lastReadyTrack = track
            SongLibraryStore.shared.recordRecent(track, reason: "select")
            if isArmed { performSessionDisplayTrack = track }
            dlog("Listo: \(track.title) — \(track.artist). \(timings)")
            if isArmed {
                applyPerformMediaVolumeAfterSongReady()
            }
            if Prefs.autoStageRingtone {
                Task { await stageRingtoneFile(showShare: false, discreet: false) }
            }
            if isArmed {
                try? audio.configureSession(preferIPhoneSpeaker: true)
                if Prefs.hotStandby { audio.startStandby() }
                if !isAudible, hasLikelyIncomingCallSignal() {
                    dlog("[TRIGGER] song became ready while a call is ringing")
                    attemptAutoTrigger(source: "songReady.duringCall")
                }
            }
        } catch {
            audio.unload()
            currentAudio = nil
            exportedRingtone = nil
            ringtoneStaged = false
            loadState = .failed(error.localizedDescription)
            if isArmed {
                PerformUserLog.shared.log("Could not load audio · \(error.localizedDescription)")
            }
            dlog("✗ Cargar audio: \(error.localizedDescription)")
        }
    }

    func stopAudition(reason: String = "user") {
        auditionEndWork?.cancel()
        auditionEndWork = nil
        guard isAudible else { return }
        audio.stop()
        audio.recomputeClip()
        isAudible = false
        dlog("Audition stopped [\(reason)]")
    }

    /// Tap play again while auditioning to stop.
    func toggleAudition() {
        if isAudible {
            stopAudition(reason: "toggle")
            return
        }
        audition()
    }

    /// Plays the setup-screen preview for the ringtone window (start offset + up to 28 s), not the old 3 s cap.
    func audition() {
        guard loadState == .ready else { return }
        auditionEndWork?.cancel()
        do { try audio.configureSession(preferIPhoneSpeaker: false) } catch { dlog("✗ Sesión: \(RingtoneAudioEngine.describe(error))") }
        let seconds = audio.configureSetupPreview(maxSeconds: RingtoneLimits.exportMaxSeconds)
        audio.makeAudible(preserveClipBounds: true)
        isAudible = true
        dlog("Audition \(String(format: "%.1f", seconds)) s (ringtone preview window)")
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isArmed else { return }
            self.audio.stop()
            self.audio.recomputeClip()
            self.isAudible = false
        }
        auditionEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: Tono real (iOS 26 "Usar como tono")

    /// Exporta el clip y, si `showShare`, abre Compartir o Vista previa.
    func stageRingtoneFile(showShare: Bool, discreet: Bool) async {
        guard let audio = currentAudio, let track = selected else { return }
        if discreet && Prefs.discreetRingtoneUI { showingDiscreetRingtonePrep = true }

        let t0 = CACurrentMediaTime()
        do {
            let url = try await RingtoneExporter.export(data: audio.data, fileTypeHint: audio.hint,
                                                       title: track.title, artist: track.artist,
                                                       startAt: Prefs.startOffset,
                                                       maxSeconds: RingtoneLimits.exportMaxSeconds)
            exportedRingtone = url
            ringtoneStaged = true
            dlog("Tono preparado en \(PreviewService.ms(since: t0)) ms → \(url.lastPathComponent)")
            attemptRingerVolumeMaxIfEnabled(context: "preparar tono")
            guard showShare else {
                endDiscreetRingtonePrep(discreet)
                return
            }
            presentRingtoneShare(for: track)
            endDiscreetRingtonePrep(discreet)
        } catch {
            dlog("✗ Exportar tono: \(error.localizedDescription)")
            endDiscreetRingtonePrep(discreet)
        }
    }

    @MainActor
    private func endDiscreetRingtonePrep(_ discreet: Bool) {
        guard discreet && Prefs.discreetRingtoneUI else { return }
        DispatchQueue.main.async { self.showingDiscreetRingtonePrep = false }
    }

    func prepareRealRingtone() async {
        await stageRingtoneFile(showShare: true, discreet: true)
    }

    /// Opens Share (Use as Ringtone) after hang-up when Auto-open Share is off — triggered by **volume down**.
    func openFakeShareAfterCallIfNeeded() {
        guard FakePostCallShareGate.shouldOpenSharePostCall(
            phase: phase,
            performed: performed,
            isArmed: isArmed
        ) else {
            dlog("[SHARE] manual post-call Share ignored (need stage + after hang-up)")
            return
        }
        dlog("[SHARE] post-call → Share ringtone")
        Task { await applyRingtoneNow() }
    }

    func applyRingtoneNow() async {
        guard selected != nil else { return }
        if ringtoneStaged, let url = exportedRingtone, FileManager.default.fileExists(atPath: url.path),
           let track = selected {
            if Prefs.discreetRingtoneUI { showingDiscreetRingtonePrep = true }
            presentRingtoneShare(for: track)
            endDiscreetRingtonePrep(true)
            return
        }
        await stageRingtoneFile(showShare: true, discreet: true)
    }

    @MainActor
    private func presentRingtoneShare(for track: PreviewTrack) {
        guard let url = exportedRingtone else { return }
        let title = "\(track.title) — \(track.artist)"
        if Prefs.ringtoneUseQuickLook {
            RingtoneExporter.presentQuickLook(for: url, displayTitle: title)
        } else {
            RingtoneExporter.presentShareSheet(for: url, displayTitle: title)
        }
    }

    // MARK: Escena

    /// Fake Ringtone: full-screen stage, auto-play on incoming call.
    func performFakeRingtone() {
        arm()
    }

    /// Share Ringtone: export clip and open the system share sheet (Use as Ringtone).
    func performShareRingtone() async {
        guard loadState == .ready, let track = selected else { return }
        if !ringtoneStaged || exportedRingtone == nil
            || !FileManager.default.fileExists(atPath: exportedRingtone?.path ?? "") {
            await stageRingtoneFile(showShare: false, discreet: false)
        }
        guard exportedRingtone != nil else {
            dlog("✗ Share Ringtone: export failed")
            return
        }
        presentRingtoneShare(for: track)
        dlog("Share Ringtone: share sheet presented for Perform")
    }

    /// Library / home ready row: load the track if needed, then export and present Share or Quick Look.
    func shareRingtoneFromLibrary(_ track: PreviewTrack) async {
        if selected?.id != track.id || loadState != .ready {
            query = track.source == .imported ? track.title : "\(track.title) \(track.artist)"
            await select(track)
            guard loadState == .ready, selected?.id == track.id else {
                dlog("✗ Share as ringtone: could not load \(track.title)")
                return
            }
        }
        await performShareRingtone()
        dlog("Share as ringtone: share sheet from library/home for \(track.title)")
    }

    func arm(requireSong: Bool = true) {
        guard loadState == .ready || !requireSong else {
            dlog("No se puede armar: no hay canción lista")
            return
        }
        AlbumArtContactService.performStarted()
        SpectatorWordContactService.clearPendingNoteApply()
        do {
            try audio.configureSession(preferIPhoneSpeaker: true)
        } catch {
            dlog("✗ configureSession: \(RingtoneAudioEngine.describe(error))")
        }
        if usesCardInput {
            cameraVolumeScanReadyAt = CACurrentMediaTime() + 0.55
            dlog("[CARD] perform arm · media vol=\(String(format: "%.2f", SystemVolume.shared.outputVolume)) · scan unlocks in ~0.5s")
        } else {
            reinforcePerformOutputVolume(reason: "arm")
        }
        if Prefs.hotStandby { audio.startStandby() }
        calls.reassertDelegate()
        ensureVolumeButtonWatch()
        performed = false
        hadCallWhileArmed = false
        autoTriggerCooldownUntil = 0
        interferenceFallbackThisCall = false
        flashHandCallsThisPerform = 0
        startCallPolling()
        isArmed = true
        isAudible = false
        phase = .stage
        autoPerformCoverShown = false
        if usesCardInput {
            // Needs `isArmed` (guard); app-root `HiddenVolumeView` mounts with the window (see `MagicCallApp`).
            primeCardVolumeScanHeadroom(reason: "Camera perform arm", entry: true)
        }
        Self.setScreenAwakeWhileInForeground(true)
        CallDirectorySync.syncPerformArmed(true, reason: "arm")
        startWordApiIfNeeded(context: .perform)
        startNotesContactWordIfNeeded(context: .perform)
        if !findsSongDuringPerform {
            // Manual has no lock event: the Home song is the locked song from the moment Perform arms.
            albumArtOnSongLockIfEnabled(source: "Manual")
        }
        PerformUserLog.shared.beginSession(inputLabel: PerformLogReporter.sessionTitle())
        PerformLogReporter.logConfiguredInputs()
        resetCallAudioDiagnostics()
        PerformUserLog.shared.log("Audio · \(RingtoneAudioEngine.userAudioSummary())\(Prefs.autoTrigger ? "" : " · auto-start on call OFF")")
        if !RingtoneAudioEngine.isBuiltInSpeaker() {
            PerformUserLog.shared.log("⚠️ Sound is not going to the iPhone speaker · disconnect Bluetooth / headphones / Watch audio")
        }
        CallDirectorySync.reportPerformReadiness()
        dlog("══ ARMADO ══ \(selected.map { "\($0.title) — \($0.artist)" } ?? "?") · \(Prefs.summary())")
    }

    func disarm() {
        dlog("[LIBRARY] disarm begin · selected=\(selected?.title ?? "nil") lastReady=\(lastReadyTrack?.title ?? "nil") lockedPick=\(VoiceSongSession.shared.lockedPick?.label ?? "nil") recent=\(SongLibraryStore.shared.recent.count)")
        stopCallPolling()
        callSignalActive = false
        SystemVolume.shared.restoreSavedIfNeeded()
        cardVolumeHeadroomTask?.cancel()
        cardVolumeHeadroomTask = nil
        postSpectatorCallVolumeHeadroomTask?.cancel()
        postSpectatorCallVolumeHeadroomTask = nil
        postOutgoingSpectatorSuppressVolumeUpUntil = 0
        postSpectatorCallScanHeadroomPending = false
        volumeObservation = nil
        voicePerformTask?.cancel()
        voicePerformTask = nil
        showDebugOverlay = false
        performManualQuickEntryPresented = false
        performed = false
        hadCallWhileArmed = false
        isAudible = false
        resetVoicePerformance()
        interferenceShow.stop(reason: "disarm")
        interferenceFallbackThisCall = false
        flashHandCallsThisPerform = 0
        audio.stop()
        audio.deactivateSession()
        isArmed = false
        phase = .setup
        CallDirectorySync.syncPerformArmed(false, reason: "disarm")
        if let track = performSessionDisplayTrack {
            SongLibraryStore.shared.syncFromPerformDisplay(track, reason: "disarm")
        }
        clearPerformSessionDisplayTrack()
        SongLibraryStore.shared.reloadFromDisk()
        SongLibraryStore.shared.logRecentDisplayMerge(context: "disarm")
        PerformLogReporter.logRecapOnDisarm()
        PerformUserLog.shared.endSession()
        AlbumArtContactService.performEnded(reason: "disarm")
        AlbumArtContactService.restoreContactsAfterPerform(reason: "Perform disarm")
        SpectatorWordContactService.restoreContactsAfterPerform(reason: "Perform disarm")
        clearCarphoneHandoffDialCover()
        dlog("══ DESARMADO ══")
    }

    func clearCarphoneHandoffDialCover() {
        carphoneHandoffLiveDialVisible = false
        carphoneHandoffDialDigits = ""
    }

    /// Mid-perform input change. Same fresh session as leaving, picking another input, and pressing Perform,
    /// without dropping to Home (the stage screenshot stays up; Notes opens itself when that input starts).
    @discardableResult
    func switchPerformInput(to mode: VoiceSettings.InputMode) -> Bool {
        guard isArmed, phase == .stage else { return false }
        guard switchPerformInputIsReady(mode) else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            dlog("[INPUT SWITCH] blocked · \(mode.title) not ready")
            return false
        }
        let previous = VoiceSettings.inputMode
        UserDefaults.standard.set(mode.rawValue, forKey: VoiceSettings.Key.inputMode)
        dlog("[INPUT SWITCH] \(previous.title) → \(mode.title)")
        PerformUserLog.shared.log("Input switch · \(previous.title) → \(mode.title)")

        voicePerformTask?.cancel()
        voicePerformTask = nil
        audio.stop()
        isAudible = false
        interferenceShow.stop(reason: "input switch")
        interferenceFallbackThisCall = false
        flashHandCallsThisPerform = 0
        resetCallAudioDiagnostics()
        cardVolumeHeadroomTask?.cancel()
        cardVolumeHeadroomTask = nil
        performed = false
        hadCallWhileArmed = false
        callSignalActive = false
        incomingCallID = nil
        incomingDetectedAt = 0

        VoiceSongSession.shared.reset(reason: "input switch")
        NotesSongSession.shared.reset(reason: "input switch")
        SpotlightSession.shared.reset()
        ApiSongSession.shared.reset(reason: "input switch")
        CardSongSession.shared.reset(reason: "input switch")
        WordApiSession.shared.reset(reason: "input switch")
        NotesContactWordSession.shared.reset(reason: "input switch")
        SecondSpectatorSong.shared.reset(reason: "input switch")
        clearPerformSessionDisplayTrack()
        clearSongForNextPerformance()
        resetAutoSharePresentedFlag()
        AlbumArtContactService.performStarted()

        if SpectatorSettings.isTwo {
            SecondSpectatorSong.shared.beginWaiting(source: mode.title, context: .perform)
        }

        switch mode {
        case .aiVoice:
            VoiceAudioSession.recordCategoryActive = true
            reinforcePerformOutputVolume(reason: "input switch")
            scheduleVoicePerformStart()
        case .notes, .spotlight:
            reinforcePerformOutputVolume(reason: "input switch")
            NotesSongSession.shared.start(context: .perform)
        case .api:
            reinforcePerformOutputVolume(reason: "input switch")
            ApiSongSession.shared.start(context: .perform)
        case .card:
            cameraVolumeScanReadyAt = CACurrentMediaTime() + 0.55
            CardSongSession.shared.start(context: .perform)
            primeCardVolumeScanHeadroom(reason: "input switch", entry: true)
            dlog("[CARD] input switch · camera idle until volume press")
        case .manual:
            performManualQuickEntryPresented = true
        }

        startWordApiIfNeeded(context: .perform)
        startNotesContactWordIfNeeded(context: .perform)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        return true
    }

    private func switchPerformInputIsReady(_ mode: VoiceSettings.InputMode) -> Bool {
        switch mode {
        case .aiVoice:
            return VoiceSettings.isConfigured
        case .notes:
            return !NotesSettings.useAIPicker || VoiceSettings.isConfigured
        case .api:
            return ApiSettings.isConfigured
        case .card:
            return CardSettings.cameraAuthorized && VoiceSettings.isConfigured
        case .manual, .spotlight:
            return true
        }
    }

    func dismissPerformManualQuickEntry() {
        performManualQuickEntryPresented = false
    }

    func notePerformDisplayTrack() {
        if let track = selected ?? lastReadyTrack {
            performSessionDisplayTrack = track
            dlog("[LIBRARY] perform display track “\(track.title) — \(track.artist)”")
        }
    }

    func clearPerformSessionDisplayTrack() {
        performSessionDisplayTrack = nil
    }

    func commitVoicePerformSnapshotIfNeeded(reason: String) {
        guard usesVoiceInput else { return }
        guard let pick = VoiceSongSession.shared.lockedPick else {
            dlog("[LIBRARY] \(reason) — no lockedPick · selected=\(selected?.title ?? "nil") lastReady=\(lastReadyTrack?.title ?? "nil") loadState=\(loadState)")
            return
        }
        let preview = selected?.previewURL.absoluteString ?? lastReadyTrack?.previewURL.absoluteString
        SongLibraryStore.shared.commitPerformSnapshot(
            RecentPerformSnapshot(pick: pick, previewURL: preview)
        )
        notePerformDisplayTrack()
        dlog("[LIBRARY] \(reason) snapshot committed · display=\(performSessionDisplayTrack?.title ?? "nil")")
    }

    func scheduleVoicePerformStart() {
        voicePerformTask?.cancel()
        voicePerformTask = Task { await VoiceSongSession.shared.start(context: .perform) }
    }

    /// Album artwork on Perform song lock — survives home idle audio pauses; a newer lock replaces it.
    func runAlbumArtContactWork(_ work: @escaping @MainActor () async -> Void) {
        albumArtContactWorkTask?.cancel()
        albumArtContactWorkTask = Task(priority: .userInitiated) { @MainActor in
            await work()
        }
    }

    /// Perform disarm only — never from idle/scene pauses.
    func cancelAlbumArtContactWork() {
        albumArtContactWorkTask?.cancel()
        albumArtContactWorkTask = nil
    }

    /// Home: stop Live watch, test mic/camera, and preview audio when leaving the foreground (sheets, background, Shortcuts handoff).
    func pauseVoiceAndAudioForSetupUI(reason: String) {
        guard phase == .setup, !isArmed else { return }
        guard !voiceOpenAIPreflightInProgress else { return }
        // Does not cancel `albumArtContactWorkTask`.
        voicePerformTask?.cancel()
        voicePerformTask = nil
        VoiceSongSession.shared.stopTest()
        ApiSongSession.shared.stopTest()
        CardSongSession.shared.stopTest()
        WordApiSession.shared.stopTest()
        NotesContactWordSession.shared.stopTest()
        if NotesSongSession.shared.isActive, NotesSongSession.shared.context == .test {
            NotesSongSession.shared.reset(reason: "home paused (\(reason))")
        }
        auditionEndWork?.cancel()
        auditionEndWork = nil
        if isAudible {
            audio.stop()
            isAudible = false
        }
        VoiceAudioSession.recordCategoryActive = false
        VoiceAudioSession.deactivateIfIdle()
        dlog("[APP] paused setup home idle work (\(reason))")
    }

    /// After the spectator hangs up in Fake Ringtone: stop playback, allow volume-down → Share, stay on
    /// stage armed for another call with the same locked song. Share Ringtone Perform is unaffected.
    private func enterPerformedState(reason: String) {
        guard isArmed, !performed else { return }
        performed = true
        callSignalActive = false
        incomingCallID = nil
        incomingDetectedAt = 0
        hadCallWhileArmed = false
        autoTriggerCooldownUntil = 0
        interferenceShow.stop(reason: "performed")
        interferenceFallbackThisCall = false
        if audioRestartsThisCall > 0 {
            PerformUserLog.shared.log("Call ended · iOS stopped the song \(audioRestartsThisCall)× during this call (restarted each time)")
        }
        resetCallAudioDiagnostics()
        audio.stop()
        audio.player?.currentTime = 0
        isAudible = false
        SystemVolume.shared.restoreSavedIfNeeded()
        audio.deactivateSession()
        if Prefs.hotStandby, loadState == .ready {
            do { try audio.configureSession(preferIPhoneSpeaker: true) } catch {
                dlog("✗ post-call standby sesión: \(RingtoneAudioEngine.describe(error))")
            }
            audio.startStandby()
        }
        ensureVolumeButtonWatch()
        recordRecentLoadedSongIfReady(reason: "performed:\(reason)")
        dlog("[TRIGGER] ■ PERFORMED (\(reason)) — playback stopped; volume down → Share; armed for next call. Leave Perform (two-finger swipe down) to reset.")
    }

    /// Manual search only — Voice/Notes/API songs live in Library (Recently used / Favorites).
    var displayLoadedTrack: PreviewTrack? {
        guard VoiceSettings.inputMode == .manual else { return nil }
        guard let track = selected, loadState == .ready else { return nil }
        return track
    }

    /// Library → Recently used (deduped in `SongLibraryStore`).
    func recordRecentLoadedSongIfReady(reason: String = "ifReady") {
        guard let track = selected ?? lastReadyTrack else {
            dlog("[LIBRARY] skip record (\(reason)): no track · loadState=\(loadState)")
            return
        }
        guard loadState == .ready || lastReadyTrack != nil else {
            dlog("[LIBRARY] skip record (\(reason)): loadState=\(loadState)")
            return
        }
        if isArmed, findsSongDuringPerform {
            SongLibraryStore.shared.commitPerformTrack(track, reason: reason)
        } else {
            SongLibraryStore.shared.recordRecent(track, reason: reason)
        }
    }

    /// AI Voice: forget the previous spectator's song so the next Perform starts empty.
    func clearSongForNextPerformance() {
        if let track = selected ?? lastReadyTrack {
            SongLibraryStore.shared.commitPerformTrack(track, reason: "clearForNextPerform")
        }
        audio.unload()
        query = ""
        results = []
        selected = nil
        currentAudio = nil
        exportedRingtone = nil
        ringtoneStaged = false
        timings = ""
        loadState = .idle
        lastReadyTrack = nil
        dlog("Canción descartada — el próximo Perform empieza vacío hasta nueva búsqueda/bloqueo")
    }

    func trigger(source: String) {
        VoiceSongSession.shared.callArrived(source: source)
        NotesSongSession.shared.callArrived(source: source)
        ApiSongSession.shared.callArrived(source: source)
        CardSongSession.shared.callArrived(source: source)
        guard isArmed else {
            dlog("[TRIGGER] “\(source)” ignorado: no armado")
            return
        }
        guard !performed else {
            dlog("[TRIGGER] “\(source)” ignorado: post-llamada (volume down → Share o nueva llamada)")
            return
        }
        guard !isAudible else {
            dlog("[TRIGGER] “\(source)” ignorado: ya audible")
            return
        }
        guard loadState == .ready, currentAudio != nil else {
            dlog("[TRIGGER] “\(source)” ignorado: sin canción para este Perform (elige o deja que se bloquee una nueva)")
            if hasLikelyIncomingCallSignal() {
                logCallAudioOnce("noSong", "✗ Call ringing but no song is loaded yet (still searching or download failed)")
            }
            return
        }
        if findsSongDuringPerform, !hasSongLockedForCurrentPerform() {
            dlog("[TRIGGER] “\(source)” ignorado: canción aún no bloqueada en este Perform")
            if hasLikelyIncomingCallSignal() {
                logCallAudioOnce("notLocked", "✗ Call ringing but the song is not locked yet for this perform")
            }
            return
        }
        applyPerformancePlaybackVolume(reason: "trigger")
        if InterferenceSettings.enabled, !interferenceFallbackThisCall, triggerInterferenceRingtone(source: source) {
            return
        }
        let t0 = CACurrentMediaTime()
        logAudioSession(context: "antes de disparo [\(source)]")
        let ok = audio.makeAudible(reconfigureSession: { try self.audio.configureSession(preferIPhoneSpeaker: true) })
        isAudible = ok
        let sinceCall = callSignalActive ? " · \(Int((t0 - incomingDetectedAt) * 1000)) ms desde señal llamada" : ""
        dlog("[TRIGGER] ▶︎ [\(source)] play=\(ok)\(sinceCall) · \(audio.snapshot())")
        if ok {
            logCallAudioOnce("playing", "Song started · \(RingtoneAudioEngine.userAudioSummary())")
            lastWatchdogPlayerTime = -1
            stalledAudioPolls = 0
            scheduleUserPlaybackCheck()
        } else {
            let s = AVAudioSession.sharedInstance()
            logCallAudioOnce("startFailed", "✗ iOS refused to start the song · retrying while the phone rings · other audio=\(s.isOtherAudioPlaying) silence hint=\(s.secondaryAudioShouldBeSilencedHint) · \(RingtoneAudioEngine.userAudioSummary())")
            schedulePlayRetries(origin: source)
        }
        scheduleHealthChecks(label: source)
        schedulePerformanceLoudnessRetries(origin: source)
    }

    /// Perform log (Release): one check per call that the song is really audible a moment after it started.
    private func scheduleUserPlaybackCheck() {
        onMain(after: 1.2) { [weak self] in
            guard let self, self.isArmed, self.hasLikelyIncomingCallSignal() else { return }
            if self.interferenceShow.isActive {
                self.logCallAudioOnce("check", self.interferenceShow.isRunning
                    ? "Check 1 s · interference audio running ✓"
                    : "✗ Check 1 s · interference audio stopped by iOS")
                return
            }
            let playing = self.isAudible && self.audio.player?.isPlaying == true
            self.logCallAudioOnce("check", playing
                ? "Check 1 s · song playing ✓ · \(RingtoneAudioEngine.userAudioSummary())"
                : "✗ Check 1 s · song NOT playing · \(RingtoneAudioEngine.userAudioSummary())")
        }
    }

    private func logCallAudioOnce(_ key: String, _ message: String) {
        guard !callAudioLogKeys.contains(key) else { return }
        callAudioLogKeys.insert(key)
        PerformUserLog.shared.log(message)
    }

    private func resetCallAudioDiagnostics() {
        callAudioLogKeys = []
        stalledAudioPolls = 0
        lastWatchdogPlayerTime = -1
        audioRestartsThisCall = 0
    }

    /// While the phone rings, `isAudible` alone is not proof of sound: iOS can pause the player or stop the
    /// interference engine with no interruption callback, and every retry path skips once `isAudible` is true.
    /// Two stalled polls in a row (~0.7 s) → drop the audible state and trigger again.
    private func verifyAudibleWhileRinging() {
        let stalled: Bool
        if interferenceShow.isActive {
            stalled = !interferenceShow.isRunning
        } else {
            let time = audio.player?.currentTime ?? -1
            let advancing = time != lastWatchdogPlayerTime
            lastWatchdogPlayerTime = time
            stalled = audio.player?.isPlaying != true || !advancing
        }
        guard stalled else {
            stalledAudioPolls = 0
            return
        }
        stalledAudioPolls += 1
        guard stalledAudioPolls >= 2 else { return }
        stalledAudioPolls = 0
        audioRestartsThisCall += 1
        dlog("[WATCHDOG] audible but not playing (restart #\(audioRestartsThisCall)) · \(audio.snapshot())\(interferenceShow.isActive ? " · \(interferenceShow.snapshot())" : "")")
        if audioRestartsThisCall == 1 {
            PerformUserLog.shared.log("⚠️ iOS stopped the song while the phone was ringing · restarting it · \(RingtoneAudioEngine.userAudioSummary())")
        }
        autoTriggerCooldownUntil = 0
        if interferenceShow.isActive {
            interferenceEngineLost("watchdog")
        } else {
            audio.resetAfterSilentStop()
            isAudible = false
            attemptAutoTrigger(source: "watchdog")
        }
    }

    /// Disparo automático (CXCall, interrupción, ruta, sondeo…).
    private func attemptAutoTrigger(source: String) {
        guard isArmed, Prefs.autoTrigger else {
            dlog("[AUTO] \(source) no dispara (arm=\(isArmed) auto=\(Prefs.autoTrigger))")
            return
        }
        if isAudible {
            dlog("[AUTO] \(source) no dispara: ya audible")
            return
        }
        let now = CACurrentMediaTime()
        if now < autoTriggerCooldownUntil {
            dlog("[AUTO] \(source) en cooldown \(Int((autoTriggerCooldownUntil - now) * 1000)) ms")
            return
        }
        autoTriggerCooldownUntil = now + 0.2
        if incomingDetectedAt == 0 { incomingDetectedAt = now }
        callSignalActive = true
        dlog("[AUTO] → trigger desde \(source)")
        trigger(source: source)
    }

    func toggleManual() {
        if interferenceShow.awaitingHand {
            interferenceShow.forceHand(source: "volume")
            return
        }
        if isAudible { silence(reason: "toque") } else { trigger(source: "toque") }
    }

    /// Back Tap / Action button (“Sonar canción”): while the interference ringtone waits for a hand,
    /// it stands in for the hand; otherwise it plays like any manual trigger.
    func manualTrigger(source: String) {
        if interferenceShow.awaitingHand {
            interferenceShow.forceHand(source: source)
            return
        }
        trigger(source: source)
    }

    func silence(reason: String) {
        if interferenceShow.isActive {
            interferenceShow.stop(reason: reason)
            isAudible = false
            dlog("■ Silencio [\(reason)] · interference ringtone")
            return
        }
        guard isAudible else { return }
        audio.silence(holdUntilExplicitPlay: true)
        isAudible = false
        dlog("■ Silencio [\(reason)]")
    }

    // MARK: Interference ringtone (Perform)

    /// Ringtone → open hand → interference → song 1; Spectators = 2 with song 2 ready → second hand → song 2.
    /// Returns false when the effect cannot run, so the call falls back to the normal song playback.
    private func triggerInterferenceRingtone(source: String) -> Bool {
        let configure: () throws -> Void = { try self.audio.configureSession(preferIPhoneSpeaker: true) }
        if interferenceShow.isActive {
            let ok = interferenceShow.reassert(reason: source, configureSession: configure)
            isAudible = ok
            dlog("[TRIGGER] ▶︎ [\(source)] interference reassert=\(ok) · \(interferenceShow.snapshot())")
            if !ok { schedulePlayRetries(origin: source) }
            return true
        }
        guard let track = selected, let current = currentAudio else { return false }
        var firstSong = InterferenceShowController.Song(data: current.data, fileTypeHint: current.hint, title: track.title)
        var secondSong: InterferenceShowController.Song?
        if SpectatorSettings.isTwo, InterferenceSettings.mode == .flashInterference {
            // Call 1: hand → song 1, and a second hand during song 1 → flash again → song 2.
            // Later calls: hand → song 2 straight away.
            let second = SecondSpectatorSong.shared
            let song2Ready: InterferenceShowController.Song? = {
                guard second.isLocked, let track2 = second.track, let data2 = second.trackData else { return nil }
                return InterferenceShowController.Song(data: data2, fileTypeHint: track2.fileTypeHint, title: track2.title)
            }()
            if flashHandCallsThisPerform > 0 {
                if let song2Ready {
                    firstSong = song2Ready
                    PerformUserLog.shared.log("Flash interference · call \(flashHandCallsThisPerform + 1) · song 2")
                } else {
                    PerformUserLog.shared.log("Flash interference · song 2 not ready · this call plays song 1 again")
                }
            } else {
                secondSong = song2Ready
                PerformUserLog.shared.log("Flash interference · call 1 · song 1\(song2Ready == nil ? " · song 2 not ready" : " · hand 2 → song 2")")
            }
        } else if SpectatorSettings.isTwo {
            let second = SecondSpectatorSong.shared
            if second.isLocked, let track2 = second.track, let data2 = second.trackData {
                secondSong = InterferenceShowController.Song(data: data2, fileTypeHint: track2.fileTypeHint, title: track2.title)
            } else {
                PerformUserLog.shared.log("Interference · song 2 not ready · this call uses the first hand only")
            }
        }
        let started = interferenceShow.start(
            song1: firstSong,
            song2: secondSong,
            configureSession: configure
        )
        guard started else {
            interferenceFallbackThisCall = true
            dlog("[TRIGGER] [\(source)] interference ringtone unavailable → normal ringtone for this call")
            return false
        }
        isAudible = true
        dlog("[TRIGGER] ▶︎ [\(source)] interference ringtone · \(interferenceShow.snapshot())")
        scheduleHealthChecks(label: source)
        schedulePerformanceLoudnessRetries(origin: source)
        return true
    }

    /// The interference engine was stopped by iOS: retrigger so `reassert` restarts it while the call rings.
    private func interferenceEngineLost(_ reason: String) {
        guard isArmed, interferenceShow.isActive else { return }
        isAudible = false
        trigger(source: reason)
    }

    /// Lo que de verdad queremos saber en el iPhone: ¿sigue avanzando el audio con el banner encima?
    private func scheduleHealthChecks(label: String) {
        for delay in [0.3, 1.0, 2.5, 5.0, 9.0] {
            onMain(after: delay) { [weak self] in
                guard let self, self.isArmed else { return }
                if self.isAudible, self.hasLikelyIncomingCallSignal() || self.callSignalActive {
                    self.reinforcePerformOutputVolume(reason: "health+\(delay)s[\(label)]")
                }
                let interference = self.interferenceShow.isActive ? " · interference \(self.interferenceShow.snapshot())" : ""
                dlog("   chequeo +\(delay)s [\(label)] \(self.audio.snapshot())\(interference)")
            }
        }
    }

    /// MPVolumeView applies volume asynchronously; retry boosts while the call is ringing and audio is active.
    private func schedulePerformanceLoudnessRetries(origin: String) {
        for delay in [0.18, 0.45, 1.0] {
            onMain(after: delay) { [weak self] in
                guard let self, self.isArmed, self.isAudible else { return }
                guard self.hasLikelyIncomingCallSignal() || self.callSignalActive || origin.contains("toque") else { return }
                self.reinforcePerformOutputVolume(reason: "\(origin).loudness+\(delay)s")
            }
        }
    }

    // MARK: Llamadas

    private func handle(_ event: CallMonitor.Event, call: CXCall) {
        let uuid = call.uuid
        noteWordContactCallEvent(event, uuid: uuid, call: call)
        switch event {
        case .incoming:
            guard isArmed else {
                dlog("[TRIGGER] CXCall incoming ignored: not armed\(performed ? " (performed — waiting for exit)" : "")")
                return
            }
            if performed {
                performed = false
                dlog("[TRIGGER] new incoming call in Perform — replay same locked song")
            }
            incomingCallID = uuid
            incomingDetectedAt = CACurrentMediaTime()
            callSignalActive = true
            hadCallWhileArmed = true
            PerformUserLog.shared.log("Incoming call detected · app \(appStateLabel()) · \(RingtoneAudioEngine.userAudioSummary())")
            AlbumArtContactService.notePerformIncomingCall(source: "CXCall")
            VoiceSongSession.shared.callArrived(source: "CXCallObserver.incoming")
            NotesSongSession.shared.callArrived(source: "CXCallObserver.incoming")
            ApiSongSession.shared.callArrived(source: "CXCallObserver.incoming")
            CardSongSession.shared.callArrived(source: "CXCallObserver.incoming")
            attemptAutoTrigger(source: "CXCallObserver.incoming")
        case .connected:
            if uuid == incomingCallID && Prefs.stopOnAnswer { silence(reason: "contestada") }
        case .ended:
            let wasOurs = uuid == incomingCallID
            if isArmed && (wasOurs || isAudible || hadCallWhileArmed || callSignalActive) {
                enterPerformedState(reason: "CXCall ended (ours=\(wasOurs))")
            }
            if wasOurs {
                incomingCallID = nil
                callSignalActive = false
                incomingDetectedAt = 0
            }
            if calls.currentCalls.allSatisfy(\.hasEnded) {
                callSignalActive = false
            }
        case .outgoing, .onHold:
            break
        }
    }

    // MARK: Observadores del sistema

    private func installObservers() {
        let nc = NotificationCenter.default
        func observe(_ name: Notification.Name, _ body: @escaping (Notification) -> Void) {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { n in
                MainActor.assumeIsolated { body(n) }
            })
        }

        observe(AVAudioSession.interruptionNotification) { [weak self] n in self?.handleInterruption(n) }
        observe(AVAudioSession.routeChangeNotification) { [weak self] n in
            guard let self else { return }
            let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let prev = n.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
            dlog("[ROUTE] cambió reason=\(raw) prev=\(prev != nil) → \(RingtoneAudioEngine.routeDescription()) · \(self.calls.describeCalls())")
            if self.isArmed {
                RingtoneAudioEngine.applyBuiltInSpeakerOverride(reason: "routeChange(\(raw))")
            }
            if self.isArmed, self.hasLikelyIncomingCallSignal() {
                self.attemptAutoTrigger(source: "routeChange(\(raw))")
            }
        }
        observe(AVAudioSession.silenceSecondaryAudioHintNotification) { [weak self] n in
            guard let self else { return }
            let raw = n.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt ?? 99
            dlog("[AUDIO] silenceSecondaryAudioHint=\(raw) · \(self.audio.snapshot())")
            // 0 = begin (silenciar secundario), 1 = end
            if self.isArmed, raw == 0 {
                self.attemptAutoTrigger(source: "silenceSecondaryAudioHint.begin")
            }
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
            dlog("⚠️ mediaServicesWereReset: recargando audio")
            guard let self else { return }
            if self.interferenceShow.isActive {
                self.interferenceShow.stop(reason: "media services reset")
                self.isAudible = false
            }
            guard let track = self.selected else { return }
            Task { await self.select(track) }
        }
        observe(UIApplication.willResignActiveNotification) { _ in dlog("App → willResignActive") }
        observe(UIApplication.didEnterBackgroundNotification) { [weak self] _ in
            dlog("App → didEnterBackground")
            Self.setScreenAwakeWhileInForeground(false)
            self?.maintainArmedInBackground()
        }
        observe(UIApplication.willEnterForegroundNotification) { [weak self] _ in
            dlog("App → willEnterForeground")
            self?.refreshArmedState(reason: "willEnterForeground")
        }
        observe(UIApplication.didBecomeActiveNotification) { [weak self] _ in
            dlog("App → didBecomeActive")
            Self.setScreenAwakeWhileInForeground(true)
            self?.refreshArmedState(reason: "didBecomeActive")
        }
        observe(UIApplication.protectedDataWillBecomeUnavailableNotification) { _ in dlog("Dispositivo bloqueado (protectedData no disponible)") }
        observe(UIApplication.protectedDataDidBecomeAvailableNotification) { _ in dlog("Dispositivo desbloqueado (protectedData disponible)") }
    }

    private func handleInterruption(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let reasonRaw = n.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
        switch type {
        case .began:
            let wasAudible = isAudible
            logAudioSession(context: "interruption.began reason=\(reasonRaw.map(String.init) ?? "nil")")
            dlog("[AUDIO] ⛔️ interruption.began audibleAntes=\(wasAudible) · \(audio.snapshot()) · \(calls.describeCalls())")
            isAudible = false
            guard isArmed else {
                dlog("[AUDIO] interruption.began: not armed\(performed ? " (performed)" : "") → no standby, no trigger")
                return
            }
            logCallAudioOnce("interrupted", "iOS interrupted the app audio\(wasAudible ? " while the song was playing" : "") · app will try to restart it")
            audio.markStandbyAfterInterruption()
            callSignalActive = true
            incomingDetectedAt = CACurrentMediaTime()
            AlbumArtContactService.notePerformIncomingCall(source: "audio interruption")
            attemptAutoTrigger(source: "interruption.began")
        case .ended:
            let optRaw = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume)
            dlog("[AUDIO] ✅ interruption.ended shouldResume=\(shouldResume) (never auto-resumed) · \(calls.describeCalls())")
            guard isArmed else {
                dlog("[AUDIO] interruption.ended: not armed\(performed ? " (performed)" : "") → ignored")
                return
            }
            if hadCallWhileArmed, calls.currentCalls.allSatisfy(\.hasEnded) {
                enterPerformedState(reason: "interruption.ended with no active call")
            } else if !calls.ringingIncomingCalls().isEmpty, !isAudible {
                dlog("[TRIGGER] interruption.ended while a call is still ringing → trigger")
                attemptAutoTrigger(source: "interruption.ended")
            } else {
                dlog("[AUDIO] interruption.ended: no ringing call → standby only")
                ensureStandby()
            }
        @unknown default:
            dlog("[AUDIO] interruption tipo=\(raw)")
        }
    }

    /// Vuelve a dejar listo audio + pantalla de escena al regresar a la app.
    func refreshArmedState(reason: String) {
        guard isArmed else { return }
        phase = .stage
        Self.setScreenAwakeWhileInForeground(true)
        do {
            try audio.configureSession(preferIPhoneSpeaker: true)
        } catch {
            dlog("✗ refreshArmedState sesión: \(RingtoneAudioEngine.describe(error))")
        }
        if Prefs.hotStandby {
            if audio.player?.isPlaying != true {
                audio.startStandby()
            } else if !isAudible {
                audio.player?.volume = 0
            }
        }
        if interferenceShow.isActive {
            let ok = interferenceShow.reassert(reason: reason, configureSession: {
                try self.audio.configureSession(preferIPhoneSpeaker: true)
            })
            isAudible = ok
        }
        calls.reassertDelegate()
        syncOngoingIncomingCalls()
        reconcilePerformInputsAfterForeground(reason: reason)
        dlog("[APP] ↻ re-armado [\(reason)] · \(audio.snapshot()) · CXCall=\(calls.describeCalls())")
    }

    func maintainArmedInBackgroundIfNeeded() {
        maintainArmedInBackground()
    }

    /// Con `UIBackgroundModes = audio`, mantener el reproductor en vol. 0 ayuda a no ser suspendido.
    private func maintainArmedInBackground() {
        guard isArmed else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            dlog("✗ background setActive: \(RingtoneAudioEngine.describe(error))")
        }
        if Prefs.hotStandby, audio.player?.isPlaying != true {
            audio.startStandby()
            dlog("↻ Standby reiniciado en background")
        } else {
            dlog("Background armado: \(audio.snapshot())")
        }
    }

    /// CXCallObserver a menudo no avisa en segundo plano; al volver, miramos llamadas en curso.
    private func syncOngoingIncomingCalls() {
        let ringing = calls.ringingIncomingCalls()
        if !ringing.isEmpty {
            callSignalActive = true
            if incomingDetectedAt == 0 { incomingDetectedAt = CACurrentMediaTime() }
        }
        for call in ringing {
            if incomingCallID != call.uuid {
                handle(.incoming, call: call)
            } else if !isAudible {
                attemptAutoTrigger(source: "CXCall.sync")
            }
        }
    }

    private func hasLikelyIncomingCallSignal() -> Bool {
        !calls.ringingIncomingCalls().isEmpty || callSignalActive
    }

    func onSceneBecameInactive() {
        dlog("[APP] scenePhase inactive · \(calls.describeCalls()) · \(audio.snapshot())")
        guard isArmed else { return }
        calls.reassertDelegate()
        syncOngoingIncomingCalls()
        if hasLikelyIncomingCallSignal() {
            attemptAutoTrigger(source: "scenePhase.inactive")
        }
    }

    private func startCallPolling() {
        stopCallPolling()
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollCallsWhileArmed() }
        }
        RunLoop.main.add(timer, forMode: .common)
        callPollTimer = timer
        dlog("[CXCall] sondeo cada 350 ms mientras armado")
    }

    private func stopCallPolling() {
        callPollTimer?.invalidate()
        callPollTimer = nil
        lastLoggedCallCount = 0
    }

    private func pollCallsWhileArmed() {
        guard isArmed else { return }
        let count = calls.currentCalls.count
        if count != lastLoggedCallCount {
            dlog("[CXCall] poll count \(lastLoggedCallCount)→\(count) · \(calls.describeCalls()) app=\(appStateLabel())")
            lastLoggedCallCount = count
        }
        if !calls.ringingIncomingCalls().isEmpty { hadCallWhileArmed = true }
        if hadCallWhileArmed, calls.currentCalls.allSatisfy(\.hasEnded) {
            enterPerformedState(reason: "CXCall.poll: call gone")
            return
        }
        syncOngoingIncomingCalls()
        guard !calls.ringingIncomingCalls().isEmpty else { return }
        if isAudible {
            verifyAudibleWhileRinging()
        } else {
            attemptAutoTrigger(source: "CXCall.poll")
        }
    }

    private func appStateLabel() -> String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "?"
        }
    }

    private func logAudioSession(context: String) {
        let s = AVAudioSession.sharedInstance()
        dlog("[AUDIO] \(context) cat=\(s.category.rawValue) active otherAudio=\(s.isOtherAudioPlaying) secondarySilenceHint=\(s.secondaryAudioShouldBeSilencedHint) outVol=\(String(format: "%.2f", s.outputVolume))")
    }

    private func schedulePlayRetries(origin: String) {
        for delay in [0.1, 0.28, 0.55] {
            onMain(after: delay) { [weak self] in
                guard let self, self.isArmed, !self.isAudible else { return }
                guard self.hasLikelyIncomingCallSignal() || origin.contains("toque") else { return }
                self.autoTriggerCooldownUntil = 0
                dlog("[TRIGGER] reintento +\(delay)s [\(origin)]")
                self.trigger(source: "\(origin).retry")
            }
        }
    }

    private func ensureStandby() {
        refreshArmedState(reason: "interrupción/standby")
    }

    private func ensureVolumeButtonWatch() {
        guard volumeObservation == nil else { return }
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            onMain(after: 0) {
                guard let self else { return }
                let old = change.oldValue ?? 0
                let new = change.newValue ?? 0
                dlog("Volumen multimedia \(String(format: "%.2f", old)) → \(String(format: "%.2f", new))")
                if CardSongSession.shared.capturesVolumeButtons {
                    if SystemVolume.shared.isProgrammaticVolumeChange {
                        dlog("[CARD] volume ignored (programmatic slider)")
                        return
                    }
                    if !SystemVolume.shared.isUserInitiatedHardwareChange(from: old, to: new) {
                        dlog("[CARD] volume ignored (headroom / programmatic echo)")
                        return
                    }

                    let volumeUp = new > old + 0.001
                    let volumeDown = new < old - 0.001

                    if volumeDown {
                        if FakePostCallShareGate.shouldOpenSharePostCall(
                            phase: self.phase,
                            performed: self.performed,
                            isArmed: self.isArmed
                        ) {
                            let postCallSettling = CACurrentMediaTime() <= self.ignoreVolumeChangesUntil
                            if postCallSettling, !self.performed {
                                dlog("[CARD] volume down ignored (post outgoing call · scan=up only)")
                                return
                            }
                            self.ignoreVolumeChangesUntil = CACurrentMediaTime() + 0.6
                            SystemVolume.shared.set(old, label: "post-call share")
                            self.openFakeShareAfterCallIfNeeded()
                            dlog("[CARD] volume down → Share (post-call ringtone)")
                            return
                        }
                        dlog("[CARD] volume down ignored (card scan is **volume up** only)")
                        return
                    }

                    guard volumeUp else { return }

                    if CACurrentMediaTime() < self.postOutgoingSpectatorSuppressVolumeUpUntil,
                       !SystemVolume.shared.isUserInitiatedHardwareChange(from: old, to: new) {
                        dlog("[CARD] volume up ignored (outgoing call ended · spurious)")
                        return
                    }

                    guard self.acceptsCardVolumeScanTrigger(logReason: true) else { return }
                    let revert = SystemVolume.shared.levelForCardScanVolumeRevert(prePress: old)
                    self.ignoreVolumeChangesUntil = CACurrentMediaTime() + 0.35
                    SystemVolume.shared.set(revert, label: revert == old ? "card scan revert" : "card scan revert (headroom)")
                    CardSongSession.shared.volumeScanTriggered()
                    dlog("[CARD] volume up → scan triggered (\(String(format: "%.2f", old)) → \(String(format: "%.2f", new)), revert \(String(format: "%.2f", revert)))")
                    return
                }
                guard CACurrentMediaTime() > self.ignoreVolumeChangesUntil else { return }

                if new < old - 0.001,
                   FakePostCallShareGate.shouldOpenSharePostCall(
                       phase: self.phase,
                       performed: self.performed,
                       isArmed: self.isArmed
                   ) {
                    self.ignoreVolumeChangesUntil = CACurrentMediaTime() + 0.6
                    SystemVolume.shared.set(old, label: "post-call share")
                    self.openFakeShareAfterCallIfNeeded()
                    return
                }

                guard FakePostCallVolumeGate.shouldTogglePlayOnVolume(
                    volumeButtonTrigger: Prefs.volumeButtonTrigger,
                    isArmed: self.isArmed,
                    performed: self.performed,
                    cardCaptureUsesVolume: CardSongSession.shared.capturesVolumeButtons
                ) else { return }
                self.ignoreVolumeChangesUntil = CACurrentMediaTime() + 0.6
                SystemVolume.shared.set(old)
                self.toggleManual()
            }
        }
    }

    // MARK: Experimentos

    func runReadOnlyProbes() {
        probeResults = PrivateProbes.runReadOnlyBatch()
    }

    #if MAGIC_PRIVATE_PROBES
    func runToneSet() {
        probeResults = [PrivateProbes.toneLibrarySet(Prefs.toneIdentifierToTry)]
    }

    func runToneRestore() {
        probeResults = [PrivateProbes.toneLibraryRestore()]
    }

    func runRingerVolume(_ value: Float) {
        probeResults = [PrivateProbes.ringtoneVolumeSet(value), PrivateProbes.ringtoneVolumeRead()]
    }

    func runRingerVolumeMax() {
        probeResults = PrivateProbes.ringerVolumeMaxExperiment()
    }
    #endif

    /// Ruta 1: intento opcional de subir el volumen del timbre (API privada; puede no hacer nada).
    private func attemptRingerVolumeMaxIfEnabled(context: String) {
        #if MAGIC_PRIVATE_PROBES
        guard Prefs.attemptRingerMaxOnStage else { return }
        let results = PrivateProbes.ringerVolumeMaxExperiment()
        probeResults = results
        dlog("Ruta 1 [\(context)]: intento volumen timbre al máximo — \(results.map { $0.outcome.rawValue }.joined(separator: ", "))")
        #endif
    }

    /// After Unknown spectator outgoing call: silent mid media volume for Camera scan + brief spurious-up gate.
    func beginVolumeIgnoreAfterOutgoingSpectatorCall() {
        postOutgoingSpectatorSuppressVolumeUpUntil = CACurrentMediaTime() + 4.0
        postSpectatorCallScanHeadroomPending = true
        postSpectatorCallVolumeHeadroomTask?.cancel()
        postSpectatorCallVolumeHeadroomTask = Task { @MainActor [weak self] in
            await self?.runPostSpectatorCallScanHeadroom()
        }
        dlog("[VOLUME] post-call scan headroom scheduled · 4s spurious-up gate · volume down → Share only after hang-up")
    }

    private func runPostSpectatorCallScanHeadroom() async {
        let target = SystemVolume.postSpectatorCallScanLevel
        let maxAttempts = 28
        for attempt in 0 ..< maxAttempts {
            if Task.isCancelled { return }
            guard isArmed || postSpectatorCallScanHeadroomPending else { return }

            if !SystemVolume.shared.isAttached {
                if attempt == 0 {
                    dlog("[VOLUME] post-call headroom · waiting for MPVolumeView")
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
                continue
            }

            let before = SystemVolume.shared.outputVolume
            extendIgnoreForProgrammaticCardVolume(reason: "post-call headroom (silent)")
            SystemVolume.shared.set(target, label: "post-call headroom (silent)", sliderRetries: 8)
            postSpectatorCallScanHeadroomPending = false
            dlog("[VOLUME] post-call headroom \(String(format: "%.2f", target)) (silent) · was \(String(format: "%.2f", before))")
            return
        }
        postSpectatorCallScanHeadroomPending = false
        dlog("[VOLUME] post-call headroom · MPVolumeView unavailable after retries")
    }

    /// Pre-arm media volume below 100 % / above 0 % so the first hardware press always produces KVO (volume up at max is silent).
    /// `entry`: Perform just started — drop to `cardScanHeadroomLevel` whenever media is above it, not only at 100 %.
    func primeCardVolumeScanHeadroom(reason: String, entry: Bool = false) {
        guard usesCardInput, isArmed else {
            dlog("[CARD] headroom skipped (\(reason)) · card=\(usesCardInput) armed=\(isArmed)")
            return
        }
        guard !CardSongSession.shared.isLocked else {
            dlog("[CARD] headroom skipped (\(reason)) · song already locked")
            return
        }
        cardVolumeHeadroomTask?.cancel()
        cardVolumeHeadroomTask = Task { @MainActor [weak self] in
            await self?.runCardVolumeHeadroomPrime(reason: reason, entry: entry)
        }
    }

    private func runCardVolumeHeadroomPrime(reason: String, entry: Bool) async {
        let maxAttempts = 28
        for attempt in 0 ..< maxAttempts {
            if Task.isCancelled { return }
            guard usesCardInput, isArmed else { return }

            if postSpectatorCallScanHeadroomPending {
                if attempt == 0 {
                    dlog("[CARD] headroom · deferring to post-call mid level (\(reason))")
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
                continue
            }

            if !SystemVolume.shared.isAttached {
                if attempt == 0 {
                    dlog("[CARD] headroom · waiting for MPVolumeView (\(reason))")
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
                continue
            }

            let applied = entry
                ? SystemVolume.shared.dropToCardScanLevelIfAbove(reason: reason)
                : SystemVolume.shared.ensureHeadroomForHardwareVolumeButtons(reason: reason)
            if applied {
                extendIgnoreForProgrammaticCardVolume(reason: "headroom \(reason)")
                cameraVolumeScanReadyAt = max(cameraVolumeScanReadyAt, CACurrentMediaTime() + 0.4)
                try? await Task.sleep(nanoseconds: 450_000_000)
                if Task.isCancelled { return }
                let now = SystemVolume.shared.outputVolume
                dlog("[CARD] headroom verify (\(reason)) · media vol now \(String(format: "%.2f", now))")
                if SystemVolume.shared.isAtMediaVolumeCeiling {
                    dlog("[CARD] headroom FAILED · iOS ignored the hidden volume slider · lower volume by hand once")
                }
            } else if SystemVolume.shared.isAtMediaVolumeCeiling {
                dlog("[CARD] volume up blocked (still at ceiling — headroom pending; press **volume up** to scan)")
            }
            return
        }
        dlog("[CARD] headroom · MPVolumeView unavailable after retries (\(reason)) · press **volume up** to scan")
    }

    private func extendIgnoreForProgrammaticCardVolume(reason: String) {
        let until = CACurrentMediaTime() + 1.05
        ignoreVolumeChangesUntil = max(ignoreVolumeChangesUntil, until)
        dlog("[CARD] headroom ignore window · \(reason) · ~\(String(format: "%.1f", until - CACurrentMediaTime()))s")
    }

    /// Camera OCR: hardware volume may start a scan (KVO / Camera Control gate only).
    func acceptsCardVolumeScanTrigger(logReason: Bool = false) -> Bool {
        guard usesCardInput, isArmed else {
            if logReason { dlog("[CARD] volume ignored (not armed card perform)") }
            return false
        }
        guard CardSongSession.shared.capturesVolumeButtons else {
            if logReason { dlog("[CARD] volume ignored (volume capture off)") }
            return false
        }
        guard CACurrentMediaTime() >= cameraVolumeScanReadyAt else {
            if logReason { dlog("[CARD] volume ignored (perform UI settling)") }
            return false
        }
        guard CACurrentMediaTime() > ignoreVolumeChangesUntil else {
            if logReason {
                dlog("[CARD] volume up ignored (cooldown · \(String(format: "%.2f", ignoreVolumeChangesUntil - CACurrentMediaTime()))s left)")
            }
            return false
        }
        if SystemVolume.shared.isAtMediaVolumeCeiling {
            if logReason {
                dlog("[CARD] volume up ignored (at ceiling — applying headroom; then press **volume up** once)")
            }
            primeCardVolumeScanHeadroom(reason: "at ceiling before scan")
            return false
        }
        return true
    }

    /// Card scan: keep mid media volume until OCR lock so hardware **volume up** can trigger scans.
    var cardNeedsScanVolumeHeadroom: Bool {
        usesCardInput && isArmed && !CardSongSession.shared.isLocked
    }

    /// After preview loads during Perform — skip max-volume boost while Card still needs scan headroom.
    func applyPerformMediaVolumeAfterSongReady() {
        if cardNeedsScanVolumeHeadroom {
            dlog("[VOLUME] skip fake playback boost on songReady (card scan headroom)")
            primeCardVolumeScanHeadroom(reason: "songReady")
            return
        }
        reinforcePerformOutputVolume(reason: "songReady")
    }

    /// Fake Ringtone: best-effort **device** media volume to 100 % via hidden `MPVolumeView` (app gain stays on **Playback volume**).
    func applyFakePerformMediaVolumeBoost(reason: String) {
        reinforcePerformOutputVolume(reason: reason)
    }

    /// Same volume path as Perform `trigger`: **Playback volume** slider + system media boost.
    func applyPerformancePlaybackVolume(reason: String) {
        reinforcePerformOutputVolume(reason: reason)
    }

    /// Best-effort loud Perform: built-in speaker, device media at max, clip at **Playback volume**.
    func reinforcePerformOutputVolume(reason: String) {
        _ = RingtoneAudioEngine.applyBuiltInSpeakerOverride(reason: reason)
        let needsBoost = !reason.contains("health") || SystemVolume.shared.isBelowMediaMaximum()
        if needsBoost {
            ignoreVolumeChangesUntil = CACurrentMediaTime() + 1.2
            SystemVolume.shared.captureAndBoostToMaximum(sliderRetries: 16)
            let vol = SystemVolume.shared.outputVolume
            dlog("[VOLUME] reinforce (\(reason)) media=\(String(format: "%.2f", vol)) attached=\(SystemVolume.shared.isAttached) playback=\(Int(Prefs.fakePlaybackVolume * 100))%")
        }
        refreshPerformClipGainIfAudible(reason: reason)
    }

    /// Re-applies app clip gain after iOS or MPVolumeView changes (fake ringtone path only).
    private func refreshPerformClipGainIfAudible(reason: String) {
        guard isAudible, !interferenceShow.isActive, audio.isAudible, let player = audio.player else { return }
        let level = Float(Prefs.fakePlaybackVolume)
        player.volume = level
        dlog("[VOLUME] clip gain \(String(format: "%.2f", level)) (\(reason))")
    }

}

private func onMain(after delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
        MainActor.assumeIsolated(body)
    }
}
