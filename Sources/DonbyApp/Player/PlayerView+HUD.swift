import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyKernelC
import DonbyMetalRenderer

extension PlayerView {
    var topBarTitleString: String {
        if currentItem.isEpisode {
            var parts: [String] = []
            if let series = currentItem.seriesName, !series.isEmpty {
                parts.append(series)
            }
            if let code = currentItem.episodeCodeString, !code.isEmpty {
                parts.append(code)
            }
            if !currentItem.name.isEmpty {
                parts.append(currentItem.name)
            }
            return parts.joined(separator: " ")
        }
        return currentItem.name
    }

    var topOSDBar: some View {
        ZStack {
            Text(topBarTitleString)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .shadow(color: Color.black.opacity(0.65), radius: 2, y: 1)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 110)

            HStack(spacing: 10) {
                // Safe area reserved for native macOS traffic lights (shown/hidden with HUD)
                Color.clear
                    .frame(width: 72, height: 24)

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    if let companion = companionBox.companion {
                        companion.makeTopBarControls(activeDrawer: $activeDrawer)
                    }

                    PlayerTopDanmakuPill(
                        controller: danmakuController,
                        server: resolvedServer,
                        activeDrawer: $activeDrawer,
                        onInteraction: { showControlsAndResetTimer() }
                    )

                    if !currentResource.isLocalOrOfflineMedia {
                        PlayerTopSpeedView(speedStore: telemetryBox.speed)
                    }

                    PlayerTopPinButton(isPinned: isWindowPinned) {
                        isWindowPinned = PlayerWindowController.shared.togglePinned()
                        showControlsAndResetTimer()
                    }
                }
                .background(PlayerNonDraggableBackdrop())
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 7)
        .padding(.bottom, 22)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.56), Color.black.opacity(0.18), Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        )
    }

    var rightFloatingPill: some View {
        VStack(spacing: 2) {
            PlayerSidePillIconButton(
                systemImage: "camera",
                tooltip: L10n.t("player.hud.screenshot", "截取当前画面")
            ) {
                captureCurrentFrameScreenshot()
                showControlsAndResetTimer()
            }

            PlayerSidePillIconButton(
                systemImage: "list.bullet",
                tooltip: L10n.t("player.hud.playlist", "播放列表与选集")
            ) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    activeDrawer = (activeDrawer == .playlist) ? nil : .playlist
                }
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
        .background(
            ZStack {
                PlayerDarkCinemaBlurView(material: .hudWindow, blendingMode: .withinWindow)
                Color(red: 0.06, green: 0.065, blue: 0.08).opacity(0.42)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.42), radius: 10, y: 4)
    }

    var cachedAudioOptions: [PlayerAudioTrackOption] {
        let key = PlayerAudioTrackSnapshotKey(
            itemId: currentItem.id,
            mediaSourceId: currentResource.mediaSource.id,
            embyStreams: embyAudioStreams,
            kernelTracks: kernelAudioTracks
        )
        return telemetryBox.cachedResolvedAudioOptions(key: key) {
            resolvedAudioOptions
        }
    }

    var cachedSubtitleOptions: [PlayerSubtitleTrackOption] {
        let localURL: URL?
        if case .localExternal(let url) = activeSubtitleSelection {
            localURL = url
        } else {
            localURL = nil
        }
        let key = PlayerSubtitleTrackSnapshotKey(
            itemId: currentItem.id,
            mediaSourceId: currentResource.mediaSource.id,
            subtitleURLs: currentResource.subtitleURLs,
            embyStreams: embySubtitleStreams,
            kernelTracks: kernelSubtitleTracks,
            localExternalURL: localURL,
            localExternalName: localExternalSubtitleName
        )
        return telemetryBox.cachedResolvedSubtitleOptions(key: key) {
            resolvedSubtitleOptions
        }
    }

    var bottomControlBar: some View {
        let epIdx = session.episodesQueue.firstIndex(where: { $0.id == currentItem.id })
        let canPlayPrev = epIdx.map { $0 > 0 } ?? false
        let canPlayNext = epIdx.map { $0 + 1 < session.episodesQueue.count } ?? false
        let subtitleTooltip = activeSubtitleStatus(options: cachedSubtitleOptions).hudTooltipText
        return PlayerBottomControlBarView(
            clockStore: telemetryBox.clock,
            statsStore: telemetryBox.mediaStats,
            previewEngine: telemetryBox.previewEngine,
            currentItem: currentItem,
            canPlayPreviousEpisode: canPlayPrev,
            canPlayNextEpisode: canPlayNext,
            isPlaying: isPlaying,
            enableHardwareDecode: appState.enableHardwareDecode,
            activeLineName: resolvedServer.activeLineName,
            subtitleTooltip: subtitleTooltip,
            showRemainingTime: $appState.showRemainingTime,
            volume: $volume,
            isMuted: $isMuted,
            colorPipelineState: $colorPipelineState,
            showDetailedStatsHUD: $appState.showDetailedStatsHUD,
            accentColor: drawerSelectedAccentTint(),
            onAdjacentEpisode: { playAdjacentEpisode(offset: $0) },
            onSeekRelative: { seekRelative($0) },
            onTogglePlayPause: { togglePlayPause() },
            onScrubbingChanged: { scrubbing in
                autoHideBox.isScrubbing = scrubbing
                if !scrubbing {
                    showControlsAndResetTimer()
                }
            },
            onCommitSeek: { seekTo($0) },
            onToggleMute: {
                isMuted.toggle()
                if let handle = playerHandle {
                    dk_player_set_volume(handle, volume, isMuted)
                }
            },
            onVolumeChanged: { v in
                if let handle = playerHandle {
                    dk_player_set_volume(handle, v, v == 0)
                }
            },
            onVolumeDragStateChanged: { dragging in
                autoHideBox.isDraggingVolume = dragging
                if !dragging {
                    showControlsAndResetTimer()
                }
            },
            onToggleHardwareDecode: {
                appState.enableHardwareDecode.toggle()
                startNativeKernelPlayback(startSeconds: autoHideBox.liveCurrentTime)
            },
            onSwitchLine: {
                appState.linePickerServer = resolvedServer
            },
            onOpenMediaInfo: {
                syncVisiblePlaybackStateFromBox()
                withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = .mediaInfo }
            },
            formatTime: { formatTime($0) },
            audioMenu: { audioMenuContent },
            subtitleMenu: { subtitleMenuContent },
            speedMenu: { speedMenuContent },
            moreMenu: { moreMenuContent }
        )
    }

    // MARK: - Dropdown Menu Contents for Bottom Control Bar Circular Buttons

    @ViewBuilder
    private var audioMenuContent: some View {
        Text(L10n.t("player.menu.audio.title", "选择音频轨道"))
        Divider()
        let audioOpts = cachedAudioOptions
        if audioOpts.isEmpty {
            Text(L10n.t("player.tracks.no_audio", "未检测到可用音轨"))
        } else {
            ForEach(audioOpts) { option in
                Button {
                    selectAudioOption(option)
                } label: {
                    if activeAudioAVIndex == option.avStreamIndex {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        }
        Divider()
        Button(L10n.t("player.menu.open_tracks_panel", "打开轨道管理面板...")) {
            tracksDrawerSection = .tracks
            withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = .tracks }
        }
    }

    @ViewBuilder
    private var subtitleMenuContent: some View {
        let subOpts = cachedSubtitleOptions
        let status = activeSubtitleStatus(options: subOpts)
        Section(L10n.t("subtitle.menu.current", "当前字幕")) {
            ForEach(Array(status.menuStatusLines.enumerated()), id: \.offset) { _, line in
                Text(line)
            }
        }
        Divider()
        Button {
            disableSubtitles(showFeedback: true)
        } label: {
            if activeSubtitleSelection == .off {
                Label(L10n.t("subtitle.off", "关闭字幕"), systemImage: "checkmark")
            } else {
                Text(L10n.t("subtitle.off", "关闭字幕"))
            }
        }
        Divider()
        ForEach(subOpts) { option in
            Button {
                selectSubtitleOption(option)
            } label: {
                let isSel = (activeSubtitleSelection == option.selection)
                let title = option.badge != nil ? "\(option.label) [\(option.badge!)]" : option.label
                if isSel {
                    Label(title, systemImage: "checkmark")
                } else {
                    Text(title)
                }
            }
        }
        Divider()
        Section(L10n.t("subtitle.menu.smart_align", "智能对齐")) {
            Button {
                runAutoAlignAudioToSubtitle()
            } label: {
                let suffix = abs(appState.subtitleStyle.primaryDelaySeconds) > 0.01
                    ? " (\(Self.formatSubtitleDelay(appState.subtitleStyle.primaryDelaySeconds)))"
                    : ""
                Label(
                    isAutoAligningSubtitle ? L10n.t("subtitle.align.in_progress", "正在字音对齐...") : L10n.f("subtitle.menu.auto_align_audio", "字音自动对齐%@", String(describing: suffix)),
                    systemImage: "waveform.badge.magnifyingglass"
                )
            }
            .disabled(activeSubtitleSelection == .off || isAutoAligningSubtitle || playerHandle == nil)

            Button {
                runAutoAlignDualSubtitles()
            } label: {
                let suffix = (activeSecondarySubtitleSelection != .off && abs(appState.subtitleStyle.secondaryDelaySeconds) > 0.01)
                    ? L10n.f("subtitle.menu.secondary_delay_suffix", " (副 %@)", String(describing: Self.formatSubtitleDelay(appState.subtitleStyle.secondaryDelaySeconds)))
                    : ""
                Label(L10n.f("subtitle.menu.auto_align_dual", "双字幕自动对齐%@", String(describing: suffix)), systemImage: "arrow.left.arrow.right")
            }
            .disabled(activeSubtitleSelection == .off || activeSecondarySubtitleSelection == .off || isAutoAligningSubtitle || playerHandle == nil)

            if let undo = lastSubtitleAlignUndo {
                Button {
                    undoLastSubtitleAlignment()
                } label: {
                    Label(L10n.f("subtitle.menu.undo", "撤销%@", String(describing: undo.label)), systemImage: "arrow.uturn.backward")
                }
            }
        }
        Divider()
        Menu(L10n.t("subtitle.secondary.title", "双语副字幕")) {
            Button {
                disableSecondarySubtitle()
            } label: {
                if activeSecondarySubtitleSelection == .off {
                    Label(L10n.t("subtitle.secondary.off", "关闭副字幕"), systemImage: "checkmark")
                } else {
                    Text(L10n.t("subtitle.secondary.off", "关闭副字幕"))
                }
            }
            Divider()
            ForEach(subOpts) { option in
                Button {
                    selectSecondarySubtitleOption(option)
                } label: {
                    if activeSecondarySubtitleSelection == option.selection {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
            Divider()
            Button(L10n.t("subtitle.secondary.load_local_file", "加载本地副字幕文件...")) {
                promptLocalExternalSubtitleFile(asSecondary: true)
            }
        }
        Menu(L10n.f("subtitle.menu.transform", "实时简繁转换 (%@)", String(describing: appState.subtitleStyle.transform.shortTitle))) {
            ForEach(SubtitleTextTransform.allCases) { tf in
                Button {
                    appState.subtitleStyle.transform = tf
                } label: {
                    if appState.subtitleStyle.transform == tf {
                        Label(tf.title, systemImage: "checkmark")
                    } else {
                        Text(tf.title)
                    }
                }
            }
        }
        Divider()
        Button(L10n.t("subtitle.menu.load_local_file", "加载本地字幕文件 (.srt / .ass)...")) {
            promptLocalExternalSubtitleFile(asSecondary: false)
        }
        Button(L10n.t("subtitle.menu.style", "字幕样式与微调...")) {
            tracksDrawerSection = .style
            withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = .tracks }
        }
    }

    private var canChangeSpeedInRoom: Bool {
        WatchPartySessionManager.shared.activeSnapshot?.canControlPlayback ?? true
    }

    @ViewBuilder
    private var speedMenuContent: some View {
        Text(L10n.t("player.menu.speed.title", "选择播放倍速"))
        Divider()
        if !canChangeSpeedInRoom {
            Text(L10n.t("player.menu.speed.room_locked", "房间由房主控制播放速度"))
        }
        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { spd in
            Button {
                guard canChangeSpeedInRoom else { return }
                applyRemoteRate(spd)
                companionBox.companion?.onLocalRateChanged(rate: Double(playbackSpeed), isPlaying: isPlaying, livePos: autoHideBox.liveCurrentTime)
            } label: {
                let isSel = abs(playbackSpeed - Float(spd)) < 0.05
                let title = L10n.f("player.menu.speed.item", "%.2gx 倍速", spd)
                if isSel {
                    Label(title, systemImage: "checkmark")
                } else {
                    Text(title)
                }
            }
        }
    }

    @ViewBuilder
    private var moreMenuContent: some View {
        Section(L10n.t("player.menu.skip.section", "片头片尾与按季记忆")) {
            let srvId = resolvedServer.id
            let skipPref = appState.effectiveSkipPreference(serverId: srvId, item: currentItem)
            Button(L10n.f("player.menu.skip.intro_seconds", "跳过片头 (+%llds)", Int(skipPref.introSeconds))) {
                seekTo(skipPref.introSeconds)
                appState.showToast(L10n.f("player.toast.jumped_to_intro_end", "已跳至片头结束点 %@", String(describing: formatTime(skipPref.introSeconds))), icon: "forward.end.alt.fill")
            }
            Button(L10n.t("player.menu.skip.set_intro_end", "设当前位置为本季片头结束")) {
                let pos = autoHideBox.liveCurrentTime
                appState.updateSeasonSkipPreference(serverId: srvId, item: currentItem) { pref in
                    pref.introSeconds = pos
                    pref.hasUserMarkedIntro = true
                }
                appState.showToast(L10n.f("player.toast.season_intro_saved", "已记忆本季片头长度：%@", String(describing: formatTime(pos))), icon: "checkmark.circle.fill")
            }
            Button(L10n.t("player.menu.skip.set_outro_start", "设当前位置为本季片尾开始")) {
                let tailLen = max(0, telemetryBox.duration - autoHideBox.liveCurrentTime)
                appState.updateSeasonSkipPreference(serverId: srvId, item: currentItem) { pref in
                    pref.outroSeconds = tailLen
                    pref.hasUserMarkedOutro = true
                }
                appState.showToast(L10n.f("player.toast.season_outro_saved", "已记忆本季片尾长度：%@", String(describing: formatTime(tailLen))), icon: "checkmark.circle.fill")
            }
            Menu(L10n.f("player.menu.skip.mode", "本季跳过模式：%@", String(describing: skipPref.mode.title))) {
                ForEach(SeasonSkipMode.allCases) { m in
                    Button(m.title) {
                        appState.updateSeasonSkipPreference(serverId: srvId, item: currentItem) { $0.mode = m }
                    }
                }
            }
        }
        Divider()
        Section(L10n.t("player.menu.panels.section", "面板与工具")) {
            Button(L10n.t("player.menu.panels.playlist", "选集播放列表")) {
                withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = .playlist }
            }
            Button(L10n.t("danmaku.player.menu.panel", "弹幕面板与样式...")) {
                withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = .danmaku }
            }
            Button(appState.enableDanmaku ? L10n.t("danmaku.player.menu.disable", "关闭弹幕") : L10n.t("danmaku.player.menu.enable", "开启弹幕")) {
                appState.enableDanmaku.toggle()
            }
            if !danmakuController.availableSources(for: resolvedServer).isEmpty {
                Button(L10n.t("danmaku.player.menu.manual_match", "手动匹配弹幕...")) {
                    danmakuController.showPickerSheet = true
                }
            }
            Button(L10n.t("danmaku.player.menu.import_xml", "导入本地 XML 弹幕...")) {
                danmakuController.importLocalXML(appState: appState)
            }
            if let companion = companionBox.companion {
                companion.makeContextMenuItems(activeDrawer: $activeDrawer)
            }
            Button(L10n.t("player.menu.view_logs", "查看运行日志 (L)")) {
                showLogSheet = true
            }
            Button {
                appState.showDetailedStatsHUD.toggle()
            } label: {
                if appState.showDetailedStatsHUD {
                    Label(L10n.t("player.statsHud.toggle", "详细统计信息 HUD (I)"), systemImage: "checkmark")
                } else {
                    Text(L10n.t("player.statsHud.toggle", "详细统计信息 HUD (I)"))
                }
            }
        }
        Divider()
        Button(L10n.t("player.menu.toggle_fullscreen", "切换全屏 (F)")) {
            toggleFullScreen()
        }
        Button(L10n.t("player.menu.exit", "退出播放 (Esc)")) {
            exitPlayer()
        }
    }
}

private struct PlayerTopPinButton: View {
    let isPinned: Bool
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(isHovered ? 0.16 : 0.0))
                Image(systemName: isPinned ? "pin.fill" : "pin.slash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isPinned ? .white : .white.opacity(0.88))
                    .shadow(color: Color.black.opacity(0.6), radius: 2, y: 1)
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
            .animation(.easeOut(duration: 0.14), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isPinned ? L10n.t("player.hud.unpin_window", "取消窗口置顶") : L10n.t("player.hud.pin_window", "窗口置顶"))
    }
}

