import Foundation

enum ProviderRefreshContext {
    @TaskLocal static var isManual = false
    @TaskLocal static var isResetClaim = false
}

/// 기존 로그인이나 로컬 사용 기록을 공통 지표로 정규화하는 프로바이더.
/// 숫자는 표시 문자열로 변환하지 않고 지표의 값과 단위로 전달. `.text`는 로컬 API 안내용으로만 사용.
@MainActor
protocol ProviderRuntime: AnyObject {
    var provider: Provider { get }
    var widgetDescriptors: [WidgetDescriptor] { get }
    /// 스캔 실패의 nil 통계는 같은 조회일의 이전 값 유지. 확인된 빈 배열은 그대로 반영.
    var retainsDedicatedSpendOnScanFailure: Bool { get }

    /// 조회 실패는 해당 오류를 담은 스냅샷으로 반환. 과거 값이나 빈 결과를 새 조회 성공으로 처리하지 않음.
    /// 오류 타입이 있으면 `ProviderSnapshot.error(provider:error:)`로 진단 분류까지 전달.
    func refresh() async -> ProviderSnapshot

    /// 자동 활성화를 위한 로컬 로그인·사용 흔적 검사. 서버 인증 성공 여부와는 별개.
    /// `refresh()`의 인증 출처와 사용 가능 조건을 재사용하며 네트워크 요청은 금지.
    /// 스레드를 차단하는 읽기는 `loadOffMainActor`로 실행.
    func hasLocalCredentials() async -> Bool
}

/// 현재 로컬 인증으로 캐시 귀속을 확인하는 프로바이더.
@MainActor
protocol CredentialBoundSnapshotProvider: ProviderRuntime {
    func currentIdentityKey(allowKeychainInteraction: Bool) async -> String?
}

extension ProviderRuntime {
    var retainsDedicatedSpendOnScanFailure: Bool { false }

    func hasSoftLimitQuota(in lines: [MetricLine]) -> Bool {
        let descriptors = widgetDescriptors
        return lines.contains { line in
            guard case let .progress(label, _, _, _, _, duration, _) = line else { return false }
            return descriptors.contains {
                $0.metricLabel == label && $0.supportsSoftLimit(.all, periodDurationMs: duration)
            }
        }
    }
}

/// 동기 인증 읽기를 MainActor 밖에서 실행해 Keychain·파일 접근 중 UI 응답 유지.
/// 분리된 작업은 호출자 취소로 자동 중단되지 않으므로 반환 뒤 취소 여부는 호출자가 확인.
func loadOffMainActor<T: Sendable>(_ load: @escaping @Sendable () -> T) async -> T {
    await Task.detached(priority: .utility, operation: load).value
}

/// 동기 인증 읽기를 MainActor 밖에서 실행하며 부재와 접근 실패를 구분해 전달.
func loadOffMainActor<T: Sendable>(_ load: @escaping @Sendable () throws -> T) async throws -> T {
    try await Task.detached(priority: .utility, operation: load).value
}
