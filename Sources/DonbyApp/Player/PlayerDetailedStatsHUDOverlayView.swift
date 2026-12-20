import SwiftUI
import Combine
import DonbyCore
import DonbyKernelC
import DonbyMetalRenderer

/// Compact, draggable "Honest Stats" HUD overlay for the player surface.
///
/// Strict SwiftUI isolation: this view owns its own `PlayerDetailedStatsHUDStore`
/// (`@StateObject`) and its own 300ms `.default`-mode `Timer.publish` (never `.common` --
/// see docs/agent/modules/player/hud-and-drawers.md invariant #1). Polling only runs
/// while this view is mounted, and `PlayerView.body` never observes this store, so
/// toggling the HUD can never trigger a `PlayerView` re-render.
///
/// Honesty contract: every number shown here comes straight from
/// `DKRenderTelemetrySnapshot` (via `DKMetalTelemetryBridge.snapshot()`) or
/// `DKRuntimeStats`. Nothing is hardcoded, and a bypassed/fallback state is always
/// labeled as such -- never silently rendered as if it were live/active.
struct PlayerDetailedStatsHUDOverlayView: View {
    @ObservedObject var appState: AppState
    let telemetryBox: PlayerTelemetryBox

    @StateObject private var store = PlayerDetailedStatsHUDStore()
    @GestureState private var dragTranslation: CGSize = .zero
    @State private var committedOffset = CGSize(width: 16, height: 16)

    private let pollTimer = Timer.publish(every: 0.3, on: .main, in: .default).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Color.white.opacity(0.12))
            statsBody
                .allowsHitTesting(false)
        }
        .frame(width: 300)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.76))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
        .offset(x: committedOffset.width + dragTranslation.width,
                y: committedOffset.height + dragTranslation.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            telemetryBox.metalTelemetryBridge.isTelemetryEnabled = true
            store.refresh(from: telemetryBox)
        }
        .onDisappear {
            telemetryBox.metalTelemetryBridge.isTelemetryEnabled = false
        }
        .onReceive(pollTimer) { _ in
            store.refresh(from: telemetryBox)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(store.overallHealthColor)
                .frame(width: 7, height: 7)
            Text(L10n.t("player.statsHud.title", "实时渲染统计"))
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.92))
            Spacer()
            Button {
                appState.showDetailedStatsHUD = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.55))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .updating($dragTranslation) { value, state, _ in
                    state = value.translation
                }
                .onEnded { value in
                    committedOffset.width += value.translation.width
                    committedOffset.height += value.translation.height
                }
        )
    }

    private var statsBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            section(L10n.t("player.statsHud.section.display", "显示与帧率")) {
                row("GPU", store.renderSnapshot.gpuName)
                row(L10n.t("player.statsHud.res", "分辨率"), "\(store.renderSnapshot.sourceWidth)x\(store.renderSnapshot.sourceHeight) · \(store.renderSnapshot.metalPixelFormat)")
                row(L10n.t("player.statsHud.edr", "EDR"), store.edrHeadroomLabel)
                row(L10n.t("player.statsHud.display_hz", "显示刷新率"), String(format: "%.0f Hz", store.renderSnapshot.displayRefreshHz))
                row(L10n.t("player.statsHud.fps", "解码/呈现/插帧 FPS"), String(format: "%.1f / %.1f / %.1f", store.renderSnapshot.decodedSourceFPS, store.renderSnapshot.presentedTotalFPS, store.renderSnapshot.interpolatedFPS))
            }
            section(L10n.t("player.statsHud.section.itm", "SDR 转 HDR (ITM v2)")) {
                row(L10n.t("player.statsHud.requested", "请求强度"), String(format: "%.2f", store.renderSnapshot.itmRequestedStrength))
                row(L10n.t("player.statsHud.status", "状态"), store.itmStatusText, color: store.itmDisplayActive ? .green : .white.opacity(0.75))
                row(L10n.t("player.statsHud.executed_frames", "已执行帧数"), "\(store.renderSnapshot.itmExecutedFrames)")
                row(L10n.t("player.statsHud.scene_luminance", "场景亮度"), store.sceneLuminanceLabel)
            }
            section(L10n.t("player.statsHud.section.superFrame", "超帧 (MCFI)")) {
                row(L10n.t("player.statsHud.requested", "请求强度"), "\(store.renderSnapshot.superFrameRequestedMode)")
                row(L10n.t("player.statsHud.status", "状态"), store.superFrameStatusText, color: store.superFrameDisplayActive ? .green : .white.opacity(0.75))
                row(L10n.t("player.statsHud.flow_dispatches", "光流调度次数"), "\(store.renderSnapshot.flowDispatchCount)")
                row(L10n.t("player.statsHud.synth_vs_source", "合成/源帧"), "\(store.renderSnapshot.synthFrameCount) / \(store.renderSnapshot.sourceFrameCount)")
                row(L10n.t("player.statsHud.scene_cuts", "场景切换"), "\(store.renderSnapshot.sceneCutCount)")
                row(L10n.t("player.statsHud.last_alpha", "最后插值 alpha"), store.renderSnapshot.lastAlpha.map { String(format: "%.2f", $0) } ?? "–")
                row("hasValidPair", store.renderSnapshot.hasValidPair ? "true" : "false")
                row(L10n.t("player.statsHud.history_mem", "历史纹理显存"), String(format: "%.1f MB", Double(store.renderSnapshot.historyTextureBytes) / 1_048_576.0))
            }
            section(L10n.t("player.statsHud.section.playback", "解码与管线")) {
                row(L10n.t("player.statsHud.render_path", "渲染路径"), store.renderSnapshot.renderPath)
                row(L10n.t("player.decoder_menu.decode", "解码"), store.hwDecode ? L10n.t("player.decoder.hardware", "硬件解码") : L10n.t("player.decoder.software", "软件解码"))
                row(L10n.t("player.statsHud.codec", "编码"), "\(store.videoCodec) / \(store.audioCodec)")
                row(L10n.t("player.decoder_menu.bitrate", "码率"), String(format: "%.1f mbps", store.bitrateMbps))
                row(L10n.t("player.statsHud.buffered", "缓冲"), String(format: "%.1fs", store.bufferedAheadSec))
                row(L10n.t("player.statsHud.tick_stats", "刷新节拍"), "skip:\(store.renderSnapshot.dedupSkipCount) gap:\(String(format: "%.0f", store.renderSnapshot.maxTickGapMs))ms nilAcq:\(store.renderSnapshot.acqNilCount)")
            }
        }
        .padding(10)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.5))
                .textCase(.uppercase)
            content()
        }
    }

    private func row(_ label: String, _ value: String, color: Color = .white.opacity(0.92)) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.white.opacity(0.55))
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(color)
                .multilineTextAlignment(.trailing)
        }
    }
}