private struct PlayerSidePillIconButton: View {
    let systemImage: String
    let tooltip: String
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.white.opacity(isHovered ? 0.16 : 0.0))
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.92))
            }
            .frame(width: 30, height: 30)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .animation(.easeOut(duration: 0.14), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

private struct PlayerTopSpeedView: View {
    @ObservedObject var speedStore: PlayerWireSpeedStore

    var body: some View {
        Text(String(format: "%.1f MB/s", max(0.0, speedStore.displayDownloadSpeedMBs)))
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.85))
            .shadow(color: Color.black.opacity(0.6), radius: 2, y: 1)
    }
}

private struct PlayerSpecBadgeHostView: View {
    @ObservedObject var statsStore: PlayerMediaStatsStore
    let currentItem: EmbyItem

    var body: some View {
        let stats = statsStore.kernelStats
        HStack(spacing: 6) {
            badge(stats.is_hw_accelerated ? "HW" : "SW")
            badge(PlayerMediaSpecFormatter.videoCodecString(stats: stats, currentItem: currentItem))
            badge(PlayerMediaSpecFormatter.dynamicRangeString(stats: stats))
            badge(PlayerMediaSpecFormatter.resolutionString(stats: stats, currentItem: currentItem))
            badge(PlayerMediaSpecFormatter.fpsString(stats: stats))
            if let br = PlayerMediaSpecFormatter.bitrateString(stats: stats, currentItem: currentItem) {
                badge(br)
            }
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.94))
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Color(red: 0.05, green: 0.055, blue: 0.07).opacity(0.68))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6)
            )
    }
}

