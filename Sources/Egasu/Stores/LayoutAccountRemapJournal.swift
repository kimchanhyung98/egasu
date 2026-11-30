import Foundation

/// 계정 전환으로 개인 레이아웃을 옮기기 전의 저장값과 매핑 기록.
/// 옮기는 도중 중단되면 다음 실행에서 원본으로 되돌린 뒤 다시 적용 — 이미 옮긴 값을 한 번 더 옮기지 않음.
struct LayoutAccountRemapJournal {
    let defaults: UserDefaults
    let journalKey: String
    let mappingKey: String
    let valueKeys: [String]

    /// 이동 전 값과 매핑을 한 번의 쓰기로 기록. 없는 키는 생략해 복원 시 삭제.
    func begin() {
        var values: [String: Any] = [:]
        for key in valueKeys {
            if let value = defaults.object(forKey: key) { values[key] = value }
        }
        var journal: [String: Any] = ["values": values]
        if let mapping = defaults.object(forKey: mappingKey) { journal["mapping"] = mapping }
        defaults.set(journal, forKey: journalKey)
    }

    func finish() {
        defaults.removeObject(forKey: journalKey)
    }

    enum Restoration { case none, restored, unreadable }

    /// 중단된 이전의 원본 값과 매핑 복원 후 기록 삭제. 복원 중 다시 중단돼도 같은 기록으로 재시도.
    /// 읽지 못한 기록은 원문을 보존하고 호출부가 계정별 이동을 보류.
    func restoreInterrupted() -> Restoration {
        guard defaults.object(forKey: journalKey) != nil else { return .none }
        // 기록은 유효한 이전 매핑이 있을 때만 생성하므로 복원할 매핑도 필수.
        guard let journal = defaults.dictionary(forKey: journalKey),
            let values = journal["values"] as? [String: Any],
            let mapping = journal["mapping"] as? Data,
            (try? JSONDecoder().decode([String: String].self, from: mapping)) != nil
        else {
            AppLog.error(.config, "Saved layout account switch record is invalid. Account layout changes are paused.")
            return .unreadable
        }
        for key in valueKeys {
            restore(values[key], forKey: key)
        }
        restore(mapping, forKey: mappingKey)
        finish()
        AppLog.info(.config, "restored layout before an interrupted account switch")
        return .restored
    }

    private func restore(_ value: Any?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else if defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
    }
}
