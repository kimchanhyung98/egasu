import Foundation

/// 대시보드 푸터, 로그, 사용 통계에 사용하는 앱 버전.
/// `CFBundleShortVersionString`을 그대로 읽음. 버전이 없으면 `0.0.0-dev` 사용.
enum AppInfo {
    static var version: String {
        version(in: Bundle.main.infoDictionary ?? [:])
    }

    private static func version(in info: [String: Any]) -> String {
        (info["CFBundleShortVersionString"] as? String) ?? "0.0.0-dev"
    }

    /// 신고용 미리보기와 복사에 사용하는 공개 정보만 포함.
    static func systemInformation(info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> String {
        let build = (info["CFBundleVersion"] as? String)?.nilIfEmpty.map { " (\($0))" } ?? ""
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif
        return "egasu \(version(in: info))\(build)\nmacOS \(TelemetryConfig.osVersion)\n\(architecture)"
    }
}