private struct PlayerTimelineClockSectionView: View {
    @ObservedObject var clockStore: PlayerTimelineClockStore
    let previewEngine: PlayerTimelinePreviewEngine
    let accentColor: Color
    @Binding var showRemainingTime: Bool
    let formatTime: (Double) -> String
    let onScrubbingChanged: (Bool) -> Void
    let onCommitSeek: (Double) -> Void

    @State private var isScrubbing: Bool = false
    @State private var scrubTime: Double = 0

    var body: some View {
        let displayedTime = isScrubbing ? scrubTime : clockStore.currentTime
        HStack(spacing: 12) {
            Text(formatTime(displayedTime))
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.95))
                .frame(minWidth: 48, alignment: .leading)

            PlayerTimelineScrubberView(
                currentTime: clockStore.currentTime,
                bufferedAheadSeconds: clockStore.bufferedAheadSeconds,
                duration: clockStore.duration,
                accentColor: accentColor,
                previewEngine: previewEngine,
                isScrubbing: $isScrubbing,
                scrubTime: $scrubTime,
                formatTime: formatTime,
                onScrubbingChanged: onScrubbingChanged,
                onCommitSeek: onCommitSeek
            )

            Button { showRemainingTime.toggle() } label: {
                Text(showRemainingTime ? "-\(formatTime(max(0, clockStore.duration - displayedTime)))" : formatTime(clockStore.duration))
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.95))
                    .frame(minWidth: 48, minHeight: 24, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t("player.hud.toggle_time_display", "切换显示总时长 / 剩余时长"))
        }
    }
}

