import SwiftUI
import AppKit
import DonbyCore

enum SidebarDragLayout {
    static let serverCoordinateSpace = "donby.sidebar.serverList"
    static let tabCoordinateSpace = "donby.sidebar.tabList"
    static let serverRowPitch: CGFloat = 36
    static let tabRowPitch: CGFloat = 38
    static let dragSpring = Animation.spring(response: 0.22, dampingFraction: 0.86)
}

enum SidebarDragTarget: Equatable {
    case server(UUID)
    case tab(MainNavigationTab)
}

@MainActor
final class SidebarDragState: ObservableObject {
    @Published var activeTarget: SidebarDragTarget? = nil
    @Published var visualTarget: SidebarDragTarget? = nil
    @Published var isLifted: Bool = false
    @Published var rawOffsetY: CGFloat = 0
    @Published var compensationOffsetY: CGFloat = 0

    private var initialIndex: Int = 0
    private var currentIndex: Int = 0
    private var zoneStartIndex: Int = 0
    private var zoneEndIndex: Int = 0
    private var didReorder: Bool = false
    private var lastDragEndedAt: Date = .distantPast
    private var pendingCommitAction: (() -> Void)? = nil
    private var dragEndWatcherTask: Task<Void, Never>? = nil
    private var settleCleanupTask: Task<Void, Never>? = nil

    var isAnyDragging: Bool { activeTarget != nil }

    var shouldSuppressTap: Bool {
        activeTarget != nil || Date().timeIntervalSince(lastDragEndedAt) < 0.12
    }

    var isAnyServerVisualActive: Bool {
        if case .server = visualTarget { return true }
        return false
    }

    var isAnyTabVisualActive: Bool {
        if case .tab = visualTarget { return true }
        return false
    }

    func isVisualElevated(_ target: SidebarDragTarget) -> Bool {
        visualTarget == target
    }

    func isRowLifted(_ target: SidebarDragTarget) -> Bool {
        isLifted && visualTarget == target
    }

    func rawOffset(for target: SidebarDragTarget) -> CGFloat {
        visualTarget == target ? rawOffsetY : 0
    }

    func compensationOffset(for target: SidebarDragTarget) -> CGFloat {
        visualTarget == target ? compensationOffsetY : 0
    }

    func handleDragChanged<Item>(
        target: SidebarDragTarget,
        translationHeight: CGFloat,
        rowPitch: CGFloat,
        items: [Item],
        matches: (Item) -> Bool,
        isPinned: (Item) -> Bool,
        onSwapToItem: (Item) -> Void,
        commitPersist: @escaping () -> Void
    ) {
        if activeTarget != target {
            if activeTarget != nil {
                finishActiveDrag(animated: false)
            }
            guard let startIdx = items.firstIndex(where: matches) else { return }
            settleCleanupTask?.cancel()
            settleCleanupTask = nil

            let pinnedCount = items.prefix(while: isPinned).count
            if isPinned(items[startIdx]) {
                zoneStartIndex = 0
                zoneEndIndex = max(0, pinnedCount - 1)
            } else {
                zoneStartIndex = pinnedCount
                zoneEndIndex = max(pinnedCount, items.count - 1)
            }

            initialIndex = startIdx
            currentIndex = startIdx
            didReorder = false
            rawOffsetY = 0
            compensationOffsetY = 0
            activeTarget = target
            visualTarget = target
            pendingCommitAction = commitPersist
            withAnimation(SidebarDragLayout.dragSpring) {
                isLifted = true
            }
            scheduleDragEndWatcher()
        }

        let stepOffset = Int((translationHeight / rowPitch).rounded())
        let clampedIndex = min(max(initialIndex + stepOffset, zoneStartIndex), zoneEndIndex)
        if clampedIndex != currentIndex, items.indices.contains(clampedIndex) {
            let targetItem = items[clampedIndex]
            withAnimation(SidebarDragLayout.dragSpring) {
                onSwapToItem(targetItem)
                currentIndex = clampedIndex
                compensationOffsetY = -CGFloat(clampedIndex - initialIndex) * rowPitch
            }
            didReorder = true
        }

        let minRawY = CGFloat(zoneStartIndex - initialIndex) * rowPitch
        let maxRawY = CGFloat(zoneEndIndex - initialIndex) * rowPitch
        rawOffsetY = Self.rubberBandedTranslation(translationHeight, min: minRawY, max: maxRawY)
    }

