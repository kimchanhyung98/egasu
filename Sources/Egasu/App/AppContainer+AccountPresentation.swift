import Foundation

extension AppContainer {
    private static let recommendationSwitcher = AccountSelectionSwitcher()

    static func configureQuotaNotificationNames(
        dataStore: WidgetDataStore,
        accounts: ProviderAccountsStore,
        profiles: AccountProfilesStore,
        profileID: @escaping @MainActor (String) -> String?
    ) {
        func name(for profile: AccountProfile) -> String {
            L10n.metrics("%@ — %@", profile.family.capitalized, profile.label)
        }
        dataStore.resolveDisplayName = { cardID in
            guard let id = profileID(cardID), let profile = profiles.profile(id: id) else {
                return accounts.resolvedDisplayName(cardID: cardID)
            }
            return name(for: profile)
        }
        dataStore.resolveCreditAccountName = { id, workspace in
            guard let profile = profiles.profile(id: id), profile.family == "codex", profile.identityKey == workspace
            else { return nil }
            return name(for: profile)
        }
    }

    func orderedAccountProfiles(for family: String) -> [AccountProfile] {
        accountCardPresentation.orderedProfiles(accountProfiles.profiles(family: family), family: family)
    }

    func accountRecommendation(
        for family: String,
        at now: Date,
        confirming profileID: String? = nil
    ) -> AccountSwitchRecommendation? {
        guard AccountProfilesStore.isSupportedFamily(family), enablement.isEnabled(family),
            popover.signingInAgainAccountID == nil,
            !accountProfiles.hasUnreadableRegistry, !accountSwitch.isSwitching || accountSwitch.profileID == profileID,
            let current = accountProfiles.preferredProfile(family: family), accountProfileID(for: family) == current.id
        else { return nil }
        let profiles = orderedAccountProfiles(for: family)
        guard profiles.count > 1 else { return nil }
        let recommendation = accountRecommendationSettings.recommendation(
            current: current,
            profiles: profiles,
            at: now
        ) { profile in
            recommendationQuota(for: profile, at: now)
        }
        if family == "claude", recommendation != nil, (try? Self.recommendationSwitcher.hasPendingSwitch()) != false {
            return nil
        }
        return recommendation
    }

    func dismissAccountRecommendation(_ suggestion: AccountSwitchRecommendation, at now: Date) {
        guard accountRecommendation(for: suggestion.current.family, at: now) == suggestion else { return }
        accountRecommendationSettings.dismiss(suggestion, at: now) { recommendationQuota(for: $0, at: now) }
    }

    private func recommendationQuota(for profile: AccountProfile, at now: Date) -> AccountSwitchQuota? {
        let card =
            profile.id == accountProfiles.preferredProfileID(family: profile.family)
            ? profile.family : AccountUsageCardPlanner.cardID(family: profile.family, profileID: profile.id)
        return dataStore.recommendationQuota(for: profile, cardID: card, at: now)
    }

    static func observeAccountRecommendationSession(
        _ snapshot: ProviderSnapshot,
        profiles: AccountProfilesStore,
        dataStore: WidgetDataStore,
        settings: AccountRecommendationSettingsStore,
        at now: Date
    ) {
        let family = ProviderAccountID.family(of: snapshot.providerID)
        guard let observedAt = snapshot.liveQuotaObservedAt else { return }
        for profile in profiles.profiles(family: family) {
            let savedCard = AccountUsageCardPlanner.cardID(family: family, profileID: profile.id)
            guard snapshot.providerID == family || snapshot.providerID == savedCard,
                let quota = dataStore.recommendationQuota(for: profile, cardID: snapshot.providerID, at: now)
            else { continue }
            settings.observeSession(for: profile, quota: quota, observedAt: observedAt, at: now)
        }
    }

    /// Accounts와 All Usage에서 같은 순서 저장소 사용.
    @discardableResult
    func reorderAccountCard(_ move: AccountCardMove) -> Bool {
        move.apply(
            layout: layout,
            presentation: accountCardPresentation,
            profiles: accountProfiles.profiles,
            profileID: accountProfileID(for:)
        )
    }

    /// 등록 계정 표시 대상·순서만 계산 — 런타임 catalog·CLI·HTTP API는 유지.
    func orderedAccountCardIDs(_ cardIDs: [String]) -> [String] {
        let profileOrders = Dictionary(
            uniqueKeysWithValues: AccountProfilesStore.supportedFamilies.map {
                ($0, orderedAccountProfiles(for: $0).map(\.id))
            }
        )
        let profileMapping = Dictionary(
            uniqueKeysWithValues: cardIDs.compactMap { cardID in
                accountProfileID(for: cardID).map { (cardID, $0) }
            }
        )
        return AccountCardPresentationPlanner.orderedCardIDs(
            cardIDs,
            familyOrder: layout.customizeProviderRows.map(\.id),
            orderedProfileIDsByFamily: profileOrders,
            profileIDsByCardID: profileMapping
        )
    }
}

/// 같은 프로바이더 안에서는 계정 하나, 다른 프로바이더로 넘어가면 묶음 전체 이동.
@MainActor
enum AccountCardMove: Equatable {
    case account(dragged: String, target: String)
    case provider(dragged: String, target: String)

    init(dragged: String, target: String) {
        let from = AppContainer.dashboardFamilyID(for: dragged)
        let to = AppContainer.dashboardFamilyID(for: target)
        self = from == to ? .account(dragged: dragged, target: target) : .provider(dragged: from, target: to)
    }

    func preview(in ids: [String]) -> [String]? {
        switch self {
        case let .account(dragged, target):
            return LayoutStore.reordered(ids, dragged: dragged, target: target)
        case let .provider(dragged, target):
            let groups = Dictionary(grouping: ids) { AppContainer.dashboardFamilyID(for: $0) }
            var seen = Set<String>()
            let families = ids.map { AppContainer.dashboardFamilyID(for: $0) }.filter { seen.insert($0).inserted }
            return LayoutStore.reordered(families, dragged: dragged, target: target)?.flatMap { groups[$0] ?? [] }
        }
    }

    func apply(
        layout: LayoutStore,
        presentation: AccountCardPresentationStore,
        profiles: [AccountProfile],
        profileID: (String) -> String?
    ) -> Bool {
        switch self {
        case let .account(dragged, target):
            guard let from = profileID(dragged), let to = profileID(target) else { return false }
            return presentation.reorder(
                dragged: from,
                target: to,
                family: AppContainer.dashboardFamilyID(for: dragged),
                profiles: profiles
            )
        case let .provider(dragged, target):
            return layout.reorderProvider(dragged: dragged, target: target)
        }
    }
}
