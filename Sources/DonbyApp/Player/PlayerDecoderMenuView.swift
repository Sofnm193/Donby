import SwiftUI
import DonbyCore
import DonbyKernelC

private struct PlayerDecoderCircleVisual: View {
    let accentColor: Color
    let isColorModified: Bool
    let hoverBox: DonbyMenuHoverBox
    @State private var isHovered = false

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    isColorModified
                        ? accentColor.opacity(isHovered ? 0.28 : 0.16)
                        : Color.white.opacity(isHovered ? 0.18 : 0.0)
                )
            Circle()
                .strokeBorder(
                    isColorModified
                        ? accentColor.opacity(isHovered ? 1.0 : 0.92)
                        : Color.white.opacity(isHovered ? 0.95 : 0.72),
                    lineWidth: isColorModified ? 1.3 : 1.15
                )
            Text("D")
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .foregroundStyle(
                    isColorModified
                        ? accentColor
                        : Color.white.opacity(isHovered ? 1.0 : 0.92)
                )
        }
        .frame(width: 26, height: 26)
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .animation(.easeOut(duration: 0.16), value: isColorModified)
        .onAppear {
            hoverBox.onHoverChange = { isHovered = $0 }
            isHovered = hoverBox.isHovered
        }
    }
}

struct PlayerDecoderCircleMenu: View {
    @ObservedObject var statsStore: PlayerMediaStatsStore
    let currentItem: EmbyItem
    let enableHardwareDecode: Bool
    let activeLineName: String
    let accentColor: Color
    @Binding var colorPipelineState: PlayerColorPipelineState
    let superFrameCapable: Bool
    let onToggleHardwareDecode: () -> Void
    let onSwitchLine: () -> Void
    let onOpenMediaInfo: () -> Void
    @Binding var showDetailedStatsHUD: Bool
    @State private var hoverBox = DonbyMenuHoverBox()

