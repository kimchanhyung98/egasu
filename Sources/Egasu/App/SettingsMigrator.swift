import Foundation

/// 스키마 버전 `version - 1` → `version` 단일 migration step — `UserDefaults` 도메인에 대한 순수 변환.
/// 중단된 업그레이드가 다음 런치에 같은 step을 재실행할 수 있으므로 멱등 유지 필수.
struct SettingsMigration: Sendable {
    /// 이 step이 생성하는 스키마 버전. 앱 marketing 버전과 독립 — 설정의 shape 변경 시에만 증가.
    let version: Int
    /// `defaults`에 변경 적용. throw 시 cascade 중단 — 마지막 성공 버전 유지, 다음 런치에 재시도.
    let migrate: @Sendable (UserDefaults) throws -> Void
}

/// settings 스키마: 현재 버전과 그에 도달하는 순서형 migration.
/// 설정 shape 변경 시 여기만 수정 — `SettingsMigration` 추가 + `current` 증가; engine(`SettingsMigrator`)은 불변.
enum SettingsSchema {
    /// 현재 스키마 버전. 아래 최고 migration `version`과 동일 유지 필수. 앱 버전 아님 — migration 추가 시에만 증가.
    static let current = 4

    /// v2 migration 출시 시점의 provider ID, 영구 동결. migration은 시점 고정 변환 — 이 목록 수정 금지.
    static let v2ProviderIDs = [
        "antigravity", "claude", "codex", "copilot", "cursor", "devin", "grok", "openrouter", "zai",
    ]

    /// 순서형 migration 목록 (v1은 baseline이라 변환 불요).
    /// storage key는 의도적으로 string literal — 동결된 변환이라 store의 key 상수 rename과 무관하게 동작 필수.
    static let migrations: [SettingsMigration] = [
        // v2: 전체 설치를 enabled-list 모드로 통일 (동작 보존 변환) + known-provider set seed —
        // 기존 provider가 "new"로 재활성화되지 않도록.
        SettingsMigration(version: 2) { defaults in
            if defaults.stringArray(forKey: "openusage.enabledProviders.v1") == nil {
                let disabled = Set(defaults.stringArray(forKey: "openusage.disabledProviders.v1") ?? [])
                let enabled = v2ProviderIDs.filter { !disabled.contains($0) }
                defaults.set(enabled, forKey: "openusage.enabledProviders.v1")
                defaults.removeObject(forKey: "openusage.disabledProviders.v1")
            }
            if defaults.stringArray(forKey: "openusage.knownProviders.v1") == nil {
                defaults.set(v2ProviderIDs, forKey: "openusage.knownProviders.v1")
            }
        },
        // v3: 신규 Reset Watch는 기존 layout에서도 On Demand 소속 + Rate Limit Resets 직전 순서로 시작.
        SettingsMigration(version: 3, migrate: migrateResetWatchLayout),
        // v4: 켜짐 목록 이전에서 숨김이 된 Codex Reset Watch를 1회 표시로 복원.
        SettingsMigration(version: 4, migrate: restoreLegacyHiddenResetWatch),
    ]

    /// 동결된 v4 변환 — 이전 직전 켜짐 목록에 없던 Codex Reset Watch만 숨김 해제.
    /// 켜짐 목록은 숨김 목록 저장 후 갱신되지 않으므로, 목록에 있으면 이후 사용자가 직접 숨긴 설정으로 보고 유지.
    static func restoreLegacyHiddenResetWatch(_ defaults: UserDefaults) {
        let disabledKey = "openusage.layout.v1.disabledMetrics"
        let resetWatchID = "codex.resetWatch"
        let isResetWatch = { (id: String) in ProviderAccountID.canonicalMetricID(id) == resetWatchID }
        guard let disabled = defaults.stringArray(forKey: disabledKey), disabled.contains(where: isResetWatch),
            let encodedPlaced = defaults.data(forKey: "openusage.layout.v1")
        else { return }
        struct Placed: Decodable { let descriptorID: String }
        do {
            let placed = try JSONDecoder().decode([Placed].self, from: encodedPlaced)
            guard !placed.contains(where: { isResetWatch($0.descriptorID) }) else { return }
            defaults.set(disabled.filter { !isResetWatch($0) }, forKey: disabledKey)
        } catch {
            AppLog.warn(
                .config,
                "Reset Watch visibility migration skipped unreadable saved layout: \(error.localizedDescription)"
            )
        }
    }

