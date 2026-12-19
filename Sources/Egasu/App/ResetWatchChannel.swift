import Foundation

/// 공개 Reset Watch 출처 하나의 조회 저장소·15분 주기·알림 묶음.
@MainActor
final class ResetWatchChannel {
    let feed: ResetWatchFeed
    let coordinator: CodexResetWatchCoordinator
    let notifications: CodexResetWatchNotificationEvaluator

    init(
        feed: ResetWatchFeed,
        dataStore: WidgetDataStore,
        enablement: ProviderEnablementStore,
        notificationSettings: NotificationSettingsStore,
        workQueue: BackgroundWorkQueue
    ) {
        self.feed = feed
        let store = CodexResetWatchStore(feed: feed, workQueue: workQueue)
        let notifications = CodexResetWatchNotificationEvaluator(
            feed: feed,
            isEnabled: { [weak dataStore, enablement, notificationSettings] in
                notificationSettings.isResetWatchOn(feed)
                    && (dataStore?.knownProviderIDs.contains {
                        ProviderAccountID.family(of: $0) == feed.providerID && enablement.isEnabled($0)
                    } ?? false)
            }
        )
        self.notifications = notifications
        coordinator = CodexResetWatchCoordinator(
            load: { force in await store.currentResult(force: force) },
            publish: { [dataStore, notifications] in
                dataStore.setResetWatch($0, for: feed)
                notifications.receive($0)
            }
        )
    }

    /// 알림 설정 변경 — 활성 상태에서 알림을 켜면 즉시 재조회.
    func notificationSettingDidChange() {
        notifications.configurationDidChange()
        if notifications.isEnabled(), coordinator.isActive {
            Task { await coordinator.refreshNow() }
        }
    }

    /// 대시보드 표시 또는 알림이 필요할 때만 조회 주기 활성.
    func observeActivity(layout: LayoutStore) {
        coordinator.observeActivity { [layout, notifications, feed] in
            notifications.configurationDidChange()
            if feed == .claude { return notifications.isEnabled() }
            return AppContainer.needsResetWatch(
                layout: layout,
                notificationsEnabled: notifications.isEnabled(),
                metricID: feed.metricID
            )
        }
    }
}