    func handleDragEnded() {
        guard activeTarget != nil else { return }
        finishActiveDrag(animated: true)
    }

    func endDragImmediately() {
        dragEndWatcherTask?.cancel()
        dragEndWatcherTask = nil
        settleCleanupTask?.cancel()
        settleCleanupTask = nil
        if didReorder {
            pendingCommitAction?()
        }
        pendingCommitAction = nil
        didReorder = false
        activeTarget = nil
        visualTarget = nil
        isLifted = false
        rawOffsetY = 0
        compensationOffsetY = 0
    }

    private func finishActiveDrag(animated: Bool) {
        dragEndWatcherTask?.cancel()
        dragEndWatcherTask = nil
        lastDragEndedAt = Date()
        if didReorder {
            pendingCommitAction?()
        }
        pendingCommitAction = nil
        didReorder = false
        activeTarget = nil

        if animated {
            withAnimation(SidebarDragLayout.dragSpring) {
                rawOffsetY = 0
                compensationOffsetY = 0
                isLifted = false
            }
            settleCleanupTask?.cancel()
            settleCleanupTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 260_000_000)
                guard !Task.isCancelled, let self, self.activeTarget == nil else { return }
                self.visualTarget = nil
            }
        } else {
            rawOffsetY = 0
            compensationOffsetY = 0
            isLifted = false
            visualTarget = nil
        }
    }

    private func scheduleDragEndWatcher() {
        dragEndWatcherTask?.cancel()
        dragEndWatcherTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            while !Task.isCancelled {
                guard let self, self.activeTarget != nil else { return }
                if (NSEvent.pressedMouseButtons & 1) == 0 {
                    self.handleDragEnded()
                    return
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
    }

    private static func rubberBandedTranslation(_ delta: CGFloat, min minVal: CGFloat, max maxVal: CGFloat) -> CGFloat {
        let limit: CGFloat = 11
        if delta < minVal {
            let overshoot = minVal - delta
            return minVal - limit * (1 - exp(-overshoot / limit))
        }
        if delta > maxVal {
            let overshoot = delta - maxVal
            return maxVal + limit * (1 - exp(-overshoot / limit))
        }
        return delta
    }
}

struct SidebarRowBackground: View {
    let isSelected: Bool
    let isHovered: Bool
    let isLifted: Bool
    let isAnyDragging: Bool
    let isLightMode: Bool
    let isMonochromeTheme: Bool
    let accentColor: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Group {
            if isSelected {
                if isLifted && isMonochromeTheme && !isLightMode {
                    shape
                        .fill(Color(white: 0.14))
                        .overlay(shape.fill(Color.white.opacity(0.20)))
                        .shadow(color: Color.black.opacity(0.36), radius: 10, y: 4)
                } else {
                    shape
                        .fill(isMonochromeTheme
                              ? (isLightMode ? Color(white: 0.18) : Color.white.opacity(0.20))
                              : accentColor)
                        .shadow(
                            color: isLifted
                                ? Color.black.opacity(isLightMode ? 0.16 : 0.36)
                                : (isMonochromeTheme ? Color.black.opacity(0.12) : accentColor.opacity(0.35)),
                            radius: isLifted ? 10 : 4,
                            y: isLifted ? 4 : 1.5
                        )
                }
            } else if isLifted {
                shape
                    .fill(isLightMode ? Color(white: 0.98) : Color(white: 0.22))
                    .overlay(
                        shape.strokeBorder(
                            isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.12),
                            lineWidth: 1
                        )
                    )
                    .shadow(color: Color.black.opacity(isLightMode ? 0.16 : 0.36), radius: 10, y: 4)
            } else if isHovered && !isAnyDragging {
                shape
                    .fill(isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.07))
            } else {
                Color.clear
            }
        }
    }
}
