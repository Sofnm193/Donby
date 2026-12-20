import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyKernelC
import DonbyMetalRenderer

extension PlayerView {
    private func drawerGlassCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        PlayerDrawerGlassCard(content: content)
    }

    private func drawerRowBackground(isSelected: Bool) -> some View {
        PlayerDrawerRowBackground(
            isSelected: isSelected,
            isMonochromeTheme: appState.isMonochromeTheme,
            accentColor: appState.accentColor
        )
    }

    func drawerSelectedAccentTint() -> Color {
        appState.isMonochromeTheme ? .white : appState.accentColor
    }

    func drawerDelayStepButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.90))
                .frame(minWidth: 36, minHeight: 24)
                .padding(.horizontal, 6)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.10))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
                )
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }

    func drawerSegmentedPill<T: Hashable & Identifiable>(
        options: [T],
        selection: T,
        title: @escaping (T) -> String,
        onSelect: @escaping (T) -> Void
    ) -> some View {
        PlayerDrawerSegmentedPill(options: options, selection: selection, title: title, onSelect: onSelect)
    }

    private var availableDrawerTabs: [PlayerDrawerTab] {
        if companionBox.companion?.showsCompanionDrawerTab == true {
            return PlayerDrawerTab.allCases
        }
        return [.playlist, .tracks, .danmaku, .mediaInfo]
    }

    func rightDrawerPanel(tab: PlayerDrawerTab) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top Inspector Header: Full Active Title + Close Button + Primary Icon-Label Tab Strip
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(tab.displayTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    PlayerDrawerCloseButton {
                        withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = nil }
                    }
                }

                PlayerDrawerPrimaryTabBar(
                    tabs: availableDrawerTabs,
                    selection: tab,
                    isMonochromeTheme: appState.isMonochromeTheme,
                    accentColor: appState.accentColor,
                    onSelect: { nextTab in
                        syncVisiblePlaybackStateFromBox()
                        withAnimation(.easeInOut(duration: 0.15)) {
                            activeDrawer = nextTab
                        }
                    }
                )
            }

            ScrollViewReader { scrollProxy in
                ScrollView(showsIndicators: false) {
                    switch tab {
                    case .playlist:
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(session.episodesQueue.enumerated()), id: \.offset) { _, ep in
                                let isCurrent = ep.id == currentItem.id
                                Button { switchToEpisode(ep) } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isCurrent ? "play.circle.fill" : "film")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(isCurrent ? drawerSelectedAccentTint() : .white.opacity(0.55))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(ep.episodeCodeString != nil ? "\(ep.episodeCodeString!) · \(ep.name)" : ep.name)
                                                .font(.system(size: 12.5, weight: isCurrent ? .semibold : .medium))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            if let rt = ep.runtimeMinutesString {
                                                Text(rt).font(.system(size: 11)).foregroundStyle(.white.opacity(0.58))
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 9)
                                    .background(drawerRowBackground(isSelected: isCurrent))
                                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .id(ep.id)
                            }
                        }
                        .onAppear {
                            DispatchQueue.main.async {
                                scrollProxy.scrollTo(currentItem.id, anchor: .center)
                            }
                        }
                        .donbyOnChange(of: currentItem.id) { newId in
                            withAnimation(.easeOut(duration: 0.2)) {
                                scrollProxy.scrollTo(newId, anchor: .center)
                            }
                        }

                    case .tracks:
                    let subOptions = cachedSubtitleOptions
                    let subtitleStatus = activeSubtitleStatus(options: subOptions)
                    VStack(alignment: .leading, spacing: 12) {
                        drawerSegmentedPill(
                            options: TracksDrawerSection.allCases,
                            selection: tracksDrawerSection,
                            title: { $0.displayTitle },
                            onSelect: { tracksDrawerSection = $0 }
                        )

                        PlayerSubtitleStatusCard(
                            status: subtitleStatus,
                            accentTint: drawerSelectedAccentTint()
                        )

                        if tracksDrawerSection == .tracks {
                            let audioOptions = cachedAudioOptions

                            drawerGlassCard {
                                HStack {
                                    Label(L10n.t("player.tracks.audio", "音频轨道"), systemImage: "waveform")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.68))
                                    Spacer()
                                    if !audioOptions.isEmpty {
                                        Text("\(audioOptions.count)")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.45))
                                    }
                                }

                                if audioOptions.isEmpty {
                                    Text(L10n.t("player.tracks.no_audio", "未检测到可用音轨"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(.white.opacity(0.48))
                                        .padding(.vertical, 2)
                                } else {
                                    VStack(spacing: 6) {
                                        ForEach(audioOptions) { option in
                                            let isSel = (activeAudioAVIndex == option.avStreamIndex)
                                            Button {
                                                selectAudioOption(option)
                                            } label: {
                                                HStack(spacing: 8) {
                                                    Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                                                        .font(.system(size: 12.5, weight: .semibold))
                                                        .foregroundStyle(isSel ? drawerSelectedAccentTint() : .white.opacity(0.40))
                                                    Text(option.label)
                                                        .font(.system(size: 12, weight: isSel ? .semibold : .regular))
                                                        .foregroundStyle(.white)
                                                        .lineLimit(1)
                                                    Spacer()
                                                }
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 8)
                                                .background(drawerRowBackground(isSelected: isSel))
                                                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }

                            drawerGlassCard {
                                HStack {
                                    Label(L10n.t("subtitle.primary.title", "主字幕"), systemImage: "captions.bubble.fill")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.68))
                                    Spacer()
                                    Button {
                                        promptLocalExternalSubtitleFile(asSecondary: false)
                                    } label: {
                                        Text(L10n.t("subtitle.primary.load_local", "加载本地..."))
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(drawerSelectedAccentTint())
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.white.opacity(0.08)))
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }

                                VStack(spacing: 6) {
                                    Button {
                                        disableSubtitles(showFeedback: true)
                                    } label: {
                                        let isOff = (activeSubtitleSelection == .off)
                                        HStack(spacing: 8) {
                                            Image(systemName: isOff ? "checkmark.circle.fill" : "circle")
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundStyle(isOff ? drawerSelectedAccentTint() : .white.opacity(0.40))
                                            Text(L10n.t("subtitle.off", "关闭字幕"))
                                                .font(.system(size: 12, weight: isOff ? .semibold : .regular))
                                                .foregroundStyle(.white)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .background(drawerRowBackground(isSelected: isOff))
                                        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    }
                                    .buttonStyle(.plain)

                                    ForEach(subOptions) { option in
                                        let isSel = (activeSubtitleSelection == option.selection)
                                        Button {
                                            selectSubtitleOption(option)
                                        } label: {
                                            HStack(spacing: 8) {
                                                Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                                                    .font(.system(size: 12.5, weight: .semibold))
                                                    .foregroundStyle(isSel ? drawerSelectedAccentTint() : .white.opacity(0.40))
                                                Text(option.label)
                                                    .font(.system(size: 12, weight: isSel ? .semibold : .regular))
                                                    .foregroundStyle(.white)
                                                    .lineLimit(1)
                                                Spacer()
                                                if let badge = option.badge, !badge.isEmpty {
                                                    Text(badge)
                                                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                                        .foregroundStyle(.white.opacity(0.88))
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(Capsule().fill(Color.white.opacity(0.14)))
                                                }
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 8)
                                            .background(drawerRowBackground(isSelected: isSel))
                                            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            drawerGlassCard {
                                Label(L10n.t("subtitle.secondary.title", "双语副字幕"), systemImage: "text.bubble")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.68))

                                ZStack {
                                    HStack(spacing: 8) {
                                        Image(systemName: "captions.bubble")
                                            .font(.system(size: 12))
                                            .foregroundStyle(activeSecondarySubtitleSelection == .off ? .white.opacity(0.55) : drawerSelectedAccentTint())
                                        Text(secondarySubtitleStatusTitle(options: subOptions))
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        Spacer()
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.55))
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 9)
                                    .background(drawerRowBackground(isSelected: activeSecondarySubtitleSelection != .off))
                                    .allowsHitTesting(false)
                                }
                                .overlay {
                                    Menu {
                                        Button(L10n.t("subtitle.secondary.off", "关闭副字幕")) { disableSecondarySubtitle() }
                                        Divider()
                                        ForEach(subOptions) { opt in
                                            Button(opt.label) { selectSecondarySubtitleOption(opt) }
                                        }
                                        Divider()
                                        Button(L10n.t("subtitle.secondary.load_local_file", "加载本地副字幕文件...")) { promptLocalExternalSubtitleFile(asSecondary: true) }
                                    } label: {
                                        Color.clear
                                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                                            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    }
                                    .menuStyle(.button)
                                    .buttonStyle(.plain)
                                    .menuIndicator(.hidden)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                }
                            }
                        } else {
                            PlayerSubtitleStyleDrawerView(
                                appState: appState,
                                hasActivePrimary: activeSubtitleSelection != .off,
                                hasActiveSecondary: activeSecondarySubtitleSelection != .off,
                                hasPlayerHandle: playerHandle != nil,
                                isAutoAligningSubtitle: isAutoAligningSubtitle,
                                lastAutoAlignSummary: lastAutoAlignSummary,
                                lastSubtitleAlignUndo: lastSubtitleAlignUndo,
                                secondarySubtitleTimeScale: secondarySubtitleTimeScale,
                                isSecondaryAlignedToPrimary: isSecondaryAlignedToPrimary,
                                accentTint: drawerSelectedAccentTint(),
                                onAutoAlignAudio: { runAutoAlignAudioToSubtitle() },
                                onAutoAlignDual: { runAutoAlignDualSubtitles() },
                                onUndoAlign: { undoLastSubtitleAlignment() },
                                onResetScale: { resetSecondarySubtitleTimeScale() },
                                onLivePreviewStyle: { preview in
                                    applyKernelSubtitleStyle(styleOverride: preview)
                                },
                                drawerDelayStepButton: { label, action in
                                    AnyView(drawerDelayStepButton(label, action: action))
                                }
                            )
                        }
                    }

                case .mediaInfo:
                    PlayerMediaInfoDrawerContentView(
                        telemetry: telemetry,
                        colorPipelineState: colorPipelineState,
                        isLocalOrOfflineMedia: currentResource.isLocalOrOfflineMedia,
                        isTurboActive: activeTurboHandle != nil,
                        connectionBudget: appState.effectiveConnectionBudget(for: session.server),
                        activeLineName: session.server.activeLineName,
                        onExportDiagnostics: { exportRedactedDiagnostics() },
                        onShowLogs: { showLogSheet = true }
                    )

                case .danmaku:
                    DanmakuPlayerDrawerView(
                        controller: danmakuController,
                        server: resolvedServer,
                        currentItem: currentItem,
                        currentMediaSource: currentResource.mediaSource,
                        accentTint: drawerSelectedAccentTint()
                    )

                case .watchParty:
                    watchPartyDrawerContent
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 336)
        .frame(maxHeight: .infinity)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(red: 0.06, green: 0.065, blue: 0.08).opacity(0.92))
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: Color.black.opacity(0.42), radius: 22, x: -4, y: 8)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture {}
        .padding(.top, showControls ? 68 : 14)
        .padding(.bottom, (showControls && bottomControlBarHeight > 0) ? (bottomControlBarHeight + 8) : 14)
        .padding(.trailing, 14)
    }

    func osdInfoRow(_ key: String, _ val: String) -> some View {
        HStack {
            Text(key).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.6))
            Spacer()
            Text(val).font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(.white).lineLimit(1)
        }
        .padding(.vertical, 3)
    }
}

