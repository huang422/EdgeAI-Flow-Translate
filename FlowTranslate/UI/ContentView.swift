import SwiftUI
import FlowTranslateCore

/// Main control panel (redesign §3): a title bar with a live status pill, two
/// source toggle cards with volume meters, a single Start/Stop action, a language
/// chip, and a transcript that shares the overlay's visual language.
struct ContentView: View {
    /// Injected app-level view model (a single instance for the whole app), so
    /// closing and reopening the window never spawns a second overlay / hotkey set.
    @ObservedObject var vm: CaptureViewModel
    @State private var showSettings = false
    @State private var showHistory = false
    @State private var isUserScrolling = false
    @State private var settingsSize = CGSize(width: 560, height: 660)
    @State private var controlsHeight: CGFloat = 200
    @State private var detailsHeight: CGFloat = 36
    @State private var tab: MainTab = AppEnvironment.isUIFixture && AppEnvironment.fixtureScenario == "prompt-result" ? .prompt : .captions

    private static let bottomAnchor = "TRANSCRIPT_BOTTOM"

    /// The two panes of the window. Kept as a picker under the shared title bar
    /// rather than a `TabView` so the title bar, the hidden translation host and
    /// the window accessor stay mounted across a switch — tearing down the Apple
    /// Translation session on every tab change would be a real regression.
    enum MainTab: String, CaseIterable, Identifiable {
        case captions, prompt
        var id: String { rawValue }

        var chinese: String {
            switch self {
            case .captions: return "即時字幕"
            case .prompt: return "提示詞編譯"
            }
        }

        var english: String {
            switch self {
            case .captions: return "Live captions"
            case .prompt: return "Prompt composer"
            }
        }

        var icon: String {
            switch self {
            case .captions: return "captions.bubble.fill"
            case .prompt: return "wand.and.stars"
            }
        }

        /// One accent each, so the two modes are distinguishable by colour and
        /// not only by which outline is lit.
        var tint: Color {
            switch self {
            case .captions: return CaptionTheme.Palette.accentSystem
            case .prompt: return CaptionTheme.Palette.privacy
            }
        }