private struct PlayerBottomControlBarView<
    AudioMenu: View,
    SubtitleMenu: View,
    SpeedMenu: View,
    MoreMenu: View
>: View {
    let clockStore: PlayerTimelineClockStore
    let statsStore: PlayerMediaStatsStore
    let previewEngine: PlayerTimelinePreviewEngine
    let currentItem: EmbyItem
    let canPlayPreviousEpisode: Bool
    let canPlayNextEpisode: Bool
    let isPlaying: Bool
    let enableHardwareDecode: Bool
    let activeLineName: String
    let subtitleTooltip: String
    @Binding var showRemainingTime: Bool
    @Binding var volume: Float
    @Binding var isMuted: Bool
    @Binding var colorPipelineState: PlayerColorPipelineState
    @Binding var showDetailedStatsHUD: Bool
    let accentColor: Color
    let onAdjacentEpisode: (Int) -> Void
    let onSeekRelative: (Double) -> Void
    let onTogglePlayPause: () -> Void
    let onScrubbingChanged: (Bool) -> Void
    let onCommitSeek: (Double) -> Void
    let onToggleMute: () -> Void
    let onVolumeChanged: (Float) -> Void
    let onVolumeDragStateChanged: (Bool) -> Void
    let onToggleHardwareDecode: () -> Void
    let onSwitchLine: () -> Void
    let onOpenMediaInfo: () -> Void
    let formatTime: (Double) -> String
    @ViewBuilder let audioMenu: () -> AudioMenu
    @ViewBuilder let subtitleMenu: () -> SubtitleMenu
    @ViewBuilder let speedMenu: () -> SpeedMenu
    @ViewBuilder let moreMenu: () -> MoreMenu

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PlayerSpecBadgeHostView(statsStore: statsStore, currentItem: currentItem)
                .padding(.leading, 14)
                .padding(.bottom, 8)

            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    PlayerConsoleIconButton(
                        systemImage: "backward.end.fill",
                        fontSize: 13.5,
                        size: 28,
                        isDisabled: !canPlayPreviousEpisode,
                        tooltip: L10n.t("player.hud.previous_episode", "上一集")
                    ) {
                        onAdjacentEpisode(-1)
                    }

                    PlayerConsoleIconButton(
                        systemImage: "gobackward.10",
                        fontSize: 14.5,
                        size: 28,
                        tooltip: L10n.t("player.hud.rewind_10s", "快退 10 秒")
                    ) {
                        onSeekRelative(-10)
                    }

                    PlayerConsoleIconButton(
                        systemImage: isPlaying ? "pause.fill" : "play.fill",
                        fontSize: 16,
                        fontWeight: .bold,
                        size: 30,
                        prominent: true,
                        tooltip: isPlaying ? L10n.t("player.hud.pause", "暂停 (空格)") : L10n.t("player.hud.play", "播放 (空格)")
                    ) {
                        onTogglePlayPause()
                    }

                    PlayerConsoleIconButton(
                        systemImage: "goforward.10",
                        fontSize: 14.5,
                        size: 28,
                        tooltip: L10n.t("player.hud.forward_10s", "快进 10 秒")
                    ) {
                        onSeekRelative(10)
                    }

                    PlayerConsoleIconButton(
                        systemImage: "forward.end.fill",
                        fontSize: 13.5,
                        size: 28,
                        isDisabled: !canPlayNextEpisode,
                        tooltip: L10n.t("player.hud.next_episode", "下一集")
                    ) {
                        onAdjacentEpisode(1)
                    }
                }

                PlayerTimelineClockSectionView(
                    clockStore: clockStore,
                    previewEngine: previewEngine,
                    accentColor: accentColor,
                    showRemainingTime: $showRemainingTime,
                    formatTime: formatTime,
                    onScrubbingChanged: onScrubbingChanged,
                    onCommitSeek: onCommitSeek
                )

                HStack(spacing: 7) {
                    PlayerConsoleIconButton(
                        systemImage: isMuted || volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                        fontSize: 13.5,
                        size: 28,
                        tooltip: isMuted ? L10n.t("player.hud.unmute", "取消静音") : L10n.t("player.hud.mute", "静音")
                    ) {
                        onToggleMute()
                    }

                    MiniVolumeSlider(
                        volume: $volume,
                        isMuted: $isMuted,
                        onChange: { v in onVolumeChanged(v) },
                        onDragStateChanged: onVolumeDragStateChanged
                    )
                    .padding(.trailing, 4)

                    PlayerCircleMenu(tooltip: L10n.t("player.tracks.audio", "音频轨道")) {
                        Image(systemName: "waveform")
                            .font(.system(size: 11.5, weight: .semibold))
                    } menuItems: {
                        audioMenu()
                    }

                    PlayerCircleMenu(tooltip: subtitleTooltip) {
                        Image(systemName: "text.justify")
                            .font(.system(size: 11, weight: .semibold))
                    } menuItems: {
                        subtitleMenu()
                    }

                    PlayerDecoderCircleMenu(
                        statsStore: statsStore,
                        currentItem: currentItem,
                        enableHardwareDecode: enableHardwareDecode,
                        activeLineName: activeLineName,
                        accentColor: accentColor,
                        colorPipelineState: $colorPipelineState,
                        superFrameCapable: PerfBudgetGate.allowsSuperFrame() && DKSuperFrameCapability.isDefaultDeviceSupported(),
                        onToggleHardwareDecode: onToggleHardwareDecode,
                        onSwitchLine: onSwitchLine,
                        onOpenMediaInfo: onOpenMediaInfo,
                        showDetailedStatsHUD: $showDetailedStatsHUD
                    )

                    PlayerCircleMenu(tooltip: L10n.t("player.hud.speed", "播放速度")) {
                        Image(systemName: "speedometer")
                            .font(.system(size: 11.5, weight: .semibold))
                    } menuItems: {
                        speedMenu()
                    }

                    PlayerCircleMenu(tooltip: L10n.t("player.hud.more", "更多选项")) {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11.5, weight: .bold))
                    } menuItems: {
                        moreMenu()
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(
                ZStack {
                    PlayerDarkCinemaBlurView(material: .hudWindow, blendingMode: .withinWindow)
                    Color(red: 0.04, green: 0.045, blue: 0.06).opacity(0.46)
                }
            )
            .overlay(
                Rectangle()
                    .fill(Color.white.opacity(0.18))
                    .frame(height: 0.5),
                alignment: .top
            )
            .contentShape(Rectangle())
            .onTapGesture {}
        }
    }
}