private struct PlayerMediaInfoDrawerContentView: View {
    @ObservedObject var telemetry: PlayerHUDTelemetry
    let colorPipelineState: PlayerColorPipelineState
    let isLocalOrOfflineMedia: Bool
    let isTurboActive: Bool
    let connectionBudget: Int
    let activeLineName: String
    let onExportDiagnostics: () -> Void
    let onShowLogs: () -> Void

    var body: some View {
        let stats = telemetry.kernelStats
        VStack(alignment: .leading, spacing: 10) {
            PlayerDrawerGlassCard {
                mediaInfoRow(L10n.t("player.media_info.decode_mode", "解码方式"), stats.is_hw_accelerated ? L10n.t("player.decoder.hardware", "硬件解码") : L10n.t("player.decoder.software", "软件解码"))
                mediaInfoRow(L10n.t("player.media_info.dynamic_range", "动态范围"), stats.is_dolby_vision ? "Dolby Vision" : (stats.is_hdr ? "HDR10" : "SDR"))
                mediaInfoRow(L10n.t("player.media_info.color_management", "色彩管理"), colorPipelineState.drawerSummary, allowWrap: true)
                mediaInfoRow(L10n.t("player.superFrame.title", "超帧"), L10n.t(colorPipelineState.superFrameMode.localizationKey, colorPipelineState.superFrameMode.defaultChineseTitle))
                if !isLocalOrOfflineMedia {
                    mediaInfoRow(L10n.t("player.media_info.current_rate", "当前速率"), String(format: "%.1f MB/s", max(0.0, telemetry.displayDownloadSpeedMBs)))
                }
                mediaInfoRow(L10n.t("player.media_info.buffered_ahead", "缓冲时长"), L10n.f("player.media_info.buffered_ahead_value", "+%.1f 秒", telemetry.bufferedAheadSeconds))
                mediaInfoRow(L10n.t("player.media_info.read_ahead_cache", "预读缓存"), "\(stats.cached_bytes / 1024 / 1024) MB")
                mediaInfoRow(
                    L10n.t("player.media_info.load_mode", "加载方式"),
                    isLocalOrOfflineMedia
                        ? L10n.t("player.media_info.load_mode.local_offline", "本地离线文件")
                        : (isTurboActive ? L10n.f("player.media_info.load_mode.multithread", "多线程并发 (%lld 线程)", Int(connectionBudget)) : L10n.t("player.media_info.load_mode.sequential", "顺序读取"))
                )
                mediaInfoRow(L10n.t("player.media_info.resolution", "分辨率"), "\(stats.width) × \(stats.height)")
                mediaInfoRow(L10n.t("player.media_info.frame_rate", "帧率"), String(format: "%.3f fps", stats.fps))
                mediaInfoRow(L10n.t("player.media_info.video_codec", "视频编码"), PlayerView.cString(from: stats.video_codec))
                mediaInfoRow(L10n.t("player.media_info.audio_codec", "音频编码"), PlayerView.cString(from: stats.audio_codec))
                mediaInfoRow(L10n.t("player.media_info.playback_line", "播放线路"), activeLineName)
            }

            Button {
                onExportDiagnostics()
            } label: {
                HStack {
                    Image(systemName: "doc.on.clipboard")
                    Text(L10n.t("player.media_info.copy_diagnostics", "复制脱敏诊断报告"))
                    Spacer()
                    Image(systemName: "checkmark.shield").font(.system(size: 11)).foregroundStyle(.green)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6)
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                onShowLogs()
            } label: {
                HStack {
                    Image(systemName: "terminal")
                    Text(L10n.t("player.media_info.view_logs", "查看运行日志 (快捷键 L)"))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.86))
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6)
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    private func mediaInfoRow(_ title: String, _ value: String, allowWrap: Bool = false) -> some View {
        HStack(alignment: allowWrap ? .firstTextBaseline : .center) {
            Text(title).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.6))
            Spacer(minLength: 10)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(allowWrap ? 2 : 1)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: allowWrap)
                .help(value)
        }
        .padding(.vertical, 3)
    }
}