        var hint: String {
            switch self {
            case .captions: return "會議與影片的即時雙語字幕 Live captions for meetings and videos"
            case .prompt: return "把口述或打字的需求編譯成給編碼代理的提示詞 Turns a request into a prompt for a coding agent"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            titleBar
            // Always shown. Both panes are primary features, and a picker that
            // can vanish is a picker that can strand you on the pane it was the
            // only way out of.
            tabPicker
            switch tab {
            case .captions: captionsPane
            case .prompt: PromptComposerView(vm: vm, composer: vm.composer)
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 520)
        .background(CaptionTheme.Palette.canvas)
        .preferredColorScheme(.dark)
        // Entering the tab starts the model download, the way pressing Start
        // does for a meeting. Without it the first compile silently blocks on
        // 2.3 GB with the UI showing only "compiling".
        .onChange(of: tab) { _, current in
            if current == .prompt {
                vm.prepareForPromptWork()
            } else {
                vm.prepareForCaptions(refresh: true)
            }
        }
        .onChange(of: vm.audioSourcesLocked) { _, locked in
            if !locked && tab == .captions { vm.prepareForCaptions(refresh: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppEnvironment.fixtureNotification)) { event in
            guard AppEnvironment.isUIFixture, let scenario = event.object as? String else { return }
            switch scenario {
            case "caption-replay":
                tab = .captions
                vm.replayCaptionUIFixture()
            case "prompt-result":
                tab = .prompt
                vm.composer.prepareUIFixture()
            case "summary":
                tab = .captions
                vm.summaryText = String(repeating: "會議摘要 Meeting summary — decisions and follow-up actions.\n", count: 20)
            case "model-prompt": vm.offerModelDownload()
            default:
                tab = .captions
                vm.summaryText = ""
            }
        }
        // Hidden host for Apple's on-device translation session.
        .background {
            if !AppEnvironment.isUIFixture { TranslationHostView(service: vm.translation) }
        }
        // Bind the main window so closing it stops the meeting + hides the overlay.
        .background(WindowAccessor { vm.bindMainWindow($0) })
        .sheet(isPresented: $showSettings) {
            SettingsView(
                settings: $vm.settings, vm: vm,
                initialPane: tab == .prompt ? .prompt : .captions,
                presentationSize: settingsSize
            )
        }
        .sheet(isPresented: $showHistory) {
            if let history = vm.history { MeetingHistoryView(vm: vm, history: history) }
        }
        .task {
            if AppEnvironment.isUIFixture {
                if AppEnvironment.fixtureScenario == "model-prompt" { vm.offerModelDownload() }
                if AppEnvironment.fixtureScenario == "prompt-result" { vm.composer.prepareUIFixture() }
                if AppEnvironment.fixtureScenario == "caption-replay" { vm.replayCaptionUIFixture() }
                return
            }
            // Ask the Speech framework whether the built-in recognizer exists on
            // this machine before anything reads the answer. Until it has run,
            // `builtInAvailable` is false — which is the safe default: starting a
            // dictation on Nemotron and finding the built-in engine was available
            // costs nothing, while the reverse fails mid-session.
            await DictationEngineFactory.refreshAvailability()
            vm.preflightModels()
            await vm.reportInterruptedMeeting()
        }
        .alert("下載模型？ Download models?", isPresented: $vm.showModelDownloadPrompt) {
            Button("下載 Download") { Task { if !AppEnvironment.isUIFixture { await vm.downloadAllModels() } } }
            Button("稍後 Later", role: .cancel) {}
        } message: {
            Text("""
            只需下載一次，之後離線也能使用。建議使用 Wi-Fi。
            Needed once, then the app works offline. Wi-Fi is recommended.

            \(vm.modelDownloadList)
            """)
        }
    }

    // MARK: - Panes

    /// The app's two modes, as two cards rather than a segmented control.
    ///
    /// A segmented picker reads as a setting for whatever is below it, not as
    /// the top-level navigation between two different features — and the two
    /// labels disagreed with each other, one bilingual and one not. Each card
    /// carries its own accent colour so which mode you are in is legible at a
    /// glance rather than from a one-pixel selection outline.
    private var tabPicker: some View {
        HStack(spacing: 10) {
            ForEach(MainTab.allCases) { item in
                tabCard(item)
            }
            Spacer()
        }
    }

    private func tabCard(_ item: MainTab) -> some View {
        let selected = tab == item
        return Button {
            tab = item
        } label: {
            HStack(spacing: 8) {
                Image(systemName: item.icon)
                    .font(.system(size: 14, weight: .semibold))
                VStack(alignment: .leading, spacing: 0) {
                    Text(item.english).font(.system(size: 13, weight: .semibold))
                    Text(item.chinese).font(.system(size: 10))
                        .foregroundStyle(selected ? item.tint.opacity(0.9)
                                                  : CaptionTheme.Palette.inkTertiary)
                }
            }
            .foregroundStyle(selected ? item.tint : CaptionTheme.Palette.inkSecondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minWidth: 150, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? item.tint.opacity(0.16) : CaptionTheme.Palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(selected ? item.tint.opacity(0.55) : .clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
        .help(item.hint)
    }

    /// The transcript must receive a finite viewport. Enclosing its ScrollView
    /// in another vertical ScrollView expands it to the whole transcript and
    /// makes scrollTo move an offscreen inner viewport instead of the visible one.
    private var captionsPane: some View {
        GeometryReader { geometry in
            let desiredControls = min(controlsHeight, geometry.size.height * 0.42)
            // The summary owns its 150pt text viewport. It must not sit inside
            // another capped ScrollView, which clipped the card to the footer.
            let summary = vm.summaryText.isEmpty ? 0.0 : 194.0
            let spacing = vm.summaryText.isEmpty ? 24.0 : 36.0
            let details = min(max(36, detailsHeight), max(36, geometry.size.height * 0.14))
            let transcriptMinimum = vm.summaryText.isEmpty ? min(160, geometry.size.height * 0.4) : 64.0
            let remaining = max(0, geometry.size.height - summary - details - transcriptMinimum - spacing)
            // A short screen may scroll the controls, but must retain a full
            // button row and a full status/permission row beside the summary.
            let controls = min(desiredControls, max(44, remaining))
            VStack(alignment: .leading, spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        sourcesSection
                        actionRow
                        languageChip
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: CaptionControlsHeight.self, value: g.size.height)
                    })
                }
                .frame(height: controls)
                transcriptArea
                    .frame(height: max(1, geometry.size.height - controls - details - summary - spacing))
                if !vm.summaryText.isEmpty {
                    summaryArea
                        .frame(height: summary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        footer
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: CaptionDetailsHeight.self, value: g.size.height)
                    })
                }
                .frame(height: details)
            }
            .onPreferenceChange(CaptionControlsHeight.self) { controlsHeight = $0 }
            .onPreferenceChange(CaptionDetailsHeight.self) { detailsHeight = $0 }
        }
    }

