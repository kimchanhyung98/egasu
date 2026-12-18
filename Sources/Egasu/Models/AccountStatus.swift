import Foundation

/// 계정의 로컬 인증 준비 상태와 현재 실행의 사용량 확인 결과를 합친 표시 상태.
enum AccountStatus: Equatable {
    case notChecked
    case checking
    case ready
    case sessionExpired(String)
    case signInNeeded(String? = nil)
    case refreshFailed(String)
    /// 한도는 새로 받았고 로컬 이력 일부만 읽지 못한 상태 — 재로그인 불필요.
    case historyIncomplete(String)

    var title: String {
        switch self {
        case .notChecked: L10n.errors("Not Checked")
        case .checking: L10n.errors("Checking")
        case .ready: L10n.errors("Ready")
        case .sessionExpired: L10n.errors("Session Expired")
        case .signInNeeded: L10n.errors("Sign-In Needed")
        case .refreshFailed: L10n.errors("Refresh Failed")
        case .historyIncomplete: L10n.errors("History Incomplete")
        }
    }

    var message: String? {
        switch self {
        case .sessionExpired(let message), .refreshFailed(let message), .historyIncomplete(let message): message
        case .signInNeeded(let message): message
        case .notChecked, .checking, .ready: nil
        }
    }

    var canSwitch: Bool {
        switch self {
        case .sessionExpired, .signInNeeded: false
        case .notChecked, .checking, .ready, .refreshFailed, .historyIncomplete: true
        }
    }
}
