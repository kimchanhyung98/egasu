import Foundation

/// 대시보드 상단의 프로바이더 통합 Total Spend 표시 여부 — 기본 꺼짐.
/// 숨김은 합계 카드에만 적용 — 프로바이더별 지출 지표 배치는 유지.
enum TotalSpendSetting {
    static let key = "showTotalSpend"
    static let defaultValue = false
}