    var body: some View {
        let stats = statsStore.kernelStats
        let isColorModified = !colorPipelineState.isDefault
        let tooltip = isColorModified
            ? L10n.f("player.decoder_menu.title_with_color", "解码与显示信息 · 色彩管理: %@", String(describing: colorPipelineState.drawerSummary))
            : L10n.t("player.decoder_menu.title", "解码与显示信息")

        ZStack {
            PlayerDecoderCircleVisual(
                accentColor: accentColor,
                isColorModified: isColorModified,
                hoverBox: hoverBox
            )
            .allowsHitTesting(false)

            Menu {
                Section(L10n.t("player.decoder_menu.media_info", "媒体信息")) {
                    Text(L10n.f("player.decoder_menu.decode", "解码: %@", stats.is_hw_accelerated ? L10n.t("player.decoder.hardware", "硬件解码") : L10n.t("player.decoder.software", "软件解码")))
                    Text(L10n.f("player.decoder_menu.dynamic_range", "动态范围: %@", stats.is_dolby_vision ? "Dolby Vision" : (stats.is_hdr ? "HDR10" : "SDR")))
                    Text(L10n.f("player.decoder_menu.resolution", "分辨率: %@", String(describing: PlayerMediaSpecFormatter.resolutionString(stats: stats, currentItem: currentItem))))
                    Text(L10n.f("player.decoder_menu.frame_rate", "帧率: %@", String(describing: PlayerMediaSpecFormatter.fpsString(stats: stats))))
                    if let br = PlayerMediaSpecFormatter.bitrateString(stats: stats, currentItem: currentItem) {
                        Text(L10n.f("player.decoder_menu.bitrate", "码率: %@", String(describing: br)))
                    }
                    Button {
                        showDetailedStatsHUD.toggle()
                    } label: {
                        if showDetailedStatsHUD {
                            Label(L10n.t("player.statsHud.toggle", "详细统计信息 HUD (I)"), systemImage: "checkmark")
                        } else {
                            Text(L10n.t("player.statsHud.toggle", "详细统计信息 HUD (I)"))
                        }
                    }
                }
                Divider()
                Section(L10n.t("player.decoder_menu.decode_and_line", "解码与线路")) {
                    Button(enableHardwareDecode ? L10n.t("player.decoder_menu.use_software", "切换为软件解码") : L10n.t("player.decoder_menu.use_hardware", "启用硬件解码")) {
                        onToggleHardwareDecode()
                    }
                    Button(L10n.f("player.decoder_menu.switch_line", "切换播放线路 (%@)...", String(describing: activeLineName))) {
                        onSwitchLine()
                    }
                }
                Divider()
                Section(L10n.t("player.media_info.color_management", "色彩管理")) {
                    dynamicRangeSubmenu(stats: stats)
                    dynamicRangeBoostSubmenu
                    superFrameSubmenu
                    colorModeSubmenu
                    textureSubmenu
                    if isColorModified {
                        Button(L10n.t("player.decoder_menu.reset_color", "恢复默认色彩")) {
                            colorPipelineState.resetToDefault()
                        }
                    }
                }
                Divider()
                Button(L10n.t("player.decoder_menu.view_details", "查看详细流媒体参数...")) {
                    onOpenMediaInfo()
                }
            } label: {
                Color.clear
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(width: 26, height: 26)
            .contentShape(Circle())
            .onHover { hoverBox.setHovered($0) }
        }
        .frame(width: 26, height: 26)
        .help(tooltip)
    }

    @ViewBuilder
    private func dynamicRangeSubmenu(stats: DKRuntimeStats) -> some View {
        Menu(L10n.f("player.decoder_menu.dynamic_range_menu", "动态范围 (%@)", String(describing: colorPipelineState.dynamicRange.displayTitle))) {
            ForEach(PlayerDynamicRangeTarget.allCases) { target in
                let isAvailable = PlayerColorPipelineState.isDynamicRangeTargetAvailable(
                    target,
                    isDolbyVision: stats.is_dolby_vision,
                    isHDR: stats.is_hdr
                )
                Button {
                    colorPipelineState.dynamicRange = target
                } label: {
                    menuOptionLabel(
                        target.displayTitle,
                        isSelected: colorPipelineState.dynamicRange == target
                    )
                }
                .disabled(!isAvailable)
            }
        }
    }

    @ViewBuilder
    private var dynamicRangeBoostSubmenu: some View {
        Menu(L10n.f("player.decoder_menu.dynamic_range_boost_menu", "动态范围提升 (%@)", String(describing: colorPipelineState.dynamicRangeBoost.displayTitle))) {
            ForEach(PlayerDynamicRangeBoost.allCases) { level in
                Button {
                    colorPipelineState.dynamicRangeBoost = level
                } label: {
                    menuOptionLabel(
                        level.displayTitle,
                        isSelected: colorPipelineState.dynamicRangeBoost == level
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var superFrameSubmenu: some View {
        Menu(L10n.t("player.superFrame.title", "超帧")) {
            if !superFrameCapable {
                Text(L10n.t("player.superFrame.unavailable", "当前设备不支持超帧"))
            }
            ForEach(PlayerSuperFrameMode.allCases, id: \.self) { mode in
                Button {
                    colorPipelineState.superFrameMode = mode
                } label: {
                    menuOptionLabel(
                        superFrameModeTitle(mode),
                        isSelected: colorPipelineState.superFrameMode == mode
                    )
                }
                .disabled(!superFrameCapable)
            }
        }
    }

    private func superFrameModeTitle(_ mode: PlayerSuperFrameMode) -> String {
        L10n.t(mode.localizationKey, mode.defaultChineseTitle)
    }

    @ViewBuilder
    private var colorModeSubmenu: some View {
        Menu(L10n.f("player.decoder_menu.color_mode_menu", "色彩模式 (%@)", String(describing: colorPipelineState.colorMode.displayTitle))) {
            ForEach(PlayerColorMode.allCases) { mode in
                Button {
                    colorPipelineState.colorMode = mode
                } label: {
                    menuOptionLabel(
                        mode.displayTitle,
                        isSelected: colorPipelineState.colorMode == mode
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var textureSubmenu: some View {
        Menu(L10n.f("player.decoder_menu.texture_menu", "画面纹理 (%@)", String(describing: colorPipelineState.textureMenuValueTitle))) {
            ForEach(PlayerTextureMode.allCases) { mode in
                Button {
                    colorPipelineState.textureMode = mode
                } label: {
                    menuOptionLabel(
                        mode.displayTitle,
                        isSelected: colorPipelineState.textureMode == mode
                    )
                }
            }
            Divider()
            Section(L10n.t("player.decoder_menu.texture_strength", "纹理强度")) {
                ForEach(PlayerTextureStrength.allCases) { strength in
                    Button {
                        colorPipelineState.textureStrength = strength
                    } label: {
                        menuOptionLabel(
                            strength.displayTitle,
                            isSelected: colorPipelineState.textureStrength == strength
                        )
                    }
                    .disabled(colorPipelineState.textureMode == .off)
                }
            }
        }
    }

    @ViewBuilder
    private func menuOptionLabel(_ title: String, isSelected: Bool) -> some View {
        if isSelected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
}
