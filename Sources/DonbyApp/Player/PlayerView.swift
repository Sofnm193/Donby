import SwiftUI
import Combine
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyKernelC
import DonbyMetalRenderer

public struct PlayerView: View {
    @EnvironmentObject var appState: AppState
    public let session: ActivePlaybackSession

    @State var playerHandle: OpaquePointer? = nil
    @State var openingBox: OpeningPlayerBox? = nil
    @State var episodeSwitchTask: Task<Void, Never>? = nil
    @State var currentItem: EmbyItem
    @State var currentResource: DonbyCore.ResolvedPlaybackResource
    @State var currentItemStartPositionSeconds: Double = 0
    @State var isPlaying: Bool = true
    @State var volume: Float = 1.0
    @State var isMuted: Bool = false
    @State var playbackSpeed: Float = 1.0
    @State var showControls: Bool = true
    @State var isWindowPinned: Bool = false
    @State var isOpeningMedia: Bool = true
    @State var hasRenderedFirstFrame: Bool = false
    @State var isWaitingForSeekOrBuffer: Bool = false
    @State var openingErrorMessage: String? = nil
    @State var showLogSheet: Bool = false
    @State var activeDrawer: PlayerDrawerTab? = nil
    @State var selectedAudioIdx: Int?
    @State var selectedSubIdx: Int?
    @State var activeAudioAVIndex: Int? = nil
    @State var activeSubtitleSelection: PlayerSubtitleSelection = .off
    @State var localExternalSubtitleName: String? = nil
    @State var kernelAudioTracks: [MediaStream] = []
    @State var kernelSubtitleTracks: [MediaStream] = []
    @State var didHandlePlaybackEnded: Bool = false
    @State var autoHideBox = PlayerAutoHideBox()
    @State var mouseMonitor: Any? = nil
    @State var keyMonitor: Any? = nil
    @State var activePlaybackGeneration: Int = 0
    @State var bottomControlBarHeight: CGFloat = 96
    @State var activeTurboHandle: TurboStreamByteHandle? = nil
    @State var playbackNetworkPriorityToken: UUID? = nil
    @State var activeSecondarySubtitleSelection: PlayerSubtitleSelection = .off
    @State var secondaryLocalSubtitleName: String? = nil
    @State var explicitSubtitleOff: Bool = false
    @State var kernelChapters: [PlaybackChapterItem] = []
    @State var seekGeneration: Int = 0
    @State var lastSeekCommitUptime: TimeInterval = 0
    @State var lastSeekCommitTarget: Double = 0
    @State var skipBannerLabel: String? = nil
    @State var skipBannerTargetSec: Double = 0
    @State var skipBannerIsOutro: Bool = false
    @State var didAutoSkipIntroForCurrentItem: Bool = false
    @State var didAutoSkipOutroForCurrentItem: Bool = false
    @State var finishedItemPendingCleanup: (itemId: String, mediaSourceId: String)? = nil
    @State var prefetchedNextEpisodeResource: (itemId: String, resource: ResolvedPlaybackResource)? = nil
    @State var prefetchedNextEpisodeInFlightId: String? = nil
    @State var tracksDrawerSection: TracksDrawerSection = .tracks
    @State var isAutoAligningSubtitle: Bool = false
    @State var lastAutoAlignSummary: String? = nil
    @State var lastSubtitleAlignUndo: SubtitleAlignUndoState? = nil
    @State var secondarySubtitleTimeScale: Double = 1.0
    @State var isSecondaryAlignedToPrimary: Bool = false
    @State var colorPipelineState = PlayerColorPipelineState()
    @State var telemetryBox = PlayerTelemetryBox()
    @StateObject var companionBox = DonbyPlayerCompanionBox()
    @StateObject var danmakuController = DanmakuPlayerController()
    @ObservedObject var danmakuStore = DanmakuSettingsStore.shared

    var resolvedServer: EmbyServerConfig {
        appState.servers.first(where: { $0.id == session.server.id }) ?? session.server
    }