    // MARK: - Title bar

    private var titleBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                brand
                subtitle
                Spacer()
                titleActions
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack { brand; Spacer(); titleActions }
                subtitle
            }
        }
    }

    private var brand: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(LinearGradient(colors: [CaptionTheme.Palette.accentSystem, CaptionTheme.Palette.privacy],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 24, height: 24)
                .overlay(Circle().fill(.white).frame(width: 9, height: 9))
            Text("Flow Translate").font(.system(size: 17, weight: .bold))
        }
        .fixedSize()
    }

    private var subtitle: some View {
        Text("即時雙語字幕 Bilingual captions").font(.caption)
            .foregroundStyle(CaptionTheme.Palette.inkTertiary)
    }

    private var titleActions: some View {
        HStack(spacing: 10) {
            statusPill
            Button {
                settingsSize = vm.settingsPresentationSize
                showSettings = true
            } label: {
                Label("設定", systemImage: "gearshape")
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(",", modifiers: .command)
            .help("設定 Settings")
        }
        .fixedSize()
    }

    @ViewBuilder
    private var statusPill: some View {
        if AppEnvironment.isUIFixture {
            pill("隔離測試 QA", color: .orange)
        } else if vm.isSummarizing {
            pill("整理摘要中… Summarizing", color: CaptionTheme.Palette.pin, spinner: true)
        } else if vm.isStopping {
            pill("結束中 Stopping", color: CaptionTheme.Palette.accentSystem, spinner: true)
        } else if vm.hasNoSource {
            pill("沒有音訊來源 No source", color: .orange)
        } else {
            switch vm.asrState {
            case .listening:
                pill("聆聽中 Listening", color: CaptionTheme.Palette.mic, breathing: true).help(vm.modelStageNote)
            case .warming:
                if vm.captionModelLoadFailed {
                    pill("模型載入失敗 Model load failed", color: .orange)
                } else {
                    pill("模型載入中 Loading model", color: CaptionTheme.Palette.accentSystem, spinner: true)
                        .help(vm.modelStageNote)
                }
            case .loading:   pill("準備中 Preparing", color: CaptionTheme.Palette.accentSystem, spinner: true)
            case .idle:
                if vm.captionPrewarmInProgress {
                    pill("預熱語音模型 Warming up", color: CaptionTheme.Palette.accentSystem, spinner: true)
                        .help(vm.modelStageNote)
                } else {
                    pill("待命 Idle", color: CaptionTheme.Palette.inkTertiary)
                }
            }
        }
    }

    private func pill(_ text: String, color: Color, breathing: Bool = false, spinner: Bool = false) -> some View {
        HStack(spacing: 6) {
            if spinner {
                ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 8, height: 8)
            } else if breathing {
                BreathingDot(color: color, size: 6).frame(width: 6, height: 6)
            } else {
                Circle().fill(color).frame(width: 6, height: 6)
            }
            Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(color)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
        .overlay(Capsule().stroke(color.opacity(0.3), lineWidth: 1))
    }

    // MARK: - Sources

    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionLabel("音訊來源 SOURCES")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { sourceCards }
                VStack(spacing: 10) { sourceCards }
            }
            .disabled(!vm.canToggleSources || AppEnvironment.isUIFixture)

        }
    }

    @ViewBuilder private var sourceCards: some View {
                SourceCard(title: "🎤 麥克風 Mic", color: CaptionTheme.Palette.mic,
                           on: vm.settings.captureMicrophone,
                           closedNote: vm.micEnabled ? nil : vm.closedSourceNote,
                           levels: vm.levels, level: \.mic) {
                    Task { if !AppEnvironment.isUIFixture { await vm.toggleSource(.microphone) } }
                }
                SourceCard(title: "🔊 系統聲 System", color: CaptionTheme.Palette.accentSystem,
                           on: vm.settings.captureSystemAudio,
                           closedNote: vm.systemEnabled ? nil : vm.closedSourceNote,
                           levels: vm.levels, level: \.system) {
                    Task { if !AppEnvironment.isUIFixture { await vm.toggleSource(.system) } }
                }
    }

    // MARK: - Action row

    private var actionRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { primaryActions; Spacer(); secondaryActions }
            VStack(alignment: .leading, spacing: 10) { primaryActions; secondaryActions }
        }
    }

    private var primaryActions: some View {
        HStack(spacing: 12) {
            mainButton
            HotkeyToggle(title: "浮動字幕 Overlay", keys: "⌃⌥C", isOn: $vm.overlayOn,
                         help: "在所有 App 上方顯示字幕，隨時按 ⌃⌥C 開關 Captions above every app, ⌃⌥C any time")
        }
    }

    private var secondaryActions: some View {
        HStack(spacing: 12) {
            Button { Task { await vm.generateSummary() } } label: {
                Label("摘要 Summary", systemImage: "doc.text.magnifyingglass").font(.system(size: 12.5))
            }
            .buttonStyle(.bordered)
            .disabled(!vm.canSummarize)
            .help("會議結束後才能產生摘要 Summarize after the meeting ends")
            Button { vm.exportTranscript() } label: {
                Label("匯出 Export", systemImage: "square.and.arrow.down").font(.system(size: 12.5))
            }
            .buttonStyle(.bordered)
            .disabled(vm.lines.isEmpty)
            Button { showHistory = true } label: {
                Label("紀錄 History", systemImage: "clock.arrow.circlepath").font(.system(size: 12.5))
            }
            .buttonStyle(.bordered)
            .disabled(vm.history == nil)
            .help("開啟、匯出或刪除過去的會議 Past meetings")
        }
    }

    @ViewBuilder
    private var mainButton: some View {
        switch vm.asrState {
        case .idle:
            Button { Task { await vm.startRecognition() } } label: {
                Label("開始 Start", systemImage: "play.fill").fontWeight(.semibold).frame(minWidth: 96)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).tint(CaptionTheme.Palette.accentSystem)
            // Never start a meeting while a summary is generating (its model
            // unload would race the new meeting's translations) or during the
            // launch-time bulk download (duplicate ASR download).
            .disabled(vm.isSummarizing || vm.isDownloadingModels || AppEnvironment.isUIFixture)
            .help(vm.isSummarizing ? "摘要產生中，完成後才能開始 Summary in progress"
                  : vm.isDownloadingModels ? "模型下載中 Models downloading" : "")
        case .loading:
            Button { Task { await vm.endMeeting() } } label: {
                HStack(spacing: 7) { ProgressView().controlSize(.small); Text("取消準備 Cancel") }.frame(minWidth: 96)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
        case .warming, .listening:
            // Warming counts as an active meeting (audio already buffers), so the
            // user can stop it the same way.
            Button { Task { await vm.endMeeting() } } label: {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 2).fill(.white).frame(width: 9, height: 9)
                    Text("結束 Stop").fontWeight(.semibold)
                }.frame(minWidth: 96)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).tint(CaptionTheme.Palette.stopRec)
            .disabled(vm.isStopping)
            // Beside Stop and not in its place, or a double click on Stop would press it.
            if vm.isCatchingUp {
                Button("放棄 Discard") { vm.discardUntranscribed() }
                    .buttonStyle(.bordered).controlSize(.large)
                    .help("立刻結束，剛才說的話不會辨識 End now, without transcribing what was said")
            }
        }
    }

    // MARK: - Language chip

    private var languageChip: some View {
        Button {
            settingsSize = vm.settingsPresentationSize
            showSettings = true
        } label: {
            HStack(spacing: 8) {
                Text(vm.settings.scenario == .video ? "🎬 影片 Video" : "👥 會議 Meeting")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(CaptionTheme.Palette.inkPrimary)
                Rectangle().fill(.white.opacity(0.12)).frame(width: 1, height: 12)
                Text("翻譯 Translate").font(.system(size: 12)).foregroundStyle(CaptionTheme.Palette.inkSecondary)
                Text(vm.settings.firstLanguage == "auto" ? "自動 Auto" : vm.settings.firstLanguage)
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(CaptionTheme.Palette.inkPrimary)
                Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(CaptionTheme.Palette.inkTertiary)
                Text(vm.settings.secondCaptionEnabled ? vm.settings.secondLanguage.displayName : "關閉 Off")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(CaptionTheme.Palette.inkPrimary)
                Spacer()
                Text("變更 Change").font(.system(size: 11)).foregroundStyle(Color(hex: 0x7FB5FF))
            }
            .padding(.horizontal, 13).padding(.vertical, 9)
            .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(0.07), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Transcript

    /// Live transcript sharing the overlay visual: source dot + English (primary) +
    /// timestamp + translation (secondary). Shows guidance when idle.
    ///
    /// Nothing here animates: with thousands of rows, one animated insertion costs
    /// about 200 ms of main-thread time.
    private var transcriptArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 13) {
                    if vm.lines.isEmpty && vm.interimText.isEmpty {
                        idleGuidance
                    }
                    if vm.follow.trimmedCount > 0 {
                        Text("較早的 \(vm.follow.trimmedCount) 句在「紀錄」與匯出中 Earlier lines are in History and exports")
                            .font(.caption).foregroundStyle(CaptionTheme.Palette.inkTertiary)
                    }
                    ForEach(vm.lines) { line in
                        TranscriptRow(line: line,
                                      showSpeakerSlot: vm.settings.diarizationEnabled)
                            .id(line.id)
                    }
                    if !vm.interimText.isEmpty {
                        InterimRow(text: vm.interimText, chinese: vm.interimChinese,
                                   source: vm.currentInterimSourceForUI,
                                   showSpeakerSlot: vm.settings.diarizationEnabled)
                    }
                    Color.clear.frame(height: 1).id(Self.bottomAnchor)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            // A view replaced in mid-scroll never reports the end of that scroll.
            .onAppear { isUserScrolling = false }
            // Another meeting starts from its own top, not from the last scroll position.
            .id(vm.openMeetingID)
            .onScrollPhaseChange { _, phase, context in
                // The last movement can arrive together with the phase that ends it.
                if isUserScrolling { vm.transcriptScrolled(distanceToEnd: Self.distanceToEnd(context.geometry)) }
                isUserScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
            }
            .onScrollGeometryChange(for: Double.self, of: Self.distanceToEnd) { _, distance in
                if isUserScrolling { vm.transcriptScrolled(distanceToEnd: distance) }
            }
            // A window resize wraps the rows again, which changes both sizes.
            .onScrollGeometryChange(for: [CGSize].self, of: { [$0.containerSize, $0.contentSize] }) { _, _ in
                scrollToEnd(proxy)
            }
            .overlay(alignment: .bottomTrailing) { latestButton(proxy) }
            .frame(maxHeight: .infinity)
            .background(Color(hex: 0x161618), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.05), lineWidth: 1))
            .onChange(of: vm.lines) { _, _ in scrollToEnd(proxy) }
            .onChange(of: vm.interimText) { _, _ in scrollToEnd(proxy) }
            .onChange(of: vm.interimChinese) { _, _ in scrollToEnd(proxy) }
        }
    }

    private static func distanceToEnd(_ geometry: ScrollGeometry) -> Double {
        geometry.contentSize.height - geometry.containerSize.height - geometry.contentOffset.y
    }

    /// Never during the reader's own scrolling: that would end the gesture's
    /// phase, and the rest of the movement would no longer count as theirs.
    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        guard vm.follow.isFollowing, !isUserScrolling else { return }
        proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
    }

    @ViewBuilder
    private func latestButton(_ proxy: ScrollViewProxy) -> some View {
        if !vm.follow.isFollowing, vm.asrState.isMeetingActive {
            Button {
                vm.followLatest()
                proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
            } label: {
                Text("↓ 回到最新 Latest" + (vm.follow.unseenCount > 0 ? "（+\(vm.follow.unseenCount)）" : ""))
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(CaptionTheme.Palette.accentSystem)
            .padding(12)
        }
    }

    private var idleGuidance: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("開始即時字幕 Get started").font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(CaptionTheme.Palette.inkSecondary)
            guidanceStep("1", "選擇音訊來源：麥克風或系統聲 Pick a source: Mic or System")
            guidanceStep("2", "按「開始」 Press Start")
            guidanceStep("3", "按 ⌃⌥C 顯示浮動字幕 Press ⌃⌥C for the floating captions")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }

    private func guidanceStep(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(n).font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(CaptionTheme.Palette.accentSystem)
                .frame(width: 18, height: 18)
                .background(CaptionTheme.Palette.accentSystem.opacity(0.14), in: Circle())
            Text(text).font(.system(size: 12.5)).foregroundStyle(CaptionTheme.Palette.inkTertiary)
        }
    }

    // MARK: - Summary

    private var summaryArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("摘要 SUMMARY")
            ScrollView {
                Text(vm.summaryText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(CaptionTheme.Palette.inkPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(height: 150)
        }
        .padding(12)
        .background(CaptionTheme.Palette.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.06), lineWidth: 1))
    }

    // MARK: - Footer

    @ViewBuilder
    private var footer: some View {
        if !vm.translationStatus.isEmpty {
            Text(vm.translationStatus.text).font(.caption).foregroundStyle(vm.translationStatus.color)
        }
        if !vm.modelStatus.isEmpty {
            Text(vm.modelStatus.text).font(.caption).foregroundStyle(vm.modelStatus.color)
        }
        // The message and, when a permission is what stopped it, the one control
        // that can change the answer. Nothing here opens System Settings on its
        // own — see `PermissionPane`.
        HStack(spacing: 8) {
            Text(vm.statusMessage.text).font(.callout).foregroundStyle(vm.statusMessage.color)
                .fixedSize(horizontal: false, vertical: true)
            if let pane = vm.statusAction {
                Button(PermissionPane.buttonTitle) { pane.open() }
                    .font(.caption)
                    .controlSize(.small)
                // Screen Recording only takes effect in a new process.
                if pane == .screenRecording {
                    Button("重新啟動 Relaunch") { Permissions.relaunchApp() }
                        .font(.caption)
                        .controlSize(.small)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold))
            .tracking(0.5)
            .foregroundStyle(CaptionTheme.Palette.inkTertiary)
    }
}

