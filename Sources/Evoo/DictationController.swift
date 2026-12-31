import AppKit
import Combine
import EvooCore
import EvooRefine
import EvooSpeech
import FluidAudio
import os

/// Owns the dictation lifecycle:
/// Fn → record → local ASR → clean → local LLM refine → paste at cursor.
@MainActor
final class DictationController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording
        case transcribing
        case refining
        case message(String) // transient notice shown in the pill
    }

    @Published private(set) var phase: Phase = .idle
    /// Recent input levels for the pill waveform — its own object, so a level update redraws only the waveform,
    /// not everything that watches the controller.
    let meter = LevelMeterModel()
    /// What shows above the pill while you speak: the words so far, and whether this is a command.
    let live = LivePreviewModel()
    /// fn + ⌃: everything said in this recording is a command (or a chain of them), never typed as text.
    private var commandMode = false
    /// What the speech model has made of this recording so far (the words shown above the pill).
    private var heardWhileSpeaking = ""
    var levels: [Float] { meter.levels }
    @Published private(set) var lastText: String?
    @Published private(set) var lastTimings: String?
    /// Human-readable model status, e.g. "Downloading Whisper… 42%".
    @Published private(set) var modelStatus: String?
    @Published private(set) var refinerDownloadProgress: Double?
    /// Result of the last learn-from-edits check, shown in Settings → Learning.
    @Published private(set) var learningStatus: String?

    let settings = AppSettings.shared
    let permissions = Permissions()

    private let log = Logger(subsystem: "app.evoo", category: "dictation")
    private let hotkeys = FnKeyMonitor()
    private let recorder = AudioRecorder()
    /// The mic starts and stops here, so a key press never waits on CoreAudio.
    private let micQueue = DispatchQueue(label: "app.evoo.mic", qos: .userInteractive)
    private var refinerLoading = false
    /// The text just before the cursor, read at fn-down: for the space before the dictation, and as context
    /// for the AI polish.
    private var textBeforeCursor: Task<String?, Never>?
    private var selectionTask: Task<String?, Never>?
    private var mainStall: Duration = .zero
    #if DEBUG
    /// Debug toggle: record and report, never transcribe or paste.
    var debugDryRun = false
    /// Debug: run everything, but log the text instead of pasting it.
    var debugNoPaste = false
    #endif
    /// A quick fn tap: still recording for a moment (in case a second tap makes it hands-free), but the pill
    /// already looks idle — a tap shouldn't leave anything on screen.
    @Published private(set) var provisional = false
    /// The small 110M model only knows English; every other language needs the 0.6B (v3).
    private let engines = SpeechEngines(parakeetVersion: AppSettings.shared.fastestModel && AppSettings.shared.language == .english ? .tdtCtc110m : .v3)
    private let refiner = LlamaRefiner()
    private lazy var pipeline = DictationPipeline(refiner: refiner)
    private let injector = TextInjector()
    private let editWatcher = EditWatcher()
    private let streaming = StreamingDictation()
    private var polisher: StreamingPolisher?
    private var speculationLoop: Task<Void, Never>?
    /// Names read from the screen while the user speaks; ready by the time fn goes up.
    private var screenNames: Task<[String], Never>?
    private var targetApp: String?
    /// Opens the History & Notes window (owned by the app delegate).
    var onOpenHistory: (() -> Void)?
    /// Opens the Class Notes window, optionally searching for something.
    var onOpenClassNotes: ((String?) -> Void)?
    /// Text selected when fn went down — the target of "rewrite by voice".
    private var selectionAtStart: String?

    private var smartCleanupReady: Bool {
        settings.smartCleanup && SystemInfo.canRunSmartCleanup && refiner.isLoaded
    }

    /// Polish with context (fixes misheard words): 16 GB+ Macs with the 1.7B or 4B model.
    private var contextualPolish: Bool {
        !SystemInfo.isLowMemory && refiner.loadedModel?.readsContext == true
    }

    private var gesture: HotkeyGesture
    private var gestureTimer: Task<Void, Never>?
    private var processing: Task<Void, Never>?
    private var maxDurationTimer: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    /// Increments per dictation, so late results from an abandoned one are ignored.
    private var session = 0
    private var messageTimer: Task<Void, Never>?
    private var handsFreeFromUI = false
    private var cancellables: Set<AnyCancellable> = []

    private static let maxRecordingSeconds: Double = 300
    private static let minRecordingSeconds: Double = 0.3
    /// Generous: smart cleanup / rewrite-by-voice runs a local LLM (about a second on 16 GB Macs).
    private static let processingTimeoutSeconds: Double = 45

    init() {
        gesture = HotkeyGesture(mode: AppSettings.shared.activationMode)
        hotkeys.onEvent = { [weak self] event in self?.handle(event) }
        editWatcher.onLessons = { [weak self] lessons, app in self?.learn(lessons, app: app) }
        editWatcher.onStatus = { [weak self] status in self?.learningStatus = status }
        editWatcher.onPair = { [weak self] app, inserted, final in
            guard let self else { return }
            if self.settings.keepDictationLog { DictationLog.shared.noteEdit(inserted: inserted, final: final, app: app) }
            guard self.settings.learnStyle else { return }
            StyleStore.shared.add(StylePair(app: app, evoo: inserted, sent: final))
        }
        recorder.onLevel = { [weak self] level in
            Task { @MainActor in self?.push(level: level) }
        }

        settings.$activationMode.dropFirst().sink { [weak self] mode in
            self?.gesture = HotkeyGesture(mode: mode)
        }.store(in: &cancellables)
        settings.$language.combineLatest(settings.$engine).dropFirst()
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.prepareSpeechModel() }
            .store(in: &cancellables)
        // "Keep the microphone ready": switched on/off, or a different microphone chosen.
        settings.$keepMicReady.combineLatest(settings.$microphoneUID).dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateMicStandby() } }
            .store(in: &cancellables)
        recorder.onEngineReset = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.log.notice("mic: audio engine was reset by macOS — restarting standby")
                self.updateMicStandby()
            }
        }
        settings.$fastestModel.combineLatest(settings.$language).dropFirst()
            .sink { [weak self] fastest, language in
                self?.engines.setParakeetVersion(fastest && language == .english ? .tdtCtc110m : .v3)
                self?.prepareSpeechModel()
            }
            .store(in: &cancellables)
        settings.$snippets
            .sink { [weak self] snippets in self?.pipeline.snippets = snippets }
            .store(in: &cancellables)
        settings.$personalWords.dropFirst()
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.applyVocabulary() }
            .store(in: &cancellables)
        settings.$smartCleanup.dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.prepareRefiner() } }
            .store(in: &cancellables)
        settings.$refinerModel.combineLatest(settings.$refinementEnabled, settings.$language).dropFirst()
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.prepareRefiner() }
            .store(in: &cancellables)
    }

    // MARK: - Startup

    func bootstrap() {
        DictationPipeline.preload()
        InstalledApps.shared.scan()
        applyVocabulary()
        permissions.refresh()
        startHotkeysIfPossible()
        prepareSpeechModel()
        prepareRefiner()
    }

    func startHotkeysIfPossible() {
        permissions.refresh()
        if !hotkeys.isRunning, permissions.granted[.inputMonitoring] == true {
            hotkeys.start()
        }
    }

    /// Loads the model for the current language in the background. Never blocks dictation, and keeps
    /// the English model (Parakeet, small and fast) loaded so switching back is instant.
    func prepareSpeechModel() {
        let id = settings.resolvedEngine
        if id == .tiny { engines.setTinyPack(settings.language.tinyPack) }
        guard engines.ready(id) == nil else {
            modelStatus = nil
            engines.unload(except: [id, .parakeet])
            return
        }
        modelStatus = id == .whisper
            ? "Preparing the Hindi/Hinglish model — the first time takes a few minutes. English keeps working."
            : id == .tiny ? "Preparing \(settings.language.englishName) — a small download the first time."
            : "Preparing the English model…"
        Task {
            do {
                try await engines.prepare(id)
                if settings.resolvedEngine == id { modelStatus = nil }
                engines.unload(except: [settings.resolvedEngine, .parakeet])
            } catch {
                modelStatus = "Speech model failed to load: \(error.localizedDescription)"
                log.error("ASR load failed: \(error.localizedDescription)")
            }
        }
    }

    func applyVocabulary() {
        pipeline.dictionary = PersonalDictionary(settings.personalWords)
    }

    /// On 8 GB Macs the polish model gives its memory back after a while without dictating; it reloads (about a
    /// second) the next time fn goes down.
    private var idleUnload: Task<Void, Never>?
    private static let idleUnloadMinutes = 10

    private func scheduleIdleUnload() {
        idleUnload?.cancel()
        guard SystemInfo.isLowMemory else { return }
        idleUnload = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleUnloadMinutes * 60))
            guard !Task.isCancelled, let self, self.phase == .idle, self.refiner.isLoaded,
                  ClassNotesModel.shared.recorder == nil, ClassNotesModel.shared.makingStudyPack == nil else { return }
            self.refiner.unload()
            self.toolCaller.unload()
            self.log.notice("polish model unloaded after \(Self.idleUnloadMinutes) idle minutes")
        }
    }

    func prepareRefiner() {
        let wanted = settings.smartCleanup && SystemInfo.canRunSmartCleanup
        guard wanted else { return refiner.unload() }
        let model = settings.refinerModel
        guard ModelDownloader.isInstalled(model), !refinerLoading else { return }
        refinerLoading = true
        Task {
            defer { refinerLoading = false }
            do {
                try await refiner.load(model, language: settings.language)
                // Layer 2: the add-on fine-tuned on this person's edits, if there is one for this model.
                let personal = PersonalModel.shared
                if settings.learnStyle, settings.usePersonalModel, personal.hasAdapter(for: model) {
                    let ok = try await refiner.setAdapter(path: personal.adapter(for: model).path)
                    log.notice("personal add-on \(ok ? "loaded" : "failed to load", privacy: .public)")
                }
            } catch {
                log.error("Refiner load failed: \(error.localizedDescription)")
            }
        }
    }

    /// Frees the polish model's memory while the personal model trains (dictation still works, unpolished).
    func pauseRefinerForTraining() {
        refiner.unload()
    }

    struct AdapterScore { var distance: Double; var exact: Int }

    /// How close polish gets to what the person actually sent, without and with a trained add-on.
    func evaluateAdapter(_ url: URL, on pairs: [StylePair]) async throws -> (base: AdapterScore, adapter: AdapterScore) {
        let model = settings.refinerModel
        if refiner.loadedModel != model { try await refiner.load(model, language: .english) }
        func score() async throws -> AdapterScore {
            var total = 0.0, exact = 0
            for p in pairs {
                let out = try await refiner.refine(p.evoo, language: .english)
                total += PersonalTraining.distance(out, p.sent)
                if out == p.sent { exact += 1 }
            }
            return AdapterScore(distance: total / Double(max(1, pairs.count)), exact: exact)
        }
        _ = try await refiner.setAdapter(path: nil)
        let base = try await score()
        guard try await refiner.setAdapter(path: url.path) else { throw RefinerError.loadFailed }
        let adapter = try await score()
        _ = try await refiner.setAdapter(path: nil)
        return (base, adapter)
    }

    func downloadRefiner(enableCleanup: Bool = true, thenNotesModel: Bool = false) {
        let model = settings.refinerModel
        guard refinerDownloadProgress == nil else { return }
        refinerDownloadProgress = 0
        Task {
            do {
                try await ModelDownloader.download(model) { p in
                    Task { @MainActor in self.refinerDownloadProgress = p }
                }
                refinerDownloadProgress = nil
                if enableCleanup, SystemInfo.canRunSmartCleanup { settings.smartCleanup = true } // downloaded to use it
                prepareRefiner()
                if thenNotesModel, !notesModelInstalled { downloadNotesModel() }
            } catch {
                refinerDownloadProgress = nil
                show("Download failed: \(error.localizedDescription)")
            }
        }
    }

    var refinerInstalled: Bool { ModelDownloader.isInstalled(settings.refinerModel) }

    // MARK: - Hotkey

    private func handle(_ event: FnKeyMonitor.Event) {
        let now = ProcessInfo.processInfo.systemUptime
        switch event {
        case .escape:
            if phase == .recording { cancel() }
            return
        case .returnKey:
            return editWatcher.observe() // "send" — see what the user changed before it's gone
        case .fnDown where handsFreeFromUI && phase == .recording:
            return stop()
        case .commandKey:
            if phase == .recording, !commandMode, settings.appCommands {
                commandMode = true
                live.command = true
            }
            return
        case .fnDown: apply(gesture.handle(.fnDown(at: now)))
        case .fnUp: apply(gesture.handle(.fnUp(at: now)))
        case .otherKey: apply(gesture.handle(.otherKey(at: now)))
        }
        updateProvisional()
        scheduleGestureTimeout()
    }

    private func scheduleGestureTimeout() {
        gestureTimer?.cancel()
        guard let deadline = gesture.pendingDeadline else { return }
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime) + 0.01
        gestureTimer = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            apply(gesture.timeout(now: ProcessInfo.processInfo.systemUptime))
            updateProvisional()
        }
    }

    private func updateProvisional() {
        let tap = if case .tapPending = gesture.phase { true } else { false }
        provisional = tap && phase == .recording
    }

    private func apply(_ action: HotkeyAction?) {
        switch action {
        case .start: start()
        case .stop: stop()
        case .cancel: cancel()
        case nil: break
        }
    }

    // MARK: - Lifecycle

    /// Hands-free start/stop from the pill's mic button or the menu.
    func toggleFromUI() {
        if phase == .recording {
            stop()
        } else {
            gesture.reset()
            start()
            handsFreeFromUI = phase == .recording
        }
    }

    func start() {
        guard phase == .idle || isMessage else { return }
        // Class notes swap in the 4B model; dictation goes back to its own (faster) one once the class is over.
        if refiner.loadedModel != settings.refinerModel, ClassNotesModel.shared.recorder == nil,
           ClassNotesModel.shared.makingStudyPack == nil, settings.smartCleanup
        {
            prepareRefiner()
        }
        let t0 = ContinuousClock.now
        var marks: [String] = []
        func mark(_ what: String) { marks.append("\(what) \((ContinuousClock.now - t0).ms)ms") }
        defer { log.notice("fn-down timing: \(marks.joined(separator: ", "), privacy: .public)") }
        mark("begin")
        // Don't record if the model for this language isn't ready — say so instead of hanging.
        guard engines.ready(settings.resolvedEngine) != nil else {
            gesture.reset()
            prepareSpeechModel()
            let what = settings.language.englishName
            return show("\(what) model is still preparing (first time only) — try again shortly")
        }
        permissions.refresh()
        mark("permissions")
        guard permissions.granted[.microphone] == true else {
            permissions.request(.microphone)
            return show("Allow microphone access for Evoo")
        }
        // The pill opens on the very next frame; the mic starts in the background (40–200 ms) and the audio
        // from that moment on is kept. Nothing on the main thread waits for it.
        meter.reset()
        commandMode = false
        live.reset()
        scheduleIdleUnload()
        phase = .recording
        provisional = false
        mark("pillShown")
        let device = settings.microphoneUID
        let pressedAt = ContinuousClock.now
        recorder.onFirstAudio = { [log] in
            log.notice("mic: first audio \((ContinuousClock.now - pressedAt).ms, privacy: .public) ms after fn")
        }
        micQueue.async { [recorder, weak self] in
            do { try recorder.start(deviceUID: device) } catch {
                DispatchQueue.main.async {
                    guard let self, self.phase == .recording else { return }
                    self.gesture.reset()
                    self.endRecordingSession()
                    self.show(error.localizedDescription)
                }
            }
        }
        // Everything else waits until the pill is on screen.
        // Whether to add a space before the text: read now, in the background, never after release.
        let textBefore = Task.detached(priority: .userInitiated) { ScreenText.textBeforeCursor(limit: RefinePrompt.maxContext) }
        textBeforeCursor = textBefore
        // Reading other apps' text boxes can be slow (Chrome, big documents): never on the main thread, which
        // draws the pill.
        Task { await editWatcher.observeInBackground() } // did the user edit the last dictation? (learning)
        selectionAtStart = nil
        if smartCleanupReady {
            selectionTask = Task.detached(priority: .userInitiated) { ScreenText.selectedText() }
        }
        // The start tick plays right now, while the mic is still starting: it's 45 ms long, so it's over before
        // any audio is recorded. (The old 0.56 s chime played 180 ms in and had to be blanked out of the
        // recording — which swallowed the first word when you started talking right away.)
        playStartSound()
        // Read names on screen (chat header, recipients…) in the background while the user speaks.
        screenNames = settings.useScreenContext && permissions.granted[.accessibility] == true
            ? Task.detached(priority: .userInitiated) {
                ContextVocabulary.names(from: ScreenText.capture(), isKnownWord: DictationPipeline.isKnownWord)
            }
            : nil
        // While fn is held, transcribe during pauses so the text is ready the moment fn goes up.
        // Long dictations: finished stretches are transcribed while you speak, and (with AI polish on) finished
        // sentences are polished in the background — so releasing fn only leaves the last few seconds to do.
        streaming.reset()
        streaming.language = settings.language
        polisher = nil
        if smartCleanupReady, settings.language == .english {
            let refiner = self.refiner
            let tone = Tone.forApp(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
            let language = settings.language
            // Your own edits steer the polish: a style line and a couple of similar past edits (see PersonalStyle).
            // Measured: the 1.7B model ignores style examples (same output, +0.1–1 s), so only the 4B gets them.
            let pairs = settings.learnStyle && settings.refinerModel == .qwen3_4b ? StyleStore.shared.pairs : []
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            // Contextual polish (16 GB+ with the 1.7B/4B): every sentence, with what came before it — the earlier
            // sentences and the text already in the box — so misheard words get fixed. The 0.6B is too small to
            // use context well, so 8 GB Macs keep the quick fixes-only polish.
            let contextual = contextualPolish
            polisher = StreamingPolisher(contextual: contextual) { text, earlier in
                let personal = PersonalStyle.context(for: text, app: app, pairs: pairs)
                var context = earlier
                if contextual, let onScreen = await Self.value(of: textBefore, within: 50) ?? nil {
                    context = [onScreen, earlier ?? ""].joined(separator: " ")
                }
                return try? await refiner.refine(text, language: language, tone: tone, personal: personal,
                                                 context: context)
            }
        }
        let startStyle: OutputStyle? = settings.formatText
            ? OutputStyle.forApp(NSWorkspace.shared.frontmostApplication?.bundleIdentifier) : nil
        // When you pause (most people do, just before letting go), the whole dictation so far is transcribed —
        // and now polished too, so a release right after the pause finds it ready.
        let showWords = settings.livePreview
        heardWhileSpeaking = ""
        streaming.onWholeResult = { [weak self] raw, atPause in
            self?.heardWhileSpeaking = raw
            if showWords, let self, self.phase == .recording { self.live.show(raw) }
            // A command is never polished, so don't spend the Mac's effort preparing a polish for it.
            guard let self, !self.commandMode, let polisher = self.polisher, !raw.isEmpty else { return }
            let post = self.pipeline.postProcess(raw, language: self.settings.language, style: startStyle)
            // Mid-speech: polish the sentences already finished. At a pause: the last one too.
            if atPause { polisher.prefetchAll(post.text) } else { polisher.prefetch(post.text) }
        }
        streaming.onCommit = { [weak self] raw, partial in
            if showWords, let self, self.phase == .recording,
               self.recorder.sampleCount > Int(StreamingDictation.wholeClipLimit * AudioRecorder.sampleRate) { self.live.show(raw) }
            // Up to 45 s the final text comes from the whole-recording transcript, so that is what gets
            // pre-polished (onWholeResult above); pieces only beyond that. Mixing the two meant nothing matched
            // at release (measured: 6.9 s of polish left for a 41 s dictation).
            guard let self, !self.commandMode, let polisher = self.polisher,
                  self.recorder.sampleCount > Int(StreamingDictation.wholeClipLimit * AudioRecorder.sampleRate)
            else { return }
            let post = self.pipeline.postProcess(raw, language: self.settings.language, style: startStyle)
            polisher.prefetch(post.text, partialStart: partial)
        }
        mainStall = .zero
        speculationLoop = Task { [weak self] in
            while !Task.isCancelled {
                let asleep = ContinuousClock.now
                try? await Task.sleep(for: .milliseconds(100))
                // How late the main thread woke us: anything big here is a visible stutter in the pill.
                let late = ContinuousClock.now - asleep - .milliseconds(100)
                if let self, late > self.mainStall { self.mainStall = late }
                guard let self, self.phase == .recording,
                      let engine = self.engines.ready(self.settings.resolvedEngine) else { continue }
                let from = self.streaming.committedSamples
                self.streaming.consider(recent: self.recorder.snapshot(from: from), from: from, engine: engine)
                if self.recorder.sampleCount <= Int(StreamingDictation.wholeClipLimit * AudioRecorder.sampleRate) {
                    self.streaming.considerWhole(self.recorder.snapshot(), engine: engine)
                }
            }
        }
        maxDurationTimer = Task {
            try? await Task.sleep(for: .seconds(Self.maxRecordingSeconds))
            if !Task.isCancelled, phase == .recording { stop() }
        }
    }

    func stop() {
        guard phase == .recording else { return }
        let releasedAt = ContinuousClock.now
        endRecordingSession()
        let tEnd = (ContinuousClock.now - releasedAt).ms
        let samples = micQueue.sync { recorder.detach() }
        let tDetach = (ContinuousClock.now - releasedAt).ms
        micQueue.async { [recorder] in recorder.shutDown() } // the slow part, off the main thread
        rearmMicIfNeeded()
        let seconds = Double(samples.count) / AudioRecorder.sampleRate
        let voiced = AudioStats.voicedSeconds(samples)
        let tVoiced = (ContinuousClock.now - releasedAt).ms
        log.notice("recorded \(String(format: "%.2f", seconds), privacy: .public) s of audio, \(String(format: "%.2f", voiced), privacy: .public) s voiced · longest main-thread stall \(self.mainStall.ms) ms · stop steps: end \(tEnd), detach \(tDetach), voiced \(tVoiced) ms")
        #if DEBUG
        if debugDryRun {
            log.notice("dry run: \(AudioStats.hasNoSpeech(samples) ? "silent" : "NOT silent", privacy: .public)")
            phase = .idle
            return
        }
        #endif
        // Nothing more to pre-polish: whatever runs now would only compete with the final result.
        streaming.onWholeResult = nil
        streaming.onCommit = nil
        // Too quiet to count as speech — unless the speech model already made words of it while you spoke (a soft
        // voice or a low mic level): words you saw above the pill must not be thrown away.
        let heardWords = heardWhileSpeaking.split(separator: " ").count >= 2
        let quiet = AudioStats.hasNoSpeech(samples, voiced: voiced)
        if quiet, heardWords { log.notice("quiet recording kept: words were heard while speaking") }
        guard seconds >= Self.minRecordingSeconds, !quiet || heardWords else {
            log.notice("recording dropped: \(seconds < Self.minRecordingSeconds ? "too short" : "no speech heard", privacy: .public) (loudest level \(String(format: "%.4f", AudioStats.peakLevel(samples)), privacy: .public))")
            // A real attempt (not a brushed key) deserves an answer.
            if seconds >= 1.5 { show("Didn't hear anything — is the microphone picking you up?") } else { phase = .idle }
            return
        }
        let tCheck = (ContinuousClock.now - releasedAt).ms
        // No sound on release: a "done" sound before the text lands made the wait feel longer.
        let tSound = (ContinuousClock.now - releasedAt).ms
        phase = .transcribing
        let tPhase = (ContinuousClock.now - releasedAt).ms
        // Style the text for the app that will receive it: Markdown, bullets, or a single line for terminals.
        let targetApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        self.targetApp = targetApp
        let style: OutputStyle? = settings.formatText ? OutputStyle.forApp(targetApp) : nil
        session += 1
        let current = session
        let stopMs = (ContinuousClock.now - releasedAt).ms
        processing = Task {
            let queued = (ContinuousClock.now - releasedAt).ms
            if queued > 50 {
                log.notice("release: stop() took \(stopMs) ms (checks \(tCheck), sound \(tSound), pill \(tPhase)), processing started after \(queued) ms")
            }
            await process(samples, seconds: seconds, style: style, session: current, releasedAt: releasedAt)
        }
        // Safety net: never stay stuck in "transcribing".
        watchdog?.cancel()
        watchdog = Task {
            try? await Task.sleep(for: .seconds(Self.processingTimeoutSeconds + seconds / 2))
            guard !Task.isCancelled, session == current, phase == .transcribing || phase == .refining else { return }
            processing?.cancel()
            show("That took too long — please try again")
        }
    }

    func cancel() {
        endRecordingSession()
        _ = micQueue.sync { recorder.detach() }
        micQueue.async { [recorder] in recorder.shutDown() }
        provisional = false
        processing?.cancel()
        watchdog?.cancel()
        session += 1
        phase = .idle
    }

    private func endRecordingSession() {
        live.reset(keepCommand: true)

        maxDurationTimer?.cancel()
        speculationLoop?.cancel()
        gesture.reset()
        handsFreeFromUI = false
    }

    private func process(_ samples: [Float], seconds: Double, style: OutputStyle?, session: Int,
                         releasedAt: ContinuousClock.Instant) async
    {
        let language = settings.language
        guard let engine = engines.ready(settings.resolvedEngine) else {
            return show("Speech model isn't ready yet — try again shortly")
        }
        do {
            let asrStart = ContinuousClock.now
            let startDelay = (asrStart - releasedAt).ms
            let (raw, reused) = try await streaming.finish(samples, engine: engine)
            let asrMs = (ContinuousClock.now - asrStart).ms
            let afterASR = ContinuousClock.now
            // Voice commands are English phrases; in other languages everything you say is text.
            if language.usesEnglishRules {
                if commandMode { await Self.waitForControlRelease() } // a held ⌃ would turn ⌘W into ⌃⌘W
                if await runCommandChain(raw) { return }
                if await runMacCommand(raw) { return }
                if runAppCommand(raw) { return }
            }
            if selectionAtStart == nil { selectionAtStart = await Self.value(of: selectionTask, within: 100) ?? nil }
            if try await rewriteSelectionIfAsked(raw, selection: selectionAtStart, session: session) { return }
            if try await composeIfAsked(raw, session: session) { return }
            // Command mode, and no fixed phrase matched: let the tool-calling model work out what was meant.
            if commandMode, language.usesEnglishRules, await runTools(raw, session: session) { return }
            // Command mode never types: if nothing above recognised it, say so instead of pasting it somewhere.
            if commandMode {
                let said = TextCleaner.clean(raw)
                return show(said.isEmpty ? "Didn't catch a command" : "Not a command I know: “\(said.prefix(60))”")
            }
            // Smart cleanup (16 GB+): the local LLM polishes the dictation after the rules.
            // Otherwise the LLM only runs for Hinglish (multilingual builds).
            // Hinglish is written by its own model and cleaned by the Hinglish rules; the small local AIs handle it badly.
            let policy: DictationPipeline.LLMPolicy = smartCleanupReady && language == .english ? .polish : .off
            if policy != .off { phase = .refining }
            let commandsMs = (ContinuousClock.now - afterASR).ms
            let t0 = ContinuousClock.now
            let names = await Self.value(of: screenNames, within: 50) ?? [] // read while you spoke; never wait long
            let namesMs = (ContinuousClock.now - t0).ms
            let out = await pipeline.finish(raw: raw, asrMs: asrMs, language: language, style: style,
                                            contextTerms: names, tone: Tone.forApp(targetApp), llm: policy,
                                            polisher: polisher)
            // Cancelled, timed out, or superseded by a newer dictation: don't paste stale text.
            guard !Task.isCancelled, session == self.session else { return }
            if out.action == .undo {
                injector.undo()
                return (phase = .idle)
            }
            if case let .edit(edit) = out.action {
                await applyVoiceEdit(edit, style: style ?? .plain)
                return (phase = .idle)
            }
            guard !out.text.isEmpty else { return (phase = .idle) }

            // Habits learned from the user's edits in this app (e.g. no final full stop in WhatsApp).
            // Word swaps this person keeps making in this app ("going to" → "gonna"), learned from their edits.
            // One sentence goes in without a full stop; two or more keep theirs.
            let body = DictationFormatter.dropLoneFullStop(out.text)
            let swapped = settings.learnStyle
                ? StyleRewrites.apply(body, rules: targetApp.flatMap { StyleStore.shared.rewrites[$0] } ?? [])
                : body
            let text = settings.learnFromEdits
                ? settings.habits.adapt(swapped, app: targetApp) { [personal = settings.personalWords] word in
                    personal.contains(word) || !DictationPipeline.isKnownWord(word.lowercased())
                }
                : swapped
            let before = await Self.value(of: textBeforeCursor, within: 30) ?? nil
            let spaced = Self.spaced(text, after: before?.last)
            let t1 = ContinuousClock.now
            #if DEBUG
            if debugNoPaste { log.notice("no-paste result: \(spaced, privacy: .public)") } else {
                await injector.insert(spaced, restoreClipboard: settings.restoreClipboard)
            }
            #else
            await injector.insert(spaced, restoreClipboard: settings.restoreClipboard)
            #endif
            if out.action == .pressEnter { await injector.pressReturn() }
            let pasteMs = (ContinuousClock.now - t1).ms
            let totalMs = (ContinuousClock.now - releasedAt).ms
            phase = .idle // the text is in: the pill is done
            lastText = text
            settings.wordsDictated += text.split(whereSeparator: \.isWhitespace).count
            settings.secondsDictated += seconds
            lastTimings = String(format: "%.1fs audio · ", seconds) + out.summary
                + " · fn up → pasted \(totalMs) ms" + (reused ? " (ready early)" : "")
                + " [start \(startDelay) ms, commands \(commandsMs) ms, names wait \(namesMs) ms, paste \(pasteMs) ms]"
            log.info("\(self.lastTimings ?? "", privacy: .public)")
            // Bookkeeping after the pill is idle (reading the text box back can take a while in big documents).
            let app = targetApp
            let heard = heardWhileSpeaking
            DispatchQueue.main.async { [self] in
                if settings.learnFromEdits || settings.keepDictationLog, out.action != .pressEnter {
                    editWatcher.didInsert(text, app: app)
                }
                if settings.keepHistory { DictationHistory.shared.add(text, app: app) }
                if settings.keepDictationLog {
                    DictationLog.shared.add(.init(
                        app: app, language: language.rawValue, model: out.usedLLM ? settings.refinerModel.rawValue : nil,
                        heard: heard, transcript: raw, rules: out.rules ?? out.text, polished: out.usedLLM ? out.text : nil,
                        typed: text, screenNames: out.usedScreenTerms,
                        asrMs: out.asrMs, rulesMs: out.postMs, polishMs: out.refineMs))
                }
                learnFromScreen(seen: names, used: out.usedScreenTerms)
                noteFeatures(raw: raw, text: text)
                offerTip()
            }
        } catch {
            guard session == self.session else { return }
            show(error.localizedDescription)
        }
        watchdog?.cancel()
    }

    /// Applies what the user's edits taught us: new names go into the personal dictionary,
    /// habits are counted per app.
    private func learn(_ lessons: [EditLearner.Lesson], app: String) {
        guard settings.learnFromEdits else { return }
        var learned: [String] = []
        for case let .word(heard, meant) in lessons {
            // Only names and unusual words — not ordinary typo fixes like "there" → "their".
            let isName = meant.first?.isUppercase == true || !DictationPipeline.isKnownWord(meant.lowercased())
            guard isName, meant.count >= 2, heard != meant, !settings.personalWords.contains(meant),
                  !PersonalDictionary.isFamous(meant) else { continue }
            settings.personalWords.append(meant)
            learned.append(meant)
        }
        settings.habits.record(lessons, app: app)
        if !learned.isEmpty, phase == .idle || isMessage {
            show("Learned “\(learned.joined(separator: "”, “"))”")
        }
    }

    /// Controlling the Mac by voice (keys, Spotlight, Shortcuts, volume, windows, clicks, reminders, notes…).
    /// Returns true if the dictation was such a command.
    /// Up to a second for the Control key to come up after a fn + ⌃ command.
    private static func waitForControlRelease() async {
        for _ in 0 ..< 20 where CGEventSource.flagsState(.combinedSessionState).contains(.maskControl) {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Several commands in one breath ("close the tab and switch to Claude"): each runs in turn, waiting for an
    /// app switch to land before the next step so its keys reach the right app.
    private func runCommandChain(_ raw: String) async -> Bool {
        guard settings.appCommands else { return false }
        let targets = InstalledApps.shared.targets(custom: settings.customApps)
        let isApp: (String) -> Bool = { AppCommands.parse($0, targets: targets) != nil }
        guard let parts = CommandChain.parts(TextCleaner.clean(raw), isCommand: { MacCommands.parse($0) != nil || isApp($0) })
        else { return false }
        markUsed("chains")
        for (i, part) in parts.enumerated() {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let opensApp = MacCommands.parse(part) == nil && isApp(part)
            if !(await runMacCommand(part)) { _ = runAppCommand(part) }
            guard i < parts.count - 1 else { break }
            if opensApp {
                // Up to 2 s for the app to come forward, then a moment for it to take the keyboard.
                for _ in 0 ..< 20 where NSWorkspace.shared.frontmostApplication?.processIdentifier == front {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        show(CommandChain.summary(parts))
        return true
    }

    private func runMacCommand(_ raw: String) async -> Bool {
        guard settings.appCommands, let command = MacCommands.parse(TextCleaner.clean(raw)) else { return false }
        await perform(command)
        return true
    }

    private func perform(_ command: MacCommand) async {
        switch command {
        case .spotlight: markUsed("spotlight")
        case .keys: markUsed("keys")
        case .window: markUsed("windows")
        case .reminder, .event: markUsed("reminders")
        case .alarm, .cancelAlarms: markUsed("alarms")
        case .note: markUsed("notes")
        case .askHistory: markUsed("history")
        case .readAloud: markUsed("readAloud")
        case .transcribeFile: markUsed("transcribe")
        case .searchClassNotes, .openClassNotes: markUsed("classNotes")
        default: break
        }
        switch command {
        case let .spotlight(query):
            phase = .idle
            await MacActions.spotlight(query, injector: injector)
        case let .runShortcut(name):
            show(await MacActions.runShortcut(name) ?? "Ran “\(name)”")
        case let .keys(combo, name):
            if MacActions.press(combo) { show(name.prefix(1).uppercased() + name.dropFirst()) } else { show("Unknown key") }
        case let .volume(v): MacActions.setVolume(v); show("Volume \(v)%")
        case let .volumeStep(up): MacActions.stepVolume(up: up); show(up ? "Volume up" : "Volume down")
        case let .mute(on): MacActions.mute(on); show(on ? "Muted" : "Unmuted")
        case let .media(key): MacActions.media(key); show(key == .playPause ? "Play/Pause" : key == .next ? "Next" : "Previous")
        case let .darkMode(on): MacActions.darkMode(on); show(on ? "Dark mode" : "Light mode")
        case let .window(action):
            if !MacActions.window(action) { show("Couldn't move this window") } else { phase = .idle }
        case let .click(label):
            show(MacActions.click(label) ? "Clicked “\(label)”" : "Couldn't find “\(label)”")
        case let .alarm(label, date):
            show(Alarms.shared.add(label, at: date))
        case .cancelAlarms:
            let n = Alarms.shared.cancelAll()
            show(n == 0 ? "No alarms or timers set" : n == 1 ? "Cancelled 1 alarm" : "Cancelled \(n) alarms")
        case let .reminder(task, due):
            show(await Assistant.addReminder(task, due: due))
        case let .event(title, start, minutes):
            show(await Assistant.addEvent(title, start: start, minutes: minutes))
        case let .note(text):
            DictationHistory.notes.add(text, app: targetApp)
            show("Noted")
        case let .askHistory(query):
            HistoryQuery.shared.text = query
            HistoryQuery.shared.showNotes = false
            phase = .idle
            onOpenHistory?()
        case .readAloud:
            if let text = ScreenText.selectedText() { Assistant.read(text); show("Reading aloud") }
            else { show("Select some text first") }
        case .stopReading:
            Assistant.stopReading()
            phase = .idle
        case let .searchClassNotes(query):
            phase = .idle
            onOpenClassNotes?(query)
        case .openClassNotes:
            phase = .idle
            onOpenClassNotes?(nil)
        case .transcribeFile:
            phase = .idle
            transcribeFile()
        }
    }

    // MARK: - Tool-calling model

    private let toolCaller = ToolCaller()
    /// Evoo's fine-tuned tool-calling model (optional download). Without the file, command mode uses the rules only.
    static var toolsModel: URL { ModelDownloader.Tools.file }
    var toolsModelInstalled: Bool { ModelDownloader.Tools.isInstalled }
    @Published private(set) var toolsDownloadProgress: Double?

    func downloadToolsModel() {
        guard toolsDownloadProgress == nil, !toolsModelInstalled else { return }
        toolsDownloadProgress = 0
        Task {
            do {
                try await ModelDownloader.download(from: ModelDownloader.Tools.url, to: ModelDownloader.Tools.file,
                                                   sha256: ModelDownloader.Tools.sha256) { p in
                    Task { @MainActor in if self.toolsDownloadProgress != nil { self.toolsDownloadProgress = p } }
                }
                try? FileManager.default.removeItem(at: ModelDownloader.Tools.oldFile)
                toolsDownloadProgress = nil
            } catch {
                toolsDownloadProgress = nil
                show("Download failed: \(error.localizedDescription)")
            }
        }
    }

    func removeToolsModel() {
        toolCaller.unload()
        try? FileManager.default.removeItem(at: Self.toolsModel)
        objectWillChange.send()
    }

    /// Command mode, and the fixed phrases didn't match: the tool-calling model works out what was meant
    /// ("can you make it a bit louder and bring up my email") and Evoo carries out each step in turn.
    private func runTools(_ raw: String, session: Int) async -> Bool {
        let said = TextCleaner.clean(raw)
        guard settings.appCommands, toolsModelInstalled, !said.isEmpty, said.count <= 300 else { return false }
        phase = .refining
        let calls: [ToolCall]
        do {
            let started = ContinuousClock.now
            if !toolCaller.isLoaded { try await toolCaller.load(path: Self.toolsModel.path, prefix: ToolCall.prefix) }
            calls = ToolCall.parse(try await toolCaller.complete(said))
            log.notice("tools: \(calls.map(\.name).joined(separator: ", "), privacy: .public) in \((ContinuousClock.now - started).ms) ms")
        } catch {
            log.error("tools model failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        guard !Task.isCancelled, session == self.session else { return true }
        let targets = InstalledApps.shared.targets(custom: settings.customApps)
        let steps = ToolPlan.steps(calls, said: said, targets: targets)
        guard steps.contains(where: { $0 != .nothing }) else { return false }
        markUsed("tools")
        for (i, step) in steps.enumerated() {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard await run(step, session: session) else { return true } // it said why
            guard i < steps.count - 1 else { break }
            if case .app(.open) = step {
                // Up to 2 s for the app to come forward, so the next step's keys reach it.
                for _ in 0 ..< 20 where NSWorkspace.shared.frontmostApplication?.processIdentifier == front {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        if steps.count > 1 { show(calls.prefix(steps.count).map(ToolPlan.label).joined(separator: " → ")) }
        return true
    }

    /// Carries out one step. False when it couldn't (the pill says why) and the rest shouldn't run.
    private func run(_ step: ToolStep, session: Int) async -> Bool {
        switch step {
        case let .mac(command):
            await perform(command)
        case let .app(command):
            guard let message = InstalledApps.shared.run(command) else { show("Couldn't open that"); return false }
            show(message)
        case let .quitApp(name):
            let wanted = name.lowercased().filter { $0.isLetter || $0.isNumber }
            let app = NSWorkspace.shared.runningApplications.first {
                $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                    && ($0.localizedName ?? "").lowercased().filter { $0.isLetter || $0.isNumber } == wanted
            }
            guard let app else { show("\(name) isn't open"); return false }
            app.terminate() // a normal quit: the app still asks about unsaved work
            show("Quit \(app.localizedName ?? name)")
        case let .typeText(text):
            phase = .idle
            await injector.insert(Self.spaced(text), restoreClipboard: settings.restoreClipboard)
            lastText = text
        case let .brightness(up):
            MacActions.brightness(up: up)
            show(up ? "Brighter" : "Dimmer")
        case let .rewrite(instruction):
            guard smartCleanupReady else { show("Rewriting needs the AI polish model (Settings)"); return false }
            guard let selection = ScreenText.selectedText() else { show("Select some text first"); return false }
            phase = .refining
            let rewritten = try? await refiner.rewrite(selection, instruction: instruction)
            guard !Task.isCancelled, session == self.session else { return false }
            guard let rewritten else { show("Couldn't rewrite that — try again"); return false }
            await injector.insert(rewritten, restoreClipboard: settings.restoreClipboard)
            lastText = rewritten
            phase = .idle
        case let .reply(intent):
            guard smartCleanupReady else { show("Replies need the AI polish model (Settings)"); return false }
            phase = .refining
            let screen = await Task.detached { ScreenText.capture().joined(separator: "\n") }.value
            let reply = try? await refiner.reply(screen: screen, intent: intent)
            guard !Task.isCancelled, session == self.session else { return false }
            guard let reply else { show("Couldn't write that — try again"); return false }
            await injector.insert(Self.spaced(reply), restoreClipboard: settings.restoreClipboard)
            lastText = reply
            phase = .idle
        case let .translate(text, language):
            guard smartCleanupReady else { show("Translating needs the AI polish model (Settings)"); return false }
            phase = .refining
            let translated = try? await refiner.rewrite(text, instruction: "Translate to \(language)")
            guard !Task.isCancelled, session == self.session else { return false }
            guard let translated else { show("Couldn't translate that — try again"); return false }
            await injector.insert(Self.spaced(translated), restoreClipboard: settings.restoreClipboard)
            lastText = translated
            phase = .idle
        case .nothing:
            break
        case let .unknown(message):
            show(message)
            return false
        }
        return true
    }

    /// Screen words become permanent dictionary words when they fixed a dictation, or after they've shown up
    /// in several separate dictations (`ScreenLexicon.threshold`).
    private func learnFromScreen(seen: [String], used: [String]) {
        guard settings.learnFromScreen, !seen.isEmpty else { return }
        let promoted = settings.screenLexicon.observe(seen)
        let new = Array(Set(used + promoted)).filter { !settings.personalWords.contains($0) && Self.worthLearning($0) }
            .sorted()
        guard !new.isEmpty else { return }
        settings.personalWords += new
        settings.screenLearned += new
        if !used.isEmpty { show("Learned “\(used.joined(separator: "”, “"))” from your screen") }
    }

    /// Whether a word seen on screen should join the dictionary for good: a name ("Divya", "Kubernetes") or a
    /// brand-style word ("GitHub", "WhatsApp") — not code (`DictationPipeline`, `ASREngineID`), acronyms, cut-off
    /// fragments, or ordinary words the old word list doesn't know ("Download", "Sidebar", "workflow").
    static func worthLearning(_ word: String) -> Bool {
        guard word.count >= 4, word.count <= 16, word.allSatisfy(\.isLetter), let first = word.first, first.isUppercase
        else { return false }
        // "Divya", "Kubernetes" — or two real parts: "GitHub", "WhatsApp", "McKinsey" (not "MWtiand", "NzN").
        let twoParts = word.range(of: #"^[A-Z][a-z]+[A-Z][a-z]{2,}$"#, options: .regularExpression) != nil && word.count <= 10
        guard word.range(of: #"^[A-Z][a-z]+$"#, options: .regularExpression) != nil || twoParts,
              word.range(of: #"[aeiouy]"#, options: [.regularExpression, .caseInsensitive]) != nil, // "Mgmt"
              word.range(of: #"(.)\1\1"#, options: .regularExpression) == nil // "Missssyouuu", "Aawww"
        else { return false }
        // macOS's own (current) spelling dictionary: if it knows the word, it's not a name worth learning.
        let lower = word.lowercased()
        // The dictionary is for names personal to you — people, pets, places, your own terms. Names everyone
        // knows ("Google", "Kaggle", "Netflix") are already written correctly and don't belong in it.
        if PersonalDictionary.isFamous(lower) { return false }
        let known = NSSpellChecker.shared.checkSpelling(of: lower, startingAt: 0).location == NSNotFound
        return !known
    }

    /// Screen learning used to keep code identifiers and everyday words; drop those (never the user's own words).
    func cleanScreenLearned() {
        // "DeVeo" was a mishearing of "Divya" quoted on screen; learned, it would undo the fix it came from.
        let junk = Set(settings.screenLearned.filter { !Self.worthLearning($0) || $0 == "DeVeo" })
        guard !junk.isEmpty else { return }
        settings.screenLearned.removeAll { junk.contains($0) }
        settings.personalWords.removeAll { junk.contains($0) }
        applyVocabulary()
        log.notice("Removed \(junk.count) screen-learned words that weren't names")
    }

    /// Every few dictations, introduce one feature the user hasn't used yet (schedule in `Tips`).
    private func offerTip() {
        settings.dictationCount += 1
        guard settings.showTips else { return }
        var extra: [Tip] = []
        if SystemInfo.canRunSmartCleanup {
            extra.append(Tip(id: "rewrite", text: "Rewrite selected text (Smart cleanup)", example: "make this more formal"))
        }
        let skip = Set(settings.shownTips + settings.usedFeatures)
        guard let tip = Tips.next(afterUses: settings.dictationCount, lastTipAt: settings.lastTipAt, skip: skip,
                                  extra: extra)
        else { return }
        settings.shownTips.append(tip.id)
        settings.lastTipAt = settings.dictationCount
        Task {
            try? await Task.sleep(for: .milliseconds(700)) // after the text has landed
            PillModel.shared.present(tip)
        }
    }

    /// Remembers that a feature was used, so its tip is never shown.
    private func markUsed(_ feature: String) {
        if !settings.usedFeatures.contains(feature) { settings.usedFeatures.append(feature) }
    }

    /// Spots features in an ordinary dictation: a correction, a list, a voice shortcut, a taught name.
    private func noteFeatures(raw: String, text: String) {
        let said = TextCleaner.clean(raw)
        let words = { (s: String) in s.lowercased().split { !$0.isLetter && !$0.isNumber } }
        if CorrectionPrompt.hasCue(said), words(said) != words(text) { markUsed("corrections") }
        if text.contains("\n"), text.range(of: #"(?m)^(- |• |☐ |\d+\. )"#, options: .regularExpression) != nil {
            markUsed("lists")
        }
        if settings.snippets.contains(where: { !$0.trigger.isEmpty && said.localizedCaseInsensitiveContains($0.trigger) }) {
            markUsed("shortcuts")
        }
        if !settings.personalWords.isEmpty { markUsed("dictionary") }
    }

    // MARK: - Class notes

    /// The model class notes use: the best local one, on any Mac (quality over speed).
    static let notesModel = RefinerModel.qwen3_4b

    var notesModelInstalled: Bool { ModelDownloader.isInstalled(Self.notesModel) }

    func downloadNotesModel() {
        guard refinerDownloadProgress == nil else { return }
        refinerDownloadProgress = 0
        Task {
            do {
                try await ModelDownloader.download(Self.notesModel) { p in
                    Task { @MainActor in self.refinerDownloadProgress = p }
                }
            } catch {
                show("Download failed: \(error.localizedDescription)")
            }
            refinerDownloadProgress = nil
        }
    }

    /// The local notes AI (loads the notes model on first use), or nil if it isn't downloaded yet.
    func classAI() -> ClassAI? {
        guard notesModelInstalled else { return nil }
        let refiner = self.refiner
        let ready: () async -> Void = {
            if refiner.loadedModel != Self.notesModel { try? await refiner.load(Self.notesModel) }
        }
        return ClassAI(
            notes: { subject, topic, recent, transcript, marks, onText in
                await ready()
                return try? await refiner.classNotes(subject: subject, lastTopic: topic, recent: recent,
                                                     transcript: transcript, marks: marks,
                                                     onText: onText)
            },
            studyPack: { subject, notes in
                await ready()
                return try? await refiner.studyPack(subject: subject, notes: notes)
            },
            answer: { question, excerpts in
                await ready()
                return try? await refiner.answer(question: question, excerpts: excerpts)
            }
        )
    }

    /// A recorder wired to the speech engine and the local notes AI.
    func makeClassRecorder(session: ClassSession) -> ClassRecorder? {
        guard engines.ready(settings.resolvedEngine) != nil else {
            show("Speech model is still preparing — try again shortly")
            return nil
        }
        return ClassRecorder(session: session, transcribe: { [weak self] samples in
            guard let engine = await self?.engines.ready(.parakeet) else { return "" }
            return try await engine.transcribe(samples, language: .english)
        }, ai: classAI())
    }

    func transcribeFile() {
        FileTranscriber.pickAndTranscribe { [weak self] status in self?.show(status) }
    }

    /// "open Slack", "search Google for …": do it instead of typing. Returns true if it was a command.
    private func runAppCommand(_ raw: String) -> Bool {
        guard settings.appCommands else { return false }
        let targets = InstalledApps.shared.targets(custom: settings.customApps)
        guard let command = AppCommands.parse(TextCleaner.clean(raw), targets: targets) else { return false }
        if case .search = command { markUsed("search") } else { markUsed("commands") }
        if let message = InstalledApps.shared.run(command) { show(message) } else { show("Couldn't open that") }
        return true
    }

    /// 16 GB Macs: "reply saying …" writes a reply to what's on screen; "translate to X, …" translates what
    /// you say. Returns true if it handled the dictation.
    private func composeIfAsked(_ raw: String, session: Int) async throws -> Bool {
        guard smartCleanupReady else { return false }
        let said = TextCleaner.clean(raw)
        var output: String?
        if let intent = ReplyPrompt.replyIntent(said) {
            phase = .refining
            let screen = await Task.detached { ScreenText.capture().joined(separator: "\n") }.value
            output = try await refiner.reply(screen: screen, intent: intent)
        } else if let (language, text) = ReplyPrompt.translation(said) {
            phase = .refining
            output = try await refiner.rewrite(text, instruction: "Translate to \(language)")
        } else {
            return false
        }
        guard !Task.isCancelled, session == self.session else { return true }
        guard let output else {
            show("Couldn't write that — try again")
            return true
        }
        await injector.insert(Self.spaced(output), restoreClipboard: settings.restoreClipboard)
        lastText = output
        phase = .idle
        return true
    }

    /// Rewrite by voice: text was selected and the dictation is an instruction ("make this formal").
    /// Returns true if it handled the dictation.
    private func rewriteSelectionIfAsked(_ raw: String, selection: String?, session: Int) async throws -> Bool {
        let instruction = TextCleaner.clean(raw)
        guard let selection, smartCleanupReady, RewritePrompt.isInstruction(instruction) else { return false }
        markUsed("rewrite")
        phase = .refining
        guard let rewritten = try await refiner.rewrite(selection, instruction: instruction),
              !Task.isCancelled, session == self.session
        else {
            show("Couldn't rewrite that — try again")
            return true
        }
        await injector.insert(rewritten, restoreClipboard: settings.restoreClipboard) // replaces the selection
        lastText = rewritten
        phase = .idle
        return true
    }

    /// Adds a space when dictating right after existing text ("…5 PM." + "We need…"), like typing would.
    static func spaced(_ text: String) -> String { spaced(text, after: ScreenText.characterBeforeCursor()) }

    /// Waits for a background result, but no longer than `ms` (nil if it isn't ready).
    static func value<T: Sendable>(of task: Task<T, Never>?, within ms: Int) async -> T? {
        guard let task else { return nil }
        return await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let once = Once()
            Task { let v = await task.value; if once.claim() { cont.resume(returning: v) } }
            Task { try? await Task.sleep(for: .milliseconds(ms)); if once.claim() { cont.resume(returning: nil) } }
        }
    }

    static func spaced(_ text: String, after before: Character?) -> String {
        guard let before, !before.isWhitespace,
              let first = text.first, !",.;:!?)".contains(first), !text.hasPrefix("\n") else { return text }
        return " " + text
    }

    /// "replace Tuesday with Wednesday" etc.: rewrites the text Evoo last typed, in place.
    private func applyVoiceEdit(_ edit: VoiceEdit, style: OutputStyle) async {
        markUsed("editing")
        guard let last = lastText, let edited = edit.apply(to: last, style: style) else {
            return show(lastText == nil ? "Nothing to edit yet" : "Couldn't find that in your last dictation")
        }
        // Select exactly what Evoo typed, so pasting replaces only that; otherwise undo it and retype.
        var selected = false
        if let field = ScreenText.focusedField(), let value = ScreenText.value(of: field),
           let range = value.range(of: last, options: .backwards)
        {
            selected = ScreenText.select(NSRange(range, in: value), in: field)
        }
        if !selected {
            injector.undo()
            try? await Task.sleep(for: .milliseconds(80))
        }
        if edited.isEmpty {
            if selected { injector.deleteSelection() }
        } else {
            await injector.insert(edited, restoreClipboard: settings.restoreClipboard)
        }
        lastText = edited.isEmpty ? nil : edited
    }

    func repasteLast() {
        guard let lastText else { return }
        Task { await injector.insert(lastText, restoreClipboard: settings.restoreClipboard) }
    }

    #if DEBUG
    /// Debug builds: type `text` as if it had been dictated (for end-to-end tests of pasting and learning).
    /// Trigger: post the distributed notification "app.evoo.debug.dictate" with the text as its object.
    func debugDictate(_ text: String) {
        Task {
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            if await runMacCommand(text) { return }
            if runAppCommand(text) { return }
            let selection = smartCleanupReady ? ScreenText.selectedText() : nil
            if (try? await rewriteSelectionIfAsked(text, selection: selection, session: session)) == true { return }
            if (try? await composeIfAsked(text, session: session)) == true { return }
            // Same path as a real dictation after speech recognition: commands, edits, rules, formatting.
            let out = await pipeline.finish(raw: text, asrMs: 0, language: .english, style: OutputStyle.forApp(app),
                                            llm: smartCleanupReady ? .polish : .off)
            if case let .edit(edit) = out.action { return await applyVoiceEdit(edit, style: OutputStyle.forApp(app)) }
            await injector.insert(Self.spaced(out.text), restoreClipboard: settings.restoreClipboard)
            lastText = out.text
            editWatcher.didInsert(out.text, app: app)
        }
    }

    /// Lets `--snapshot-pill` render every state without a microphone.
    func debugSet(phase: Phase, levels: [Float]? = nil) {
        self.phase = phase
        if let levels { meter.levels = levels }
    }
    #endif

    // MARK: - Helpers

    private var isMessage: Bool {
        if case .message = phase { true } else { false }
    }

    private func show(_ message: String) {
        phase = .message(message)
        messageTimer?.cancel()
        messageTimer = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled, isMessage { phase = .idle }
        }
    }

    private func push(level: Float) {
        guard phase == .recording else { return }
        meter.push(level)
    }

    /// Loaded once — loading a sound on the fn press delays the pill.
    private lazy var sounds: [String: NSSound] = {
        var all: [String: NSSound] = [:]
        all["Pop"] = NSSound(named: NSSound.Name("Pop"))
        all["start"] = Bundle.main.url(forResource: "start", withExtension: "wav")
            .flatMap { NSSound(contentsOf: $0, byReference: true) } ?? NSSound(named: NSSound.Name("Tink"))
        return all
    }()

    /// The start tick (Resources/start.wav, 45 ms).
    private func playStartSound() { play("start") }

    private func play(_ name: String) {
        guard settings.playSounds, let sound = sounds[name] else { return }
        // Playing blocked for 65–100 ms at release (measured); off the main thread, the pill doesn't wait.
        soundQueue.async {
            sound.stop()
            sound.play()
        }
    }

    private let soundQueue = DispatchQueue(label: "app.evoo.sounds", qos: .userInteractive)

    /// Makes the first fn press as quick as the rest.
    func warmUp() {
        recorder.warmUp()
        _ = sounds
        updateMicStandby()
    }

    /// Keeps the mic running between dictations when the user chose that (instant start, plus the 0.3 s before
    /// fn). macOS shows its orange microphone dot while it's on.
    func updateMicStandby(retry: Bool = true) {
        permissions.refresh()
        let want = settings.keepMicReady && permissions.granted[.microphone] == true
        let device = settings.microphoneUID
        micQueue.async { [recorder, log] in
            guard want else { return recorder.stopStandby() }
            do {
                if recorder.inStandby, !recorder.isStandbyLive { recorder.restartStandby(deviceUID: device) }
                else { try recorder.startStandby(deviceUID: device) }
                log.notice("mic: ready (standby \(recorder.inStandby ? "on" : "off", privacy: .public))")
            } catch {
                log.error("mic: standby failed: \(error.localizedDescription, privacy: .public)")
                // Often the device is still settling after a change or wake: try once more.
                if retry {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.updateMicStandby(retry: false) }
                }
            }
        }
    }

    /// After each dictation: if the mic should be ready but isn't (macOS reset it), start it again.
    private func rearmMicIfNeeded() {
        guard settings.keepMicReady else { return }
        micQueue.async { [recorder] in
            guard !recorder.isStandbyLive else { return }
            DispatchQueue.main.async { [weak self] in self?.updateMicStandby() }
        }
    }
}

/// The waveform's levels: at most ~30 updates a second (the mic delivers ~47), each redrawing only the waveform.
@MainActor
final class LevelMeterModel: ObservableObject {
    @Published var levels: [Float] = Array(repeating: 0, count: 18)
    private var lastPush = ContinuousClock.now
    private var peak: Float = 0

    func push(_ level: Float) {
        peak = max(peak, level)
        let now = ContinuousClock.now
        guard now - lastPush >= .milliseconds(33) else { return }
        lastPush = now
        var next = levels
        next.removeFirst()
        next.append(peak)
        levels = next
        peak = 0
    }

    func reset() { levels = levels.map { _ in 0 } }
}

/// Lets exactly one of two racing callbacks resume a continuation.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

private extension Duration {
    var ms: Int { Int(components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000) }
}

/// The line above the pill while recording: the last words heard so far, and a "Command" badge for fn + ⌃.
/// Its own model, so updating it doesn't redraw the pill.
@MainActor
final class LivePreviewModel: ObservableObject {
    @Published private(set) var text = ""
    @Published var command = false
    static let maxCharacters = 44

    /// Shows the tail of what's been heard (the pill has room for about eight words).
    func show(_ transcript: String) {
        var tail: [Substring] = []
        var length = 0
        let words = transcript.split(separator: " ")
        for word in words.reversed() {
            guard length + word.count + 1 <= Self.maxCharacters || tail.isEmpty else { break }
            tail.insert(word, at: 0)
            length += word.count + 1
        }
        let shown = (tail.count < words.count ? "… " : "") + tail.joined(separator: " ")
        if shown != text { text = shown }
    }

    func reset(keepCommand: Bool = false) {
        if !text.isEmpty { text = "" }
        if !keepCommand, command { command = false }
    }
}