    /// 동결된 v3 레이아웃 변환 — 가져온 v1 설정에도 같은 배치 규칙 적용.
    static func migrateResetWatchLayout(_ defaults: UserDefaults) {
        let layoutKey = "openusage.layout.v1"
        let expandedKey = "openusage.layout.v1.expandedMetrics"
        let expandOnEnableKey = "openusage.layout.v1.expandOnEnable"
        let orderKey = "openusage.layout.v1.metricOrderByProvider"
        let hasInitializedLayout =
            defaults.data(forKey: layoutKey) != nil
            || defaults.stringArray(forKey: expandedKey) != nil
            || defaults.stringArray(forKey: expandOnEnableKey) != nil
            || defaults.data(forKey: orderKey) != nil
        guard hasInitializedLayout else { return }

        let resetWatchID = "codex.resetWatch"
        let savedExpanded = defaults.stringArray(forKey: expandedKey) ?? []
        let familiesWithBareEntry = Set(
            savedExpanded.compactMap { id -> String? in
                let providerID = ProviderAccountID.providerID(ofMetric: id)
                guard !ProviderAccountID.isAccountCard(providerID) else { return nil }
                return ProviderAccountID.family(of: providerID)
            }
        )
        var seenExpanded = Set<String>()
        var expanded = savedExpanded.compactMap { id -> String? in
            let providerID = ProviderAccountID.providerID(ofMetric: id)
            let family = ProviderAccountID.family(of: providerID)
            guard !ProviderAccountID.isAccountCard(providerID) || !familiesWithBareEntry.contains(family) else {
                return nil
            }
            let canonicalID = ProviderAccountID.canonicalMetricID(id)
            return seenExpanded.insert(canonicalID).inserted ? canonicalID : nil
        }
        if !expanded.contains(resetWatchID) {
            expanded.append(resetWatchID)
        }
        if expanded != savedExpanded {
            defaults.set(expanded, forKey: expandedKey)
        }

        guard let encodedOrder = defaults.data(forKey: orderKey) else { return }
        do {
            var order = try JSONDecoder().decode([String: [String]].self, from: encodedOrder)
            let codexKeys = order.keys.filter { ProviderAccountID.family(of: $0) == "codex" }
            let sourceKey = order["codex"] == nil ? codexKeys.sorted().first : "codex"
            guard let sourceKey, let savedCodex = order[sourceKey] else { return }
            var seen = Set<String>()
            var codex =
                savedCodex
                .map(ProviderAccountID.canonicalMetricID)
                .filter { seen.insert($0).inserted && $0 != resetWatchID }
            if let anchor = codex.firstIndex(of: "codex.rateLimitResets") {
                codex.insert(resetWatchID, at: anchor)
            } else {
                codex.append(contentsOf: [resetWatchID, "codex.rateLimitResets"])
            }
            for key in codexKeys where key != "codex" {
                order.removeValue(forKey: key)
            }
            order["codex"] = codex
            defaults.set(try JSONEncoder().encode(order), forKey: orderKey)
        } catch {
            AppLog.warn(
                .config,
                "Reset Watch layout order migration skipped unreadable saved order: \(error.localizedDescription)"
            )
        }
    }
}

/// 버전드 cascading settings migration — 어떤 store보다 먼저 런치 시 1회 실행 필수 (fresh install 판별은 빈 도메인 기준).
/// 기존 설치는 초과분 migration을 오름차순 실행, step마다 버전 영속 (중단 시 재개); fresh는 `current` stamp만; legacy(키 부재)는 v0부터.
/// wipe 없음 — 설정은 업데이트를 넘어 유지.
enum SettingsMigrator {
    /// 적용된 스키마 버전의 기록 key (정수). 부재 = 미마이그레이션 — fresh 또는 legacy, 런타임 판별.
    static let schemaVersionKey = "openusage.settings.schemaVersion"
    static let upstreamLayoutImportPendingKey = "openusage.upstreamLayoutImportPending.v1"