private struct CaptionControlsHeight: PreferenceKey {
    static var defaultValue: CGFloat = 200
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct CaptionDetailsHeight: PreferenceKey {
    static var defaultValue: CGFloat = 36
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

// MARK: - Source card

private struct SourceCard: View {
    let title: String
    let color: Color
    /// What the user picked. The device itself may still be closed.
    let on: Bool
    /// Shown in place of the meter while a picked source is not open.
    let closedNote: String?
    /// Observed here rather than read from the parent, so a level change repaints
    /// this card alone instead of everything that observes the view model.
    @ObservedObject var levels: LevelMeters
    let level: KeyPath<LevelMeters, Float>
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                HStack(spacing: 7) {
                    Circle().fill(on ? color : CaptionTheme.Palette.inkTertiary).frame(width: 7, height: 7)
                    Text(title).font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(on ? CaptionTheme.Palette.inkPrimary : CaptionTheme.Palette.inkSecondary)
                        .fixedSize()
                }
                Spacer()
                Toggle("", isOn: Binding(get: { on }, set: { _ in action() }))
                    .labelsHidden().toggleStyle(.switch).tint(color)
            }
            if on, let closedNote {
                Text(closedNote).font(.system(size: 11)).foregroundStyle(CaptionTheme.Palette.inkSecondary)
                    .lineLimit(1).minimumScaleFactor(0.7).frame(height: 16)
            } else {
                VolumeMeter(level: levels[keyPath: level], color: color, active: on)
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 12)
        .background((on ? color.opacity(0.08) : Color.white.opacity(0.03)),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(on ? color.opacity(0.3) : .white.opacity(0.06), lineWidth: 1))
    }
}

