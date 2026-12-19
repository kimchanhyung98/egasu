import AppKit

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var container: AppContainer?
    private var statusItemController: StatusItemController?
    private var widgetNavigation = DesktopWidgetNavigation()
    private var singleInstanceLock: SingleInstanceLock.Token?
    private var isAwaitingProcessShutdown = false
    private var terminationSignalSource: DispatchSourceSignal?
    private let updater = UpdaterController()
    private var desktopWidgets: DesktopWidgetPublisher?
    private let processOwner: StreamingProcessOwner
    private let terminationReply: @MainActor (NSApplication, Bool) -> Void

    public override init() {
        processOwner = .shared
        terminationReply = { $0.reply(toApplicationShouldTerminate: $1) }
        super.init()
    }

    init(
        processOwner: StreamingProcessOwner,
        terminationReply: @escaping @MainActor (NSApplication, Bool) -> Void
    ) {
        self.processOwner = processOwner
        self.terminationReply = terminationReply
        super.init()
    }

    /// SwiftUI·AppKit 초기화 전에 앱 표시 언어 적용.
    public static func configureLanguageForLaunch() {
        LanguageSetting.configureLaunch()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // 다른 로그보다 먼저 bootstrap — 세션 첫 라인 캡처.
        AppLog.bootstrap()
        // SIGTERM도 정상 종료 경로로 처리 — 개발 스크립트·`kill` 종료에서도 회전 저장 대기.
        terminationSignalSource = TerminationSignalHandler.install { NSApp.terminate(nil) }
        // 실행 중인 앱 목록 확인만으로 놓칠 수 있는 동시 실행을 커널 잠금으로 차단.
        var holdsLock = false
        if let bundleID = Bundle.main.bundleIdentifier {
            switch SingleInstanceLock.acquire(bundleIdentifier: bundleID) {
            case .acquired(let token):
                singleInstanceLock = token
                holdsLock = true
            case .alreadyRunning:
                SingleInstanceGuard.activateExistingInstance()
                AppLog.info(.lifecycle, "duplicate launch detected by process lock; terminating")
                NSApp.terminate(nil)
                return
            case .failed(let message):
                AppLog.error(.lifecycle, "single-instance lock unavailable: \(message)")
            }
        }
        // 잠금 소유자는 종료 중인 다른 사본에 실행을 양보하지 않음 — 두 사본이 모두 종료되는 상황 방지.
        // 잠금을 얻지 못한 경로만 실행 목록으로 확인. 종료 요청은 비동기이므로 즉시 반환 필요.
        if !holdsLock, SingleInstanceGuard.deferToExistingInstance() {
            AppLog.info(.lifecycle, "duplicate launch detected; handing off to the running instance and terminating")
            NSApp.terminate(nil)
            return
        }
        // 이동 후에는 기존 bundle 경로에서 번역 리소스를 읽을 수 없으므로 필요한 문구를 먼저 로드.
        let renameRelaunchFailure = L10n.errors(
            "egasu was renamed but could not reopen. Open egasu.app to finish the update."
        )
        let renameFailureTitle = L10n.errors("Couldn't Rename the App")
        let renameFailureMessage = L10n.errors(
            "The update was installed, but OpenUsage.app could not be renamed to egasu.app. Check the folder permissions and any existing egasu.app. Your accounts and settings are unchanged."
        )
        let recoveryFailureTitle = L10n.errors("Couldn't Finish the App Update")
        let recoveryFailureMessage = L10n.errors(
            "Open egasu.app again to finish the update and repair the terminal commands. Your accounts and settings are unchanged."
        )
        let confirmationTitle = L10n.dashboard("OK")
        do {
            if try AppBundleMigration.migrateIfNeeded(scheduleRelaunch: { destination in
                try AppRelauncher.makeRelaunchProcess(
                    bundleURL: destination,
                    processIdentifier: ProcessInfo.processInfo.processIdentifier,
                    failureMessage: renameRelaunchFailure,
                    confirmationTitle: confirmationTitle
                ).run()
            }) {
                NSApp.terminate(nil)
                return
            }
        } catch {
            AppDiagnostics.failure(.appRestart, error: error, localContext: "Legacy app bundle rename failed")
            let alert = NSAlert()
            let recoveryRequired = error is AppBundleMigration.RecoveryError
            alert.messageText = recoveryRequired ? recoveryFailureTitle : renameFailureTitle
            alert.informativeText = recoveryRequired ? recoveryFailureMessage : renameFailureMessage
            alert.addButton(withTitle: confirmationTitle)
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            guard FileManager.default.fileExists(atPath: Bundle.main.bundlePath) else {
                NSApp.terminate(nil)
                return
            }
        }
        // 저장소 이전 전에 최초 실행 여부 캡처 — 이전 완료 표시가 설정 도메인을 변경.
        let isFreshInstall = SettingsMigrator.isFreshInstall()
        // 1.0.0의 "OpenUsage" 저장 위치를 egasu 이름으로 1회 이전 — 저장소를 사용하는 앱 구성보다 먼저 실행.
        do {
            try StorageMigration.runIfNeeded()
        } catch {
            AppDiagnostics.failure(.storageMigration, error: error, localContext: "Saved app data migration failed")
            let alert = NSAlert()
            alert.messageText = recoveryFailureTitle
            alert.informativeText = L10n.errors("Saved app data could not be moved. Check the app log and try again.")
            alert.addButton(withTitle: confirmationTitle)
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        SettingsMigrator.migrate(capturedFreshInstall: isFreshInstall)
        // 운영 앱에 기존 레이아웃이 없을 때만 원본 앱의 지표 설정 복사.
        if Bundle.main.bundleIdentifier == StorageNamespace.productionBundleIdentifier {
            SettingsMigrator.importUpstreamLayoutIfNeeded()
        }
        // 시작은 `SMAppService` login item 단독 담당 — AppKit reopen-on-login opt-out으로 재부팅 시 이중 런치 예방.
        NSApp.disableRelaunchOnLogin()
        // 중복 실행 확인 후 남은 사본만 예전 자동 시작 항목 정리 — 로그인 시 이중 실행 방지.
        LegacyLaunchAgentCleanup.removeLeftoverAgent()
        // 앱 전역 theme override는 AppKit 수준 적용 — popover가 SwiftUI `preferredColorScheme` 미준수.
        AppearanceSetting.applyCurrent()
        Task { await finishLaunching(isFreshInstall: isFreshInstall) }
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        guard let scheme = Bundle.main.object(forInfoDictionaryKey: "EgasuWidgetURLScheme") as? String else { return }
        widgetNavigation.receive(urls, scheme: scheme)
        openPendingWidgetDestination()
    }

    /// 시작 도중 받은 위젯 목적지는 패널 제어기가 준비될 때까지 보관.
    private func openPendingWidgetDestination() {
        guard let statusItemController, let destination = widgetNavigation.take() else { return }
        statusItemController.openFromWidget(destination)
    }

    private func finishLaunching(isFreshInstall: Bool) async {
        let migrationError: Error?
        do {
            try await ClaudeLegacyShellMigration.runIfNeeded()
            migrationError = nil
        } catch {
            migrationError = error
        }
        let container = AppContainer(
            isFreshInstall: isFreshInstall,
            labsAvailable: updater.betaChannelEnabled,
            claudeShellMigrationIssue: migrationError.map(ClaudeLegacyShellMigration.message(for:))
        )
        if let migrationError {
            let reason = (migrationError as? ClaudeShellLoginMigrationError)?.rawValue ?? "system"
            AppDiagnostics.failure(
                .storageMigration,
                error: migrationError,
                providerID: "claude",
                localContext: "legacy shell login " + reason
            )
        }
        updater.onBetaChannelChange = { [weak container] enabled in
            container?.localAPI.setLabsAvailable(enabled)
            container?.softLimitSettings.setLabsAvailable(enabled)
            container?.accountRecommendationSettings.setLabsAvailable(enabled)
            container?.popover.reconcileSettingsTab(betaUpdatesEnabled: enabled)
        }
        self.container = container
        desktopWidgets = DesktopWidgetPublisher.start(for: container)
        statusItemController = StatusItemController(container: container, updater: updater)
        openPendingWidgetDestination()
        // 백그라운드 업데이트 체크 시작 (release build 한정).
        updater.start()
    }

    /// 계정 추가·재로그인 정리와 토큰 회전 저장, Runner 소유 프로세스 종료까지 대기.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 반복 종료 요청도 기존 정리 작업 하나가 끝난 뒤 같은 승인 응답을 사용.
        guard !isAwaitingProcessShutdown else { return .terminateLater }
        let signIns = container?.popover.beginSignInShutdown() ?? []
        TokenRotationShutdownGuard.beginTermination()
        processOwner.beginShutdown()
        let hasActiveRotation = !TokenRotationShutdownGuard.isIdle
        guard hasActiveRotation || !processOwner.isIdle || container?.hasRunningBackgroundProcesses == true else {
            return .terminateNow
        }
        isAwaitingProcessShutdown = true
        Task { @MainActor in
            if hasActiveRotation {
                await TokenRotationShutdownGuard.waitForIdle(warnAfter: .seconds(20)) {
                    AppLog.warn(.lifecycle, "still waiting for a token rotation before quitting")
                }
            }
            if let container, container.hasRunningBackgroundProcesses {
                await container.shutdownBackgroundProcesses(signIns: signIns)
            }
            await processOwner.shutdown()
            self.isAwaitingProcessShutdown = false
            self.terminationReply(sender, true)
        }
        return .terminateLater
    }

    /// 앱 종료 전 대기 중인 익명 통계 전송을 요청하고 위젯 최종 상태 저장.
    public func applicationWillTerminate(_ notification: Notification) {
        desktopWidgets?.finish()
        container?.telemetry.flush()
    }
}
