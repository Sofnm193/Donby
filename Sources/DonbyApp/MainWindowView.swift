import SwiftUI
import AppKit
import UniformTypeIdentifiers
import DonbyCore
import DonbyNetwork

public struct MainWindowView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var updater = AppUpdateManager.shared
    @State private var showDelayedResolvePill: Bool = false
    @State private var escapeKeyMonitor: Any? = nil
    @State private var hasMountedServerHome: Bool = false
    @StateObject private var sidebarDragState = SidebarDragState()

    public init() {}

    public var body: some View {
        ZStack(alignment: .bottom) {
            HStack(spacing: 0) {
                if !appState.isSidebarCollapsed {
                    appSidebarView
                        .frame(width: appState.isWindowFullScreen ? 228 : 206)
                        .layoutPriority(1)
                        .background(
                            ZStack {
                                DonbyVisualEffectView(material: .sidebar, blendingMode: .behindWindow)
                                DonbyGlassPalette.sidebar(isLight: appState.isLightMode).opacity(appState.isLightMode ? 0.35 : 0.85)
                            }
                        )
                        .zIndex(2)

                    Rectangle()
                        .fill(DonbyGlassPalette.separator(isLight: appState.isLightMode))
                        .frame(width: 1)
                        .zIndex(2)
                }

                let hasDetail = (appState.currentDetailItem != nil)
                let isShowingServerHome = (appState.openedServerId != nil)
                ZStack(alignment: .topLeading) {
                    ZStack(alignment: .topLeading) {
                        if hasMountedServerHome || isShowingServerHome {
                            EmbyMainView()
                                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .opacity(isShowingServerHome ? 1 : 0)
                                .allowsHitTesting(isShowingServerHome)
                                .accessibilityHidden(!isShowingServerHome)
                        }
                        if !isShowingServerHome {
                            Group {
                                switch appState.selectedTab {
                                case .files:
                                    FilesModuleView()
                                case .servers:
                                    ServerListView()
                                case .iptv:
                                    IPTVModuleView()
                                case .records:
                                    RecordsView()
                                case .downloads:
                                    DownloadsView()
                                case .search:
                                    GlobalSearchView()
                                case .settings:
                                    SettingsView()
                                }
                            }
                            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(DonbyGlassPalette.canvas(isLight: appState.isLightMode))
                    .opacity(hasDetail ? 0 : 1)
                    .allowsHitTesting(!hasDetail)
                    .accessibilityHidden(hasDetail)
                    .onAppear {
                        if appState.openedServerId != nil { hasMountedServerHome = true }
                    }
                    .onChange(of: appState.openedServerId) { newId in
                        if newId != nil { hasMountedServerHome = true }
                    }

                    if let detailItem = appState.currentDetailItem {
                        Group {
                            if detailItem.isBoxSet {
                                SeriesCollectionDetailView(initialItem: detailItem)
                                    .id("series_\(detailItem.id)")
                                    .transition(.opacity)
                            } else {
                                DetailView(
                                    item: detailItem,
                                    preferOfflineFocus: appState.detailOfflineFocusIds.contains(detailItem.id)
                                )
                                .id(detailItem.id)
                                .transition(.opacity)
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(DonbyGlassPalette.canvas(isLight: appState.isLightMode))
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
                .zIndex(0)
            }
            .ignoresSafeArea(.container, edges: .top)

            if showDelayedResolvePill {
                HStack {
                    Spacer()
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L10n.t("main.connectingMedia", "正在连接媒体..."))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Button {
                            appState.cancelPendingPlaybackStart()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                Text(L10n.t("common.cancel", "取消"))
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(appState.isLightMode ? Color.black.opacity(0.06) : Color.white.opacity(0.10))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 7)
                    .donbyLiquidGlassCapsule()
                    .padding(.trailing, 24)
                    .padding(.bottom, 22)
                }
                .transition(.opacity)
                .zIndex(95)
            }

            DonbyToastOverlayView(
                store: appState.toastStore,
                isLightMode: appState.isLightMode
            )
            .zIndex(100)
        }
        .overlay(alignment: .bottomLeading) {
            WatchPartyActiveReturnBanner()
                .padding(.horizontal, 24)
                .padding(.bottom, 22)
        }
        .withWatchPartyGlobalSheets()
        .task(id: appState.isStartingPlayback) {
            if appState.isStartingPlayback {
                showDelayedResolvePill = false
                try? await Task.sleep(nanoseconds: 120_000_000)
                if !Task.isCancelled && appState.isStartingPlayback {
                    withAnimation(.easeOut(duration: 0.14)) {
                        showDelayedResolvePill = true
                    }
                }
            } else {
                showDelayedResolvePill = false
            }
        }
        .onExitCommand {
            _ = handleBrowseEscape()
        }
        .onAppear {
            WatchPartySessionManager.shared.bindAppState(appState)
            if let win = NSApp.windows.first(where: { !($0 is DonbyPlayerWindow) && $0.isVisible }) ?? NSApp.mainWindow {
                appState.isWindowFullScreen = win.styleMask.contains(.fullScreen)
            }
            if let km = escapeKeyMonitor { NSEvent.removeMonitor(km); escapeKeyMonitor = nil }
            escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53 else { return event }
                guard RunLoop.current.currentMode != .eventTracking else { return event }
                guard !(event.window is DonbyPlayerWindow) else { return event }
                guard event.window?.sheetParent == nil, event.window?.attachedSheet == nil, NSApp.modalWindow == nil else { return event }
                guard !(event.window?.firstResponder is NSTextView), !(NSApp.keyWindow?.firstResponder is NSTextView) else { return event }
                let mods = event.modifierFlags.intersection([.command, .control, .option])
                guard mods.isEmpty else { return event }
                return handleBrowseEscape() ? nil : event
            }
        }
        .onDisappear {
            if let km = escapeKeyMonitor { NSEvent.removeMonitor(km); escapeKeyMonitor = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { note in
            guard !(note.object is DonbyPlayerWindow) else { return }
            appState.isWindowFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            guard !(note.object is DonbyPlayerWindow) else { return }
            appState.isWindowFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { note in
            guard !(note.object is DonbyPlayerWindow) else { return }
            appState.isWindowFullScreen = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            guard !(note.object is DonbyPlayerWindow) else { return }
            appState.isWindowFullScreen = false
        }
        .sheet(item: $appState.serverEditorRequest) { req in
            ServerConfigSheet(existingServer: req.existingServer, preferredType: req.preferredType)
                .environmentObject(appState)
                .preferredColorScheme(appState.colorScheme)
                .tint(appState.accentColor)
        }
        .sheet(item: $appState.linePickerServer) { server in
            ServerLinePickSheet(serverId: server.id)
                .environmentObject(appState)
                .preferredColorScheme(appState.colorScheme)
                .tint(appState.accentColor)
        }
        .sheet(item: $appState.activePersonSheet) { target in
            PersonDetailSheet(target: target)
                .environmentObject(appState)
                .preferredColorScheme(appState.colorScheme)
                .tint(appState.accentColor)
        }
        .donbyExtensionSheets()
        .sheet(isPresented: $appState.showLogViewer) {
            LogViewerSheet()
                .environmentObject(appState)
                .preferredColorScheme(appState.colorScheme)
                .tint(appState.accentColor)
        }
        .sheet(isPresented: $updater.showUpdatePromptSheet) {
            AppUpdatePromptSheet(
                updater: updater,
                isLightMode: appState.isLightMode,
                accentColor: appState.accentColor,
                accentTextColor: appState.accentTextColor,
                onOpenAboutTab: {
                    updater.showUpdatePromptSheet = false
                    appState.preferredSettingsTabRaw = "关于"
                    appState.selectSidebarModule(.settings)
                }
            )
            .preferredColorScheme(appState.colorScheme)
            .tint(appState.accentColor)
        }
    }

    private func handleBrowseEscape() -> Bool {
        guard !(NSApp.keyWindow is DonbyPlayerWindow) else { return false }
        if appState.isStartingPlayback {
            appState.cancelPendingPlaybackStart()
            return true
        } else if !appState.detailStack.isEmpty {
            appState.popDetail()
            return true
        } else if appState.selectedLibrary != nil {
            appState.selectedLibrary = nil
            return true
        } else if appState.browsingFolder != nil {
            appState.browsingFolder = nil
            return true
        }
        return false
    }

    private var watchTogetherSidebarButton: some View {
        Button {
            WatchPartySessionManager.shared.bindAppState(appState)
            WatchPartySessionManager.shared.openLobby(tab: .join, server: appState.activeServer)
        } label: {
            DonbyToolbarCircleView(systemName: "person.2")
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .focusable(false)
        .help(L10n.t("watchparty.entry.watch_together", "Watch Together"))
    }

    private var appSidebarView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if appState.isWindowFullScreen {
                    Text("Donby")
                        .font(.system(size: 14.5, weight: .bold, design: .rounded))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode).opacity(0.88))
                        .padding(.leading, 16)
                        .padding(.top, 4)
                }
                Spacer()
                watchTogetherSidebarButton
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        appState.isSidebarCollapsed = true
                    }
                } label: {
                    DonbyToolbarCircleView(systemName: "sidebar.left")
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .focusable(false)
                .padding(.trailing, 12)
            }
            .frame(height: appState.isWindowFullScreen ? 46 : 52)

            let visibleServers = appState.servers.filter { !appState.hideEncryptedServers || !$0.isEncrypted }

            GeometryReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        if !visibleServers.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(visibleServers) { server in
                                    SidebarServerItemButton(
                                        server: server,
                                        dragState: sidebarDragState
                                    )
                                }
                            }
                            .coordinateSpace(name: SidebarDragLayout.serverCoordinateSpace)
                            .padding(.horizontal, 12)
                            .padding(.top, 4)
                            .zIndex(sidebarDragState.isAnyServerVisualActive ? 2 : 0)

                            Rectangle()
                                .fill(DonbyGlassPalette.separator(isLight: appState.isLightMode))
                                .frame(height: 1)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(appState.orderedSidebarTabs.filter { $0 != .settings }) { tab in
                                let isSelected = (appState.openedServerId == nil && appState.currentDetailItem == nil && appState.selectedTab == tab)
                                SidebarTabItemButton(
                                    tab: tab,
                                    isSelected: isSelected,
                                    dragState: sidebarDragState
                                )
                            }
                        }
                        .coordinateSpace(name: SidebarDragLayout.tabCoordinateSpace)
                        .padding(.horizontal, 12)
                        .padding(.top, visibleServers.isEmpty ? 4 : 0)
                        .zIndex(sidebarDragState.isAnyTabVisualActive ? 2 : 0)

                        Spacer(minLength: 12)

                        SidebarTabItemButton(
                            tab: .settings,
                            isSelected: (appState.openedServerId == nil && appState.currentDetailItem == nil && appState.selectedTab == .settings),
                            dragState: sidebarDragState
                        )
                        .padding(.horizontal, 12)
                        .padding(.bottom, 16)
                    }
                    .frame(minHeight: proxy.size.height, alignment: .top)
                }
            }
        }
        .onDisappear {
            sidebarDragState.endDragImmediately()
        }
    }
}