struct PlayerDrawerCloseButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(isHovered ? 0.96 : 0.78))
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.white.opacity(isHovered ? 0.16 : 0.08)))
                .overlay(Circle().strokeBorder(Color.white.opacity(isHovered ? 0.24 : 0.14), lineWidth: 0.6))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("player.drawer.close_panel", "关闭面板"))
        .onHover { isHovered = $0 }
    }
}

struct PlayerDrawerPrimaryTabBar: View {
    let tabs: [PlayerDrawerTab]
    let selection: PlayerDrawerTab
    let isMonochromeTheme: Bool
    let accentColor: Color
    let onSelect: (PlayerDrawerTab) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(tabs) { tab in
                PlayerDrawerPrimaryTabItem(
                    tab: tab,
                    isSelected: tab == selection,
                    isMonochromeTheme: isMonochromeTheme,
                    accentColor: accentColor,
                    onSelect: { onSelect(tab) }
                )
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.white.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.65)
        )
    }
}

private struct PlayerDrawerPrimaryTabItem: View {
    let tab: PlayerDrawerTab
    let isSelected: Bool
    let isMonochromeTheme: Bool
    let accentColor: Color
    let onSelect: () -> Void
    @State private var isHovered = false

    var body: some View {
        let iconColor: Color = {
            if isSelected { return isMonochromeTheme ? .white : accentColor }
            return isHovered ? .white.opacity(0.88) : .white.opacity(0.56)
        }()
        let labelColor: Color = {
            if isSelected { return .white }
            return isHovered ? .white.opacity(0.88) : .white.opacity(0.56)
        }()
        let fillColor: Color = {
            if isSelected {
                return isMonochromeTheme ? Color.white.opacity(0.18) : accentColor.opacity(0.22)
            }
            return isHovered ? Color.white.opacity(0.07) : .clear
        }()
        let strokeColor: Color = {
            if isSelected {
                return isMonochromeTheme ? Color.white.opacity(0.30) : accentColor.opacity(0.52)
            }
            return .clear
        }()

        Button(action: onSelect) {
            VStack(spacing: 3) {
                Image(systemName: isSelected ? tab.activeSystemImage : tab.systemImage)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(iconColor)
                    .frame(height: 14)

                Text(tab.shortTitle)
                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(labelColor)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 2)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fillColor))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(strokeColor, lineWidth: 0.75))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tab.displayTitle)
        .onHover { isHovered = $0 }
    }
}

