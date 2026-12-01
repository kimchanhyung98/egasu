import AppKit

/// 앱 안팎의 클릭 감시를 소유하고 패널 닫기 여부 판단.
@MainActor
final class PanelOutsideClickMonitor {
    private let panel: MenuBarPanel
    private let statusItem: NSStatusItem
    private let isMorphing: () -> Bool
    private let isSigningIn: () -> Bool
    private let onInsidePanelClick: () -> Void
    private let onDismiss: () -> Void
    private var monitors: [Any] = []

    init(
        panel: MenuBarPanel,
        statusItem: NSStatusItem,
        isMorphing: @escaping () -> Bool,
        isSigningIn: @escaping () -> Bool = { false },
        onInsidePanelClick: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.panel = panel
        self.statusItem = statusItem
        self.isMorphing = isMorphing
        self.isSigningIn = isSigningIn
        self.onInsidePanelClick = onInsidePanelClick
        self.onDismiss = onDismiss
    }

    func start() {
        stop()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let local = NSEvent.addLocalMonitorForEvents(
            matching: mask,
            handler: { [weak self] event in
                // NSEvent는 non-Sendable — main actor 복귀 전 작은 값만 복사.
                let windowID = event.window.map(ObjectIdentifier.init)
                let windowTypeName = event.window.map { String(describing: type(of: $0)) }
                MainActor.assumeIsolated {
                    self?.handleClick(
                        windowID: windowID,
                        windowTypeName: windowTypeName,
                        screenPoint: NSEvent.mouseLocation
                    )
                }
                return event
            }
        ) {
            monitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(
            matching: mask,
            handler: { [weak self] _ in
                // 위치는 즉시 읽기 — main-actor task 실행 전 포인터 이동 가능.
                let screenPoint = NSEvent.mouseLocation
                Task { @MainActor [weak self] in
                    self?.handleClick(windowID: nil, windowTypeName: nil, screenPoint: screenPoint)
                }
            }
        ) {
            monitors.append(global)
        }
    }

    func stop() {
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors = []
    }

    private func handleClick(
        windowID: ObjectIdentifier?,
        windowTypeName: String?,
        screenPoint: NSPoint
    ) {
        let isInsidePanel = panel.frame.contains(screenPoint)
        let hasWindowContext = windowID != nil && windowTypeName != nil
        let buttonWindowID = statusItem.button?.window.map(ObjectIdentifier.init)
        let context = PanelOutsideClickContext(
            isMorphing: isMorphing(),
            isSigningIn: isSigningIn(),
            hasAttachedSheet: panel.attachedSheet != nil,
            isOnStatusButton: isOnStatusButton(screenPoint),
            isInsidePanel: isInsidePanel,
            isPanelWindow: hasWindowContext && windowID == ObjectIdentifier(panel),
            isStatusItemWindow: hasWindowContext && windowID == buttonWindowID,
            eventWindowTypeName: hasWindowContext ? windowTypeName : nil
        )

        if PanelOutsideClickPolicy.shouldKeepOpen(context) {
            if isInsidePanel { onInsidePanelClick() }
            return
        }
        onDismiss()
    }

    private func isOnStatusButton(_ screenPoint: NSPoint) -> Bool {
        guard let button = statusItem.button, let buttonWindow = button.window else { return false }
        let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        return PanelOutsideClickPolicy.pointHitsStatusButton(
            screenPoint,
            buttonFrame: buttonFrame,
            screenTop: buttonWindow.screen?.frame.maxY
        )
    }
}

struct PanelOutsideClickContext {
    var isMorphing = false
    var isSigningIn = false
    var hasAttachedSheet = false
    var isOnStatusButton = false
    var isInsidePanel = false
    var isPanelWindow = false
    var isStatusItemWindow = false
    var eventWindowTypeName: String?
}

enum PanelOutsideClickPolicy {
    /// 로그인·시트·크기 전환 중에는 외부 클릭으로 진행 중인 조작을 중단하지 않음.
    static func shouldKeepOpen(_ context: PanelOutsideClickContext) -> Bool {
        context.isMorphing
            || context.isSigningIn
            || context.hasAttachedSheet
            || context.isOnStatusButton
            || context.isInsidePanel
            || context.isPanelWindow
            || context.isStatusItemWindow
            || context.eventWindowTypeName?.localizedCaseInsensitiveContains("menu") == true
            // 별도 팝오버 창의 클릭도 보존 — 마우스를 떼기 전에 패널이 닫히면 컨트롤 동작 유실.
            || context.eventWindowTypeName?.localizedCaseInsensitiveContains("popover") == true
    }

    /// 버튼의 위쪽 경계를 화면 끝까지 확장하고 경계 위 클릭도 포함.
    /// macOS의 클릭 전달 범위와 맞춰 외부 클릭 닫기와 버튼 토글의 중복 실행 방지.
    static func pointHitsStatusButton(_ point: NSPoint, buttonFrame: NSRect, screenTop: CGFloat?) -> Bool {
        guard !buttonFrame.isEmpty else { return false }
        let top = max(buttonFrame.maxY, screenTop ?? buttonFrame.maxY)
        return point.x >= buttonFrame.minX && point.x <= buttonFrame.maxX
            && point.y >= buttonFrame.minY && point.y <= top
    }
}
