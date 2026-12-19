import SwiftUI

/// Display 탭 — 메뉴 막대, All Usage 레이아웃, 사용량 표시.
struct SettingsDisplayTab: View {
    @Environment(WidgetDataStore.self) private var dataStore
    @AppStorage(TotalSpendSetting.key) private var showTotalSpend = TotalSpendSetting.defaultValue

    var body: some View {
        @Bindable var store = dataStore
        @Bindable var display = dataStore.displaySettings
        Section {
            PriorityIconsPreview()
            SettingsPicker(
                L10n.settings("Icon Style"),
                selection: $display.menuBarStyle,
                options: MenuBarStyle.allCases
            ) { $0.label }
            .disabled(display.menuBarLimit == .iconOnly)
            Group {
                Toggle(L10n.settings("Show Metric Labels"), isOn: $display.showsMenuBarMetricLabels)
                Toggle(L10n.settings("Show Account Names"), isOn: $display.showsMenuBarAccountNames)
                Toggle(L10n.settings("Show Reset Countdown"), isOn: $display.showsMenuBarResetCountdown)
            }
            .disabled(display.menuBarStyle != .text || display.menuBarLimit == .iconOnly)
            SettingsPicker(
                L10n.settings("Max Items In Menu Bar"),
                selection: $display.menuBarLimit,
                options: MenuBarLimit.allCases
            ) { $0.label }
            SettingsPicker(
                L10n.settings("Menu Bar Items"),
                selection: $display.menuBarSelection,
                options: MenuBarSelection.allCases,
                info: L10n.settings(
                    "Choose Priority or Pinned Only, then pin metrics in All Usage to show them in the menu bar."
                )
            ) { $0.label }
            .disabled(display.menuBarLimit == .iconOnly)
            Toggle(isOn: $display.showsMenuBarExtras) {
                SettingsTitle(
                    title: L10n.settings("Show Extra Indicators"),
                    info: L10n.settings("Show the +N count and update indicator in the menu bar")
                )
            }
        } header: {
            HStack {
                Text(L10n.settings("Menu Bar Icons"))
                Spacer()
                Text(L10n.settings("Example")).font(.caption).foregroundStyle(.secondary)
            }
        } footer: {
            MenuBarDisplayStatus()
        }
        Section(L10n.settings("Appearance")) {
            SettingsPicker(
                L10n.settings("All Usage Layout"),
                selection: $display.dashboardLayout,
                options: DashboardLayoutStyle.allCases
            ) { $0.label }
            Toggle(L10n.settings("Enlarge Panel"), isOn: $display.isPanelZoomed)
        }
        Section(L10n.settings("Usage")) {
            SettingsPicker(
                L10n.settings("Show Usage As"),
                selection: $store.meterStyle,
                options: WidgetDisplayMode.allCases
            ) { $0.label }
            SettingsPicker(
                L10n.settings("Reset Times"),
                selection: $store.resetDisplayMode,
                options: ResetDisplayMode.allCases
            ) { $0.label }
            Toggle(isOn: $display.showsPaceMarks) {
                SettingsTitle(
                    title: L10n.settings("Pace Marks"),
                    info: L10n.settings("Where usage would be at an even pace")
                )
            }
            Toggle(isOn: $showTotalSpend) {
                SettingsTitle(
                    title: L10n.settings("Show Total Spend"),
                    info: L10n.settings("Combined spend across your providers at the top of the dashboard")
                )
            }
        }
    }
}

/// 예시와 분리한 현재 표시 상태 — 설정 탭이 열려 있는 동안만 시간 조건 재평가.
private struct MenuBarDisplayStatus: View {
    @Environment(AppContainer.self) private var container: AppContainer?