/// 7-segment live volume meter, lit proportionally to the (perceptually scaled) level.
private struct VolumeMeter: View {
    let level: Float
    let color: Color
    let active: Bool
    private let bars = 7

    var body: some View {
        let normalized = active ? min(max(Double(level).squareRoot() * 1.8, 0), 1) : 0
        let lit = Int((normalized * Double(bars)).rounded())
        HStack(alignment: .bottom, spacing: 2.5) {
            ForEach(0..<bars, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2)
                    .fill(i < lit ? color : color.opacity(0.22))
                    .frame(height: 16 * heightFraction(i))
            }
        }
        .frame(height: 16, alignment: .bottom)
        .animation(.easeOut(duration: 0.12), value: lit)
    }

    private func heightFraction(_ i: Int) -> CGFloat {
        // A gentle wave so the meter reads as audio even at a glance.
        let pattern: [CGFloat] = [0.55, 0.9, 1.0, 0.7, 0.5, 0.35, 0.25]
        return pattern[i % pattern.count]
    }
}

// MARK: - Transcript rows

/// Leading geometry shared by every transcript row, so a finalized line, the
/// in-progress line and their translations all start at the same x — with or
/// without the speaker column.
private enum TranscriptRowLayout {
    static let dotSize: CGFloat = 6
    static let gap: CGFloat = 7
    @MainActor static var speakerWidth: CGFloat { CaptionTheme.speakerSlotWidth }