// MARK: - Sidebar Item Helpers
private struct SidebarTabItemButton: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var updater = AppUpdateManager.shared
    let tab: MainNavigationTab
    let isSelected: Bool
    @ObservedObject var dragState: SidebarDragState
    @State private var isHovered: Bool = false

    private var isPinned: Bool {
        appState.isSidebarTabPinned(tab)
    }

    private var dragTarget: SidebarDragTarget { .tab(tab) }

    var body: some View {
        let isLifted = dragState.isRowLifted(dragTarget)
        let isElevated = dragState.isVisualElevated(dragTarget)
        Button {
            guard !dragState.shouldSuppressTap else { return }
            appState.selectSidebarModule(tab)
        } label: {
            HStack(spacing: 11) {
                let iconFg = isSelected
                    ? (appState.isMonochromeTheme ? Color.white : appState.accentTextColor)
                    : ((isHovered && !dragState.isAnyDragging) || isLifted
                        ? DonbyGlassPalette.primaryText(isLight: appState.isLightMode)
                        : DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                Image(systemName: tab.icon)
                    .font(.system(size: 14.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(iconFg)
                    .frame(width: 20, alignment: .center)

                Text(tab.title)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? (appState.isMonochromeTheme ? .white : appState.accentTextColor) : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

                Spacer()

                if tab == .settings && updater.availableRelease != nil {
                    Circle()
                        .fill(isSelected ? (appState.isMonochromeTheme ? .white : appState.accentTextColor) : appState.accentColor)
                        .frame(width: 7, height: 7)
                }

                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(
                            isSelected
                                ? (appState.isMonochromeTheme ? Color.white.opacity(0.85) : appState.accentTextColor.opacity(0.85))
                                : DonbyGlassPalette.secondaryText(isLight: appState.isLightMode).opacity(0.72)
                        )
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(
                SidebarRowBackground(
                    isSelected: isSelected,
                    isHovered: isHovered,
                    isLifted: isLifted,
                    isAnyDragging: dragState.isAnyDragging,
                    isLightMode: appState.isLightMode,
                    isMonochromeTheme: appState.isMonochromeTheme,
                    accentColor: appState.accentColor
                )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button {
                appState.toggleSidebarTabPin(tab)
            } label: {
                Label(isPinned ? L10n.t("sidebar.unpin", "取消置顶") : L10n.t("sidebar.pin", "置顶"), systemImage: isPinned ? "pin.slash" : "pin")
            }
            if appState.hasCustomSidebarTabLayout {
                Divider()
                Button {
                    appState.resetSidebarTabLayout()
                } label: {
                    Label(L10n.t("sidebar.resetOrder", "恢复默认顺序"), systemImage: "arrow.counterclockwise")
                }
            }
        }
        .offset(y: dragState.compensationOffset(for: dragTarget))
        .offset(y: dragState.rawOffset(for: dragTarget))
        .zIndex(isElevated ? 10 : 0)
        .highPriorityGesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named(SidebarDragLayout.tabCoordinateSpace))
                .onChanged { value in
                    dragState.handleDragChanged(
                        target: dragTarget,
                        translationHeight: value.translation.height,
                        rowPitch: SidebarDragLayout.tabRowPitch,
                        items: appState.orderedSidebarTabs,
                        matches: { $0 == tab },
                        isPinned: { appState.isSidebarTabPinned($0) },
                        onSwapToItem: { targetTab in
                            appState.moveSidebarTab(dragged: tab, toTarget: targetTab, persist: false)
                        },
                        commitPersist: {
                            appState.commitSidebarTabLayoutToDisk()
                        }
                    )
                }
                .onEnded { _ in
                    dragState.handleDragEnded()
                }
        )
    }
}

private struct AppUpdatePromptSheet: View {
    @ObservedObject var updater: AppUpdateManager
    let isLightMode: Bool
    let accentColor: Color
    let accentTextColor: Color
    let onOpenAboutTab: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let release = updater.availableRelease {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.down.app.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(accentColor)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(L10n.f("update.prompt.newVersion", "发现 Donby 新版本 v%@", release.version))
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                            if release.isPrerelease {
                                Text(L10n.t("update.prompt.prerelease", "Pre-release"))
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .foregroundStyle(accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(accentColor.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                        }
                        Text(L10n.f("update.prompt.versionCompare", "当前版本 v%@ -> 最新版本 v%@", AppUpdateManager.currentVersion, release.version))
                            .font(.system(size: 12))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                    }
                    Spacer()
                }

                if !release.body.isEmpty {
                    ScrollView {
                        Text(release.body)
                            .font(.system(size: 12))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                    .padding(12)
                    .background(DonbyGlassPalette.cardBackground(isLight: isLightMode))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                switch updater.state {
                case .downloading(_, let progress, let dlBytes, let totalBytes):
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: progress)
                            .tint(accentColor)
                        HStack {
                            Text(L10n.f("update.prompt.downloading", "正在下载 (%ld%%)", Int(progress * 100)))
                            Spacer()
                            Text("\(ByteCountFormatter.string(fromByteCount: dlBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))")
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                    }
                case .verifying:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.t("update.prompt.verifying", "正在验证更新..."))
                            .font(.system(size: 12))
                    }
                case .installing:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.t("update.prompt.installing", "正在安装更新并重启..."))
                            .font(.system(size: 12))
                    }
                case .error(let msg):
                    Text(msg)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                default:
                    EmptyView()
                }

                HStack(spacing: 10) {
                    Button(L10n.t("update.prompt.skipVersion", "跳过此版本")) {
                        updater.skipVersion(release)
                    }
                    .buttonStyle(.bordered)

                    Button(L10n.t("update.prompt.viewDetails", "查看详情")) {
                        onOpenAboutTab()
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    if case .downloading = updater.state {
                        Button(L10n.t("update.prompt.cancelDownload", "取消下载")) {
                            updater.cancelDownload()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button(L10n.t("update.prompt.remindLater", "稍后提醒")) {
                            updater.showUpdatePromptSheet = false
                        }
                        .buttonStyle(.bordered)

                        Button {
                            updater.startDownloadAndInstall(release)
                        } label: {
                            Text(L10n.t("update.prompt.updateNow", "立即更新"))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(accentTextColor)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(accentColor)
                                .clipShape(Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(updater.isBusy)
                    }
                }
            } else {
                HStack {
                    Spacer()
                    Button(L10n.t("common.close", "关闭")) { updater.showUpdatePromptSheet = false }
                    Spacer()
                }
            }
        }
        .padding(22)
        .frame(width: 460)
        .background(DonbyGlassPalette.canvas(isLight: isLightMode))
    }
}

private struct SidebarServerItemButton: View {
    @EnvironmentObject private var appState: AppState
    let server: EmbyServerConfig
    @ObservedObject var dragState: SidebarDragState
    @State private var isHovered: Bool = false

    private var isServerOpen: Bool {
        appState.openedServerId == server.id
    }

    private var dragTarget: SidebarDragTarget { .server(server.id) }

    var body: some View {
        let isLifted = dragState.isRowLifted(dragTarget)
        let isElevated = dragState.isVisualElevated(dragTarget)
        Button {
            guard !dragState.shouldSuppressTap else { return }
            appState.openServer(server)
        } label: {
            HStack(spacing: 10) {
                ServerIconView(server: server, size: 18)
                    .frame(width: 20, alignment: .center)

                Text(server.sidebarDisplayTitle)
                    .font(.system(size: 13, weight: isServerOpen ? .semibold : .regular))
                    .foregroundStyle(isServerOpen ? (appState.isMonochromeTheme ? .white : appState.accentTextColor) : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .lineLimit(1)

                Spacer()

                if server.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(
                            isServerOpen
                                ? (appState.isMonochromeTheme ? Color.white.opacity(0.85) : appState.accentTextColor.opacity(0.85))
                                : DonbyGlassPalette.secondaryText(isLight: appState.isLightMode).opacity(0.72)
                        )
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(
                SidebarRowBackground(
                    isSelected: isServerOpen,
                    isHovered: isHovered,
                    isLifted: isLifted,
                    isAnyDragging: dragState.isAnyDragging,
                    isLightMode: appState.isLightMode,
                    isMonochromeTheme: appState.isMonochromeTheme,
                    accentColor: appState.accentColor
                )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(server.cardDisplayTitle == server.sidebarDisplayTitle ? server.cardDisplayTitle : "\(server.cardDisplayTitle) · \(server.sidebarDisplayTitle)")
        .contextMenu {
            ServerContextMenuItems(server: server)
        }
        .offset(y: dragState.compensationOffset(for: dragTarget))
        .offset(y: dragState.rawOffset(for: dragTarget))
        .zIndex(isElevated ? 10 : 0)
        .highPriorityGesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named(SidebarDragLayout.serverCoordinateSpace))
                .onChanged { value in
                    let currentVisibleServers = appState.servers.filter { !appState.hideEncryptedServers || !$0.isEncrypted }
                    dragState.handleDragChanged(
                        target: dragTarget,
                        translationHeight: value.translation.height,
                        rowPitch: SidebarDragLayout.serverRowPitch,
                        items: currentVisibleServers,
                        matches: { $0.id == server.id },
                        isPinned: \.isPinned,
                        onSwapToItem: { targetServer in
                            appState.moveServer(draggedId: server.id, toTargetId: targetServer.id, persist: false)
                        },
                        commitPersist: {
                            appState.commitServerOrderToDisk()
                        }
                    )
                }
                .onEnded { _ in
                    dragState.handleDragEnded()
                }
        )
    }
}

struct DonbyToastOverlayView: View {
    @ObservedObject var store: DonbyToastStore
    let isLightMode: Bool

    var body: some View {
        if let toast = store.message {
            ToastBannerView(toast: toast, isLightMode: isLightMode)
                .padding(.bottom, 26)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