    var body: some View {
        if let container {
            TimelineView(.periodic(from: .now, by: MenuBarContentBuilder.rankingTick)) { context in
                let pins = container.layout.priorityPinIDs
                let display = container.dataStore.displaySettings
                let board = container.dataStore.priorityBoard(
                    accounts: container.dashboardAccounts(),
                    pinned: pins,
                    now: context.date
                )
                let status = MenuBarContentBuilder.displayStatus(
                    board: board,
                    limit: display.menuBarLimit,
                    selection: display.menuBarSelection,
                    style: display.menuBarStyle,
                    hasPins: !pins.isEmpty,
                    concealed: container.privacy.concealUsage,
                    now: context.date
                )
                Text(status.label)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 메뉴 막대 미리보기 — 고른 개수만큼 샘플 항목, 지금 소진 중인 지표와 무관하게 선택지마다 다르게 보임.
struct PriorityIconsPreview: View {
    @Environment(WidgetDataStore.self) private var dataStore

    private static let height: CGFloat = 30
    private static let scale: CGFloat = 0.8
    private static let samples:
        [(
            provider: String, name: String?, label: String, value: String, fraction: Double, period: Int?,
            minutesUntilReset: Int?
        )] = [
            ("claude", "Personal", "Weekly", "38%", 0.38, MetricPeriod.weekMs, 3 * 1_440),
            ("claude", "Account 1", "Session", "26%", 0.26, MetricPeriod.sessionMs, 32),
            ("codex", nil, "Weekly", "31%", 0.31, MetricPeriod.weekMs, 6 * 1_440),
            ("cursor", nil, "Extra Usage", "$310", 0.62, nil, nil),
            ("antigravity", nil, AntigravityMetric.sessionLabel, "12%", 0.12, nil, 70),
            ("grok", nil, "Weekly", "9%", 0.09, MetricPeriod.weekMs, 4 * 1_440),
            ("copilot", nil, "Credits", "7%", 0.07, nil, nil),
        ]

    static func sample(
        limit: MenuBarLimit,
        showMetricLabels: Bool = true,
        showAccountNames: Bool = false,
        showResetCountdown: Bool = false
    ) -> MenuBarContent {
        guard limit != .iconOnly else { return MenuBarContent(items: []) }
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let shown = samples.prefix(limit.count).enumerated().map { index, sample in
            let label = L10n.metrics(sample.label)
            var item = MenuBarContent.Item(
                id: "sample.\(index)",
                icon: .providerMark(sample.provider),
                providerName: sample.provider,
                badge: sample.name.map(AccountInitials.tag),
                label: label,
                shortLabel: MenuBarContentBuilder.shortLabel(label, metricLabel: sample.label),
                value: sample.value,
                fraction: sample.fraction,
                resetCountdown: showResetCountdown
                    ? sample.minutesUntilReset.flatMap {
                        MenuBarResetCountdown(reset: now.addingTimeInterval(Double($0) * 60), now: now)?.text
                    } : nil
            )
            item.configureText(
                showMetric: showMetricLabels,
                accountName: showAccountNames ? sample.name : nil,
                periodMs: sample.period
            )
            return item
        }
        return MenuBarContent(items: shown, overflow: samples.count - shown.count)
    }

    var body: some View {
        let content = Self.sample(
            limit: dataStore.displaySettings.menuBarLimit,
            showMetricLabels: dataStore.displaySettings.showsMenuBarMetricLabels,
            showAccountNames: dataStore.displaySettings.showsMenuBarAccountNames,
            showResetCountdown: dataStore.displaySettings.menuBarStyle == .text
                && dataStore.displaySettings.showsMenuBarResetCountdown
        )
        .showingExtraIndicators(dataStore.displaySettings.showsMenuBarExtras)
        Color.primary
            .frame(height: Self.height)
            .mask {
                Group {
                    if content.isEmpty {
                        Image(nsImage: MenuBarStripRenderer.appIcon)
                    } else {
                        switch dataStore.displaySettings.menuBarStyle {
                        case .text:
                            MenuBarTextStrip(content: content)
                        case .bars:
                            MenuBarBarsStrip(content: content, fractions: content.items.compactMap(\.fraction))
                        }
                    }
                }
                .scaleEffect(Self.scale)
            }
            .accessibilityLabel(L10n.settings("Menu Bar Preview"))
    }
}