struct PlayerDrawerSegmentedPill<T: Hashable & Identifiable>: View {
    let options: [T]
    let selection: T
    let title: (T) -> String
    let onSelect: (T) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options) { option in
                let isSelected = (option == selection)
                let labelText = title(option)
                let fgColor: Color = isSelected ? .white : Color.white.opacity(0.62)
                let fillColor: Color = isSelected ? Color.white.opacity(0.18) : .clear
                let strokeColor: Color = isSelected ? Color.white.opacity(0.18) : .clear
                Button {
                    onSelect(option)
                } label: {
                    Text(labelText)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(fgColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .background(Capsule(style: .continuous).fill(fillColor))
                        .overlay(Capsule(style: .continuous).strokeBorder(strokeColor, lineWidth: 0.6))
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            Capsule(style: .continuous)
                .fill(Color.white.opacity(0.06))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.6)
        )
    }
}

struct PlayerSubtitleStatusCard: View {
    let status: ActiveSubtitleStatus
    let accentTint: Color

    var body: some View {
        PlayerDrawerGlassCard {
            HStack(spacing: 8) {
                Label(L10n.t("subtitle.status.title", "当前字幕状态"), systemImage: status.isActive ? "captions.bubble.fill" : "captions.bubble")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.68))
                Spacer()
                Text(status.modeBadgeText)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(status.isActive ? accentTint : .white.opacity(0.55))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(status.isActive ? accentTint.opacity(0.16) : Color.white.opacity(0.08))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(status.isActive ? accentTint.opacity(0.32) : Color.white.opacity(0.10), lineWidth: 0.6)
                    )
            }

            switch status {
            case .off:
                Text(L10n.t("subtitle.status.none", "当前未开启字幕"))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.50))
                    .padding(.vertical, 1)

            case .single(let track), .singleBilingual(let track):
                trackSummaryRow(role: L10n.t("subtitle.role.primary", "主"), track: track, isPrimary: true)

            case .secondaryOnly(let track):
                trackSummaryRow(role: L10n.t("subtitle.role.secondary", "副"), track: track, isPrimary: false)

            case .dualSynthesized(let primary, let secondary, _, _):
                VStack(alignment: .leading, spacing: 6) {
                    trackSummaryRow(role: L10n.t("subtitle.role.primary", "主"), track: primary, isPrimary: true)
                    trackSummaryRow(role: L10n.t("subtitle.role.secondary", "副"), track: secondary, isPrimary: false)
                    if let caption = status.synthesisCaption {
                        Text(caption)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.50))
                            .padding(.top, 1)
                    }
                }
            }
        }
    }

    private func trackSummaryRow(role: String, track: ActiveSubtitleTrackSummary, isPrimary: Bool) -> some View {
        HStack(spacing: 7) {
            Text(role)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(isPrimary ? accentTint : .white.opacity(0.75))
                .frame(width: 20, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isPrimary ? accentTint.opacity(0.18) : Color.white.opacity(0.10))
                )
            Text(track.label)
                .font(.system(size: 12, weight: isPrimary ? .semibold : .medium))
                .foregroundStyle(isPrimary ? .white : .white.opacity(0.88))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let badge = track.badge, !badge.isEmpty {
                Text(badge)
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.84))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.13)))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.6)
        )
        .help(track.displayTitle)
    }
}