    /// 기존 egasu 레이아웃이 없을 때만 원본 설정 복사. v1은 기존 배치 규칙, v2는 원본 계정 ID 사용.
    @discardableResult
    static func importUpstreamLayoutIfNeeded(
        defaults: UserDefaults = .standard,
        domainName: String = Bundle.main.bundleIdentifier ?? "",
        sourceDomainName: String = "com.robinebers.openusage"
    ) -> Bool {
        guard !domainName.isEmpty, domainName != sourceDomainName else { return false }
        let existing = defaults.persistentDomain(forName: domainName) ?? [:]
        guard !existing.keys.contains(where: { $0.hasPrefix("openusage.layout.") }) else {
            defaults.removeObject(forKey: upstreamLayoutImportPendingKey)
            return false
        }
        let source = defaults.persistentDomain(forName: sourceDomainName) ?? [:]
        let layoutKey = "openusage.layout.v1"
        let values: [String: Any]
        if let savedV2 = source["openusage.layout.v2"] {
            guard let data = savedV2 as? Data else {
                AppLog.warn(.config, "upstream layout v2 is not readable data; layout import skipped")
                defaults.set(true, forKey: upstreamLayoutImportPendingKey)
                return false
            }
            do {
                let layout = try JSONDecoder().decode(UpstreamLayoutV2.self, from: data)
                values = [
                    "\(layoutKey).disabledMetrics": layout.hiddenMetricIDs ?? [],
                    "\(layoutKey).priorityPins": layout.priorityPinIDs ?? [],
                    "\(layoutKey).providerOrder": try JSONEncoder().encode(layout.providerOrder),
                    "\(layoutKey).metricOrderByProvider": try JSONEncoder().encode(layout.metricOrderByProvider),
                ]
            } catch {
                AppLog.warn(.config, "upstream layout v2 import failed: \(error.localizedDescription)")
                defaults.set(true, forKey: upstreamLayoutImportPendingKey)
                return false
            }
        } else {
            let suffixes = [
                "", ".providerOrder", ".metricOrderByProvider", ".seededDefaults", ".menuBarPins",
                ".expandedMetrics", ".expandOnEnable", ".expandedProviders",
            ]
            values = Dictionary(
                uniqueKeysWithValues: suffixes.compactMap { suffix in
                    let key = layoutKey + suffix
                    return source[key].map { (key, $0) }
                }
            )
        }
        guard !values.isEmpty else { return false }
        for (key, value) in values { defaults.set(value, forKey: key) }
        defaults.removeObject(forKey: upstreamLayoutImportPendingKey)
        if source["openusage.layout.v2"] == nil {
            SettingsSchema.migrateResetWatchLayout(defaults)
        }
        AppLog.info(.config, "imported \(values.count) upstream layout values without changing account IDs")
        return true
    }

    private struct UpstreamLayoutV2: Decodable {
        let hiddenMetricIDs: [String]?
        let priorityPinIDs: [String]?
        let providerOrder: [String]
        let metricOrderByProvider: [String: [String]]
    }

    /// 도메인을 `current`까지 migration. 결과 스키마 버전 반환 (로깅·테스트용).
    @discardableResult
    static func migrate(
        defaults: UserDefaults = .standard,
        domainName: String = Bundle.main.bundleIdentifier ?? "",
        current: Int = SettingsSchema.current,
        migrations: [SettingsMigration] = SettingsSchema.migrations,
        capturedFreshInstall: Bool? = nil
    ) -> Int {
        var version: Int
        if let stored = defaults.object(forKey: schemaVersionKey) as? Int {
            version = stored
        } else if capturedFreshInstall ?? isFreshInstall(defaults: defaults, domainName: domainName) {
            defaults.set(current, forKey: schemaVersionKey)
            AppLog.info(.config, "fresh install — settings schema stamped at v\(current)")
            return current
        } else {
            version = 0
            AppLog.info(.config, "legacy settings (no schema version) — migrating forward from v0")
        }

        // 이미 최신이거나 downgrade — 기록 버전 유지, 역방향 재적용 금지.
        guard version < current else { return version }

        for step in migrations.sorted(by: { $0.version < $1.version })
        where step.version > version && step.version <= current {
            do {
                try step.migrate(defaults)
            } catch {
                AppLog.warn(
                    .config,
                    "settings migration to v\(step.version) failed: \(error.localizedDescription) — will retry next launch"
                )
                return version  // 마지막 성공 유지 — 다음 런치에 여기서 재개
            }
            version = step.version
            defaults.set(version, forKey: schemaVersionKey)  // step마다 영속 (재개 가능 cascade)
            AppLog.info(.config, "migrated settings to schema v\(version)")
        }

        // 최고 migration이 `current` 미만이어도 `current` 기록 — 매 런치 cascade 재평가 방지.
        if version < current {
            version = current
            defaults.set(current, forKey: schemaVersionKey)
        }
        return version
    }

    /// 앱 실행 전 CLI가 이전 표시와 조회 캐시만 저장한 도메인은 신규 설치로 판정.
    /// 저장소 이전과 설정 이전 전에 호출 필수 — 완료 표시와 schema stamp가 도메인을 변경.
    static func isFreshInstall(
        defaults: UserDefaults = .standard,
        domainName: String = Bundle.main.bundleIdentifier ?? ""
    ) -> Bool {
        guard !domainName.isEmpty else { return true }
        let keys = Set((defaults.persistentDomain(forName: domainName) ?? [:]).keys)
        guard keys.contains(StorageMigration.configCompletedKey) else { return keys.isEmpty }
        let cliKeys = [
            StorageMigration.configCompletedKey, ProviderAccountsStore.storageKey,
            CopilotProvider.billingOrgDefaultsKey,
        ]
        return keys.allSatisfy { cliKeys.contains($0) || $0.hasPrefix("openusage.providerSnapshots.v") }
    }
}