    /// Where the caption text — and therefore its wrapped lines and translation
    /// — begins.
    @MainActor static func textIndent(speakerSlot: Bool) -> CGFloat {
        speakerSlot ? dotSize + gap + speakerWidth + gap : dotSize + gap
    }
}

private struct TranscriptRow: View {
    let line: CaptionLine
    /// Mirrors the diarization setting so the speaker column is reserved for
    /// every row, not just the ones that happen to carry a label.
    var showSpeakerSlot = false

    /// Reserve the speaker column when diarization is on — or whenever a label
    /// exists, so one can never be dropped because the setting is stale.
    private var reservesSpeakerSlot: Bool { showSpeakerSlot || line.speakerLabel != nil }

    /// Dot and speaker beside a column holding both caption lines — the same
    /// shape as the floating band, and for the same reason: a two-line speaker
    /// inside the first row pushes the translation down and opens a gap between
    /// the two captions.
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: TranscriptRowLayout.gap) {
            Circle().fill(CaptionTheme.Palette.sourceDot(line.source))
                .frame(width: TranscriptRowLayout.dotSize, height: TranscriptRowLayout.dotSize)
                .alignmentGuide(.firstTextBaseline) { d in d[.bottom] + 1 }
            Group {
                if reservesSpeakerSlot {
                    // The name arrives after the text, which must not move then.
                    CaptionSpeakerLabel(name: line.speakerLabel ?? "", reservesSpace: true)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: TranscriptRowLayout.gap) {
                    Text(line.english)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(CaptionTheme.Palette.inkPrimary)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Text(Self.clock(line.timestamp))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(CaptionTheme.Palette.inkTertiary)
                }
                if let zh = line.chinese, !zh.isEmpty {
                    Text(zh)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(hex: 0x9DA3AE))
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Shared cached formatter — building a DateFormatter is expensive and this
    /// runs for every visible transcript row on every re-render.
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func clock(_ d: Date) -> String {
        clockFormatter.string(from: d)
    }
}

private struct InterimRow: View {
    let text: String
    let chinese: String
    let source: AudioSourceType
    /// Reserve the same speaker column as the finalized rows even though an
    /// in-progress line never has a label yet — otherwise the live line sits a
    /// whole column to the left of everything above it.
    var showSpeakerSlot = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: TranscriptRowLayout.gap) {
                Circle().fill(CaptionTheme.Palette.sourceDot(source))
                    .frame(width: TranscriptRowLayout.dotSize, height: TranscriptRowLayout.dotSize)
                    .alignmentGuide(.firstTextBaseline) { d in d[.bottom] + 1 }
                if showSpeakerSlot {
                    Color.clear.frame(width: TranscriptRowLayout.speakerWidth, height: 1)
                }
                Text(text)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(CaptionTheme.Palette.inkPrimary.opacity(0.66))
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(.white.opacity(0.18)).frame(height: 1).offset(y: 2)
                    }
            }
            if !chinese.isEmpty {
                Text(chinese)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(hex: 0x9DA3AE).opacity(0.7))
                    .padding(.leading, TranscriptRowLayout.textIndent(speakerSlot: showSpeakerSlot))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(0.9)
    }
}

/// Hands the hosting `NSWindow` back to the view model once the view is in a window.
private struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { onWindow(v.window) }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onWindow(nsView.window) }
    }
}

#Preview {
    ContentView(vm: CaptureViewModel())
}