    var subtitleStyleRevision: Int {
        get { 0 }
        nonmutating set {
            autoHideBox.subtitleRedrawGeneration &+= 1
            if let handle = playerHandle {
                NotificationCenter.default.post(
                    name: Notification.Name("DonbyMetalRequestPausedSubtitleRedraw"),
                    object: nil,
                    userInfo: ["handle": UInt(bitPattern: handle)]
                )
            }
        }
    }

    var telemetry: PlayerHUDTelemetry {
        telemetryBox.legacyTelemetry
    }

    private var metalColorOverride: DKVideoColorOverride {
        let dynamicRange: DKVideoColorOverride.DynamicRangeTarget = {
            switch colorPipelineState.dynamicRange {
            case .auto: return .auto
            case .dolbyVision: return .dolbyVision
            case .hdr10: return .hdr10
            case .sdr: return .sdr
            }
        }()
        let boost: DKVideoColorOverride.DynamicRangeBoost = {
            switch colorPipelineState.dynamicRangeBoost {
            case .off: return .off
            case .low: return .low
            case .medium: return .medium
            case .high: return .high
            }
        }()
        let colorMode: DKVideoColorOverride.ColorMode = {
            switch colorPipelineState.colorMode {
            case .original: return .original
            case .bwFilm: return .bwFilm
            case .highContrastBW: return .highContrastBW
            }
        }()
        let textureMode: DKVideoColorOverride.TextureMode = {
            switch colorPipelineState.textureMode {
            case .off: return .off
            case .screen: return .screen
            case .filmGrain: return .filmGrain
            }
        }()
        let textureStrength: DKVideoColorOverride.TextureStrength = {
            switch colorPipelineState.textureStrength {
            case .low: return .low
            case .medium: return .medium
            case .high: return .high
            }
        }()
        return DKVideoColorOverride(
            dynamicRange: dynamicRange,
            dynamicRangeBoost: boost,
            colorMode: colorMode,
            textureMode: textureMode,
            textureStrength: textureStrength
        )
    }

    private var shouldShowWindowChrome: Bool {
        showControls || isOpeningMedia || openingErrorMessage != nil
    }

    /// Gates Super Frame on both runtime capability (thermal/low-power) and hardware/device
    /// support. Consumed by `PlayerDecoderCircleMenu` (via `PlayerView+HUD.swift`'s call site)
    /// to disable the D-menu submenu, and by `PlayerColorPipelineState.sanitized(...)` callers
    /// to force `superFrameMode` back to `.off` when unsupported.
    var superFrameCapable: Bool {
        PerfBudgetGate.allowsSuperFrame() && DKSuperFrameCapability.isDefaultDeviceSupported()
    }

    /// Maps the session-scoped `PlayerSuperFrameMode` tier to the MetalRenderer-side
    /// `DKSuperFrameMode` enum. Threaded into `DKMetalVideoView` below via its
    /// `superFrameMode:` parameter.
    var metalSuperFrameMode: DKSuperFrameMode {
        switch colorPipelineState.superFrameMode {
        case .off: return .off
        case .low: return .smooth
        case .medium: return .auto
        case .high: return .ultra
        }
    }

    var shouldPreventDisplaySleep: Bool {
        PlaybackSleepInhibitor.shouldInhibitDisplaySleep(
            isPlaying: isPlaying,
            isOpeningMedia: isOpeningMedia,
            isSwitchingEpisode: episodeSwitchTask != nil,
            didHandlePlaybackEnded: didHandlePlaybackEnded,
            hasError: openingErrorMessage != nil
        )
    }

    func syncDisplaySleepInhibition(forceDisable: Bool = false) {
        let shouldInhibit = !forceDisable && shouldPreventDisplaySleep
        if autoHideBox.sleepInhibitor.setActive(shouldInhibit, reason: "Donby video playback") {
            DonbyLogger.shared.log(
                shouldInhibit
                    ? "已启用防屏保/防息屏电源断言 (PreventUserIdleDisplaySleep)"
                    : "已释放防屏保/防息屏电源断言",
                level: .info,
                subsystem: "Player"
            )
        }
    }

    private var effectiveSubtitleOcclusionHeight: CGFloat {
        guard activeDrawer == nil,
              hasRenderedFirstFrame,
              !isOpeningMedia,
              openingErrorMessage == nil else {
            return 0
        }
        let barHeight = showControls ? bottomControlBarHeight : 0
        if skipBannerLabel != nil {
            let skipBannerLift: CGFloat = showControls ? (bottomControlBarHeight + 52) : 76
            return max(barHeight, skipBannerLift)
        }
        return barHeight
    }


    // Use `.default` RunLoop mode so timers automatically pause during macOS NSMenu `.eventTracking`,
    // preventing 0.25s body re-evaluations from flickering open subtitle/audio/speed dropdown menus.
    private let progressTimer = Timer.publish(every: 0.25, on: .main, in: .default).autoconnect()
    private let embySyncTimer = Timer.publish(every: 10.0, on: .main, in: .default).autoconnect()


    public init(session: ActivePlaybackSession) {
        self.session = session
        self._currentItem = State(initialValue: session.item)
        self._currentResource = State(initialValue: session.resource)
        self._currentItemStartPositionSeconds = State(initialValue: session.startPositionSeconds)
        self._selectedAudioIdx = State(initialValue: session.selectedAudioIndex)
        self._selectedSubIdx = State(initialValue: session.selectedSubtitleIndex)
        self._explicitSubtitleOff = State(initialValue: session.subtitleExplicitlyOff)
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // C++ / Metal Native Engine Video Surface
            DKMetalVideoView(
                playerHandle: playerHandle,
                controlsOcclusionHeight: effectiveSubtitleOcclusionHeight,
                subtitleHDRPeakNits: Float(appState.subtitleStyle.hdrPeakNits.rawValue),
                antiOcclusionEnabled: appState.subtitleStyle.antiOcclusionEnabled,
                colorOverride: metalColorOverride,
                superFrameMode: metalSuperFrameMode,
                onFirstFrameRendered: {
                    if !hasRenderedFirstFrame {
                        withAnimation(.easeOut(duration: 0.16)) {
                            hasRenderedFirstFrame = true
                        }
                    }
                },
                onRenderDiagnostic: { msg in
                    DonbyLogger.shared.log(msg, level: .info, subsystem: "Render")
                },
                telemetryBridge: telemetryBox.metalTelemetryBridge
            )
                .ignoresSafeArea()
                .onTapGesture(count: 2) {
                    toggleFullScreen()
                    showControlsAndResetTimer()
                }
                .onTapGesture(count: 1) {
                    if activeDrawer != nil {
                        withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = nil }
                    } else {
                        if !showControls {
                            syncVisiblePlaybackStateFromBox()
                        }
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showControls.toggle()
                        }
                        if showControls {
                            showControlsAndResetTimer()
                        } else {
                            autoHideBox.autoHideTask?.cancel()
                            autoHideBox.autoHideTask = nil
                            NSCursor.setHiddenUntilMouseMoves(true)
                        }
                    }
                }

            DanmakuLiveOverlayView(
                track: danmakuController.track,
                isEnabled: appState.enableDanmaku,
                isPlaying: isPlaying && hasRenderedFirstFrame && !isWaitingForSeekOrBuffer,
                playbackRate: Double(playbackSpeed),
                style: danmakuStore.style,
                timeOffsetSeconds: danmakuController.timeOffsetSeconds,
                timeProvider: {
                    (autoHideBox.liveCurrentTime, autoHideBox.lastObservedPosUptime > 0 ? autoHideBox.lastObservedPosUptime : ProcessInfo.processInfo.systemUptime)
                }
            )
            .allowsHitTesting(false)
            .ignoresSafeArea()

            if let companion = companionBox.companion {
                companion.makeVideoOverlay(
                    isEnabled: appState.enableDanmaku,
                    isPlaying: isPlaying && hasRenderedFirstFrame && !isWaitingForSeekOrBuffer,
                    playbackRate: Double(playbackSpeed),
                    timeProvider: {
                        (autoHideBox.liveCurrentTime, autoHideBox.lastObservedPosUptime > 0 ? autoHideBox.lastObservedPosUptime : ProcessInfo.processInfo.systemUptime)
                    }
                )
            }

            if appState.showDetailedStatsHUD {
                PlayerDetailedStatsHUDOverlayView(appState: appState, telemetryBox: telemetryBox)
            }

            if isOpeningMedia || (!hasRenderedFirstFrame && openingErrorMessage == nil) {
                PlayerLoadingOverlayView {
                    exitPlayer()
                }
            } else if isWaitingForSeekOrBuffer && openingErrorMessage == nil {
                PlayerBufferingOverlayHostView(
                    telemetry: telemetry,
                    bottomPadding: showControls ? (bottomControlBarHeight + 18) : 34
                )
            }

            if let err = openingErrorMessage {
                PlayerErrorOverlayView(
                    errorMessage: err,
                    onRetry: { reloadPlaybackWithResolvedServer(at: autoHideBox.liveCurrentTime, resetHealthPolicy: true) },
                    onSwitchLine: { appState.linePickerServer = resolvedServer },
                    onShowLogs: { showLogSheet = true },
                    onExit: { exitPlayer() }
                )
            }

            if hasRenderedFirstFrame && !isOpeningMedia && openingErrorMessage == nil,
               let bannerTitle = skipBannerLabel {
                VStack {
                    Spacer()
                    PlayerSkipBannerView(
                        title: bannerTitle,
                        isOutro: skipBannerIsOutro,
                        onTap: {
                            if skipBannerIsOutro,
                               let idx = session.episodesQueue.firstIndex(where: { $0.id == currentItem.id }),
                               session.episodesQueue.indices.contains(idx + 1) {
                                switchToEpisode(session.episodesQueue[idx + 1])
                            } else {
                                seekTo(skipBannerTargetSec)
                            }
                            skipBannerLabel = nil
                        }
                    )
                    .padding(.bottom, showControls ? bottomControlBarHeight : 16)
                }
                .transition(.opacity)
            }

            if shouldShowWindowChrome {
                VStack(spacing: 0) {
                    topOSDBar
                        .onHover { hovering in
                            autoHideBox.isHoveringTopBar = hovering
                            if hovering {
                                showControlsAndResetTimer()
                            } else if showControls {
                                showControlsAndResetTimer()
                            }
                        }
                    Spacer()
                    if showControls && hasRenderedFirstFrame && !isOpeningMedia && openingErrorMessage == nil {
                        bottomControlBar
                            .background(PlayerNonDraggableBackdrop())
                            .background(
                                GeometryReader { geo in
                                    Color.clear
                                        .onAppear { bottomControlBarHeight = geo.size.height }
                                        .donbyOnChange(of: geo.size.height) { newH in
                                            if abs(bottomControlBarHeight - newH) > 0.5 {
                                                bottomControlBarHeight = newH
                                            }
                                        }
                                }
                            )
                            .onHover { hovering in
                                autoHideBox.isHoveringBottomBar = hovering
                                if hovering {
                                    showControlsAndResetTimer()
                                } else if showControls {
                                    showControlsAndResetTimer()
                                }
                            }
                    }
                }
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .transition(.opacity)
            }

            if showControls && hasRenderedFirstFrame && !isOpeningMedia && openingErrorMessage == nil && activeDrawer == nil {
                HStack {
                    Spacer()
                    rightFloatingPill
                        .background(PlayerNonDraggableBackdrop())
                        .padding(.trailing, 14)
                        .onHover { hovering in
                            autoHideBox.isHoveringSideBar = hovering
                            if hovering {
                                showControlsAndResetTimer()
                            } else if showControls {
                                showControlsAndResetTimer()
                            }
                        }
                }
                .transition(.opacity)
            }

            if let drawer = activeDrawer {
                HStack {
                    Spacer()
                    rightDrawerPanel(tab: drawer)
                        .background(PlayerNonDraggableBackdrop())
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                        .onHover { hovering in
                            autoHideBox.isHoveringDrawer = hovering
                            if hovering {
                                autoHideBox.autoHideTask?.cancel()
                                autoHideBox.autoHideTask = nil
                            } else if showControls {
                                showControlsAndResetTimer()
                            }
                        }
                }
            }

            WatchPartyPlayerFloatingOverlay(onOpenDrawer: {
                withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = .watchParty }
            }, isControlsVisible: showControls)
        }
        .withWatchPartyGlobalSheets(host: .playerWindow)
        .background(
            PlayerHostWindowFinder { win in
                autoHideBox.hostWindow = win
            }
        )
        .sheet(isPresented: $showLogSheet) {
            LogViewerSheet()
                .environmentObject(appState)
                .preferredColorScheme(appState.colorScheme)
                .tint(appState.accentColor)
        }
        .onAppear {
            let defaultSpeed = Float(appState.defaultPlaySpeed)
            playbackSpeed = defaultSpeed.isFinite ? min(max(defaultSpeed, 0.5), 2.0) : 1.0
            isWindowPinned = PlayerWindowController.shared.isPinnedOnTop
            PlayerWindowController.shared.onWindowCloseRequested = {
                exitPlayer()
            }
            PlayerWindowController.shared.setTrafficLightsVisible(shouldShowWindowChrome, animated: false)
            let initialStart = WatchPartySessionManager.shared.consumePendingInitialSeek() ?? session.startPositionSeconds
            startNativeKernelPlayback(startSeconds: initialStart)
            syncDisplaySleepInhibition()
            showControlsAndResetTimer()

            // Setup global window monitors for mouse activity and keyboard shortcuts
            if let mm = mouseMonitor { NSEvent.removeMonitor(mm); mouseMonitor = nil }
            if let km = keyMonitor { NSEvent.removeMonitor(km); keyMonitor = nil }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown]) { event in
                guard NSApp.modalWindow == nil else { return event }
                let hostWin = autoHideBox.hostWindow ?? NSApp.keyWindow
                guard event.window == hostWin, event.window?.sheetParent == nil else { return event }
                let now = ProcessInfo.processInfo.systemUptime
                if event.type == .leftMouseDown && !showControls {
                    return event
                }
                if (event.type != .mouseMoved && event.type != .leftMouseDragged) || now - autoHideBox.lastMouseMoveTimestamp > 0.15 {
                    autoHideBox.lastMouseMoveTimestamp = now
                    showControlsAndResetTimer()
                }
                return event
            }

            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                if RunLoop.current.currentMode == .eventTracking {
                    return event
                }
                let hostWin = autoHideBox.hostWindow ?? NSApp.keyWindow
                guard event.window == hostWin else { return event }
                guard event.window?.sheetParent == nil, event.window?.attachedSheet == nil else { return event }
                let hasSheet = showLogSheet || appState.showLogViewer || appState.serverEditorRequest != nil || appState.linePickerServer != nil || NSApp.modalWindow != nil
                let hostResponder = hostWin?.firstResponder
                let keyResponder = NSApp.keyWindow?.firstResponder
                let isTypingInTextField = hostResponder is NSTextView || keyResponder is NSTextView
                    || hostResponder is NSTextField || keyResponder is NSTextField
                    || hostResponder is NSText || keyResponder is NSText
                if hasSheet || isTypingInTextField {
                    // Never let Space/Arrow/etc. shortcuts fire while typing in Watch Party chat, lobby, or any search field.
                    return event
                }
                let mods = event.modifierFlags.intersection([.command, .control, .option])
                if !mods.isEmpty {
                    return event
                }
                switch event.keyCode {
                case 49: // Space
                    showControlsAndResetTimer()
                    togglePlayPause()
                    return nil
                case 123: // Left Arrow (-10s)
                    showControlsAndResetTimer()
                    seekRelative(-10)
                    return nil
                case 124: // Right Arrow (+10s)
                    showControlsAndResetTimer()
                    seekRelative(10)
                    return nil
                case 126: // Up Arrow (+5% volume)
                    adjustVolume(delta: 0.05)
                    return nil
                case 125: // Down Arrow (-5% volume)
                    adjustVolume(delta: -0.05)
                    return nil
                case 53: // Esc (layered: drawer -> fullscreen -> exit)
                    if activeDrawer != nil {
                        withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = nil }
                        showControlsAndResetTimer()
                    } else if hostWin?.styleMask.contains(.fullScreen) == true {
                        hostWin?.toggleFullScreen(nil)
                    } else {
                        exitPlayer()
                    }
                    return nil
                default:
                    let char = event.charactersIgnoringModifiers?.lowercased()
                    if char == "f" {
                        showControlsAndResetTimer()
                        toggleFullScreen()
                        return nil
                    }
                    if char == "l" {
                        showControlsAndResetTimer()
                        showLogSheet.toggle()
                        return nil
                    }
                    if char == "i" {
                        appState.showDetailedStatsHUD.toggle()
                        return nil
                    }
                    return event
                }
            }
        }
        .onDisappear {
            NSCursor.setHiddenUntilMouseMoves(false)
            PlayerWindowController.shared.onWindowCloseRequested = nil
            PlayerWindowController.shared.setTrafficLightsVisible(true, animated: false)
            autoHideBox.autoHideTask?.cancel()
            if let mm = mouseMonitor { NSEvent.removeMonitor(mm); mouseMonitor = nil }
            if let km = keyMonitor { NSEvent.removeMonitor(km); keyMonitor = nil }
            syncDisplaySleepInhibition(forceDisable: true)
            stopNativeKernel()
        }
        .donbyOnChange(of: shouldPreventDisplaySleep) { _ in
            syncDisplaySleepInhibition()
        }
        .donbyOnChange(of: shouldShowWindowChrome) { visible in
            PlayerWindowController.shared.setTrafficLightsVisible(visible, animated: true)
        }
        .donbyOnChange(of: activeDrawer) { newDrawer in
            if newDrawer != nil {
                NSCursor.setHiddenUntilMouseMoves(false)
            }
        }
        .onAppear {
            configureAndBindCompanionIfNeeded()
        }
        .task(id: "\(currentItem.id)|\(appState.enableDanmaku)|\(hasRenderedFirstFrame)|\(DanmakuPriorityPolicy.sourcesFingerprint(danmakuStore.effectiveSources(for: resolvedServer)))|\(danmakuStore.priority.fingerprint)") {
            configureAndBindCompanionIfNeeded()
            await danmakuController.loadIfNeeded(
                server: resolvedServer,
                item: currentItem,
                mediaSource: currentResource.mediaSource,
                isEnabled: appState.enableDanmaku,
                hasRenderedFirstFrame: hasRenderedFirstFrame
            )
            await companionBox.companion?.onMediaOrFirstFrameChanged(
                item: currentItem,
                mediaSource: currentResource.mediaSource,
                enableDanmaku: appState.enableDanmaku,
                hasRenderedFirstFrame: hasRenderedFirstFrame
            )
        }
        .sheet(isPresented: $danmakuController.showPickerSheet) {
            DanmakuPickerSheet(
                sources: DanmakuPriorityPolicy.resolveSources(danmakuController.availableSources(for: resolvedServer)),
                initialKeyword: currentItem.isEpisode ? (currentItem.seriesName ?? currentItem.name) : currentItem.name,
                initialSourceId: danmakuController.pickerDefaultSourceId(for: currentItem),
                onSelectEpisode: { source, animeTitle, allEpisodes, chosenEpisode, comments in
                    danmakuController.applyManualSelection(
                        source: source,
                        animeTitle: animeTitle,
                        episodes: allEpisodes,
                        selectedEpisode: chosenEpisode,
                        comments: comments,
                        item: currentItem
                    )
                    appState.enableDanmaku = true
                    appState.showToast(L10n.f("danmaku.player.toast.loaded", "已加载 %1$lld 条弹幕 · %2$@", Int(comments.count), String(describing: animeTitle)), icon: "text.bubble.fill")
                }
            )
        }
        .modifier(
            PlayerCompanionSheetsModifier(
                box: companionBox,
                currentItem: currentItem,
                currentMediaSource: currentResource.mediaSource
            )
        )
        .onReceive(progressTimer) { _ in
            handleProgressTimerTick()
            syncDisplaySleepInhibition()
        }
        .donbyOnChange(of: appState.cachePoolSizeMB) { newValue in
            if let handle = playerHandle {
                dk_player_set_buffer_limit_mb(handle, Int32(newValue))
            }
        }
        .donbyOnChange(of: appState.subtitleStyle) { _ in
            applyKernelSubtitleStyle()
        }
        .donbyOnChange(of: appState.turboConnectionBudget) { _ in
            let srv = resolvedServer
            let budget = appState.effectiveConnectionBudget(for: srv)
            activeTurboHandle?.updateTuning(
                connectionBudget: budget,
                prefetchAheadChunks: Self.resolvedTurboPrefetchChunks(
                    prefetchSeconds: appState.turboPrefetchSeconds,
                    bitrateBps: currentResource.mediaSource.bitrate.map(Int64.init)
                )
            )
        }
        .donbyOnChange(of: "\(resolvedServer.selectedLineId?.uuidString ?? "main")|\(resolvedServer.activeBaseURL)") { _ in
            guard !currentResource.isLocalOrOfflineMedia else { return }
            reloadPlaybackWithResolvedServer(at: autoHideBox.liveCurrentTime, resetHealthPolicy: true)
        }
        .onReceive(embySyncTimer) { _ in
            handleEmbySyncTimerTick()
        }
        .environment(\.colorScheme, .dark)
    }

    func syncVisiblePlaybackStateFromBox() {
        telemetryBox.updateCurrentTime(autoHideBox.liveCurrentTime)
        telemetryBox.updateBufferedAhead(autoHideBox.liveBufferedAheadSeconds)
        if currentResource.isLocalOrOfflineMedia {
            telemetryBox.updateDownloadSpeed(0.0)
        } else if let turboHandle = activeTurboHandle {
            telemetryBox.updateDownloadSpeed(turboHandle.currentWireSpeedMBs)
        }
        telemetryBox.syncLegacySnapshot()
    }

    func showControlsAndResetTimer() {
        // Avoid mutating SwiftUI state or scheduling hide while a macOS NSMenu is open
        if RunLoop.current.currentMode == .eventTracking {
            return
        }
        NSCursor.setHiddenUntilMouseMoves(false)
        if !showControls {
            syncVisiblePlaybackStateFromBox()
            withAnimation(.easeInOut(duration: 0.18)) {
                showControls = true
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        autoHideBox.autoHideDeadlineUptime = now + 3.0
        guard autoHideBox.autoHideTask == nil else { return }
        autoHideBox.autoHideTask = Task {
            while !Task.isCancelled {
                let remaining = autoHideBox.autoHideDeadlineUptime - ProcessInfo.processInfo.systemUptime
                if remaining > 0.05 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    continue
                }
                break
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                autoHideBox.autoHideTask = nil
                if RunLoop.current.currentMode != .eventTracking &&
                    !autoHideBox.isHoveringTopBar &&
                    !autoHideBox.isHoveringBottomBar &&
                    !autoHideBox.isHoveringSideBar &&
                    !autoHideBox.isHoveringDrawer &&
                    !autoHideBox.isScrubbing &&
                    !autoHideBox.isDraggingVolume &&
                    activeDrawer == nil && !isOpeningMedia && openingErrorMessage == nil {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        showControls = false
                    }
                    NSCursor.setHiddenUntilMouseMoves(true)
                }
            }
        }
    }

    func adjustVolume(delta: Float) {
        let newVol = max(0, min(1.0, volume + delta))
        volume = newVol
        isMuted = (newVol == 0)
        if let handle = playerHandle {
            dk_player_set_volume(handle, newVol, isMuted)
        }
        appState.showToast(L10n.f("player.toast.volume", "音量: %lld%%", Int(newVol * 100)), icon: newVol == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
        showControlsAndResetTimer()
    }
}
