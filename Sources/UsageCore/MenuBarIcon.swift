import Foundation

/// 메뉴바에서 서비스를 가리키는 아이콘을 어디서 가져올지.
///
/// 메뉴바에는 이름 글자 대신 아이콘만 둔다(이름까지 적으면 메뉴바를 너무 많이 차지한다).
/// 이 저장소는 공개 저장소라 다른 회사의 로고 파일을 넣어 배포하지 않는다. 대신 이 Mac에
/// 깔린 그 회사의 앱이 **자기 메뉴바 아이콘으로 쓰는 템플릿 이미지**를 실행할 때 빌려 오고,
/// 그 앱이 없으면 macOS 기본 SF Symbol로 대신한다.
public struct MenuBarIconSource: Sendable, Equatable {
    /// 다른 앱 번들 안의 이미지 자원 하나.
    public struct BundledImage: Sendable, Equatable {
        public let bundleIdentifier: String
        /// 확장자와 `@2x` 같은 배율 접미사를 뺀 자원 이름.
        public let resourceName: String

        public init(bundleIdentifier: String, resourceName: String) {
            self.bundleIdentifier = bundleIdentifier
            self.resourceName = resourceName
        }
    }

    /// 앞에서부터 시도한다.
    public let bundledImages: [BundledImage]
    /// 빌려 올 앱이 없을 때 쓰는 SF Symbol 이름. 브랜드 로고가 아니라 모양이 비슷한 기본 기호다.
    public let fallbackSymbolName: String

    public init(bundledImages: [BundledImage], fallbackSymbolName: String) {
        self.bundledImages = bundledImages
        self.fallbackSymbolName = fallbackSymbolName
    }
}

extension ServiceID {
    /// 메뉴바 아이콘의 출처.
    ///
    /// 자원 이름은 각 앱 번들의 `Contents/Resources`에서 확인한 것이다. 앱이 업데이트로 이름을
    /// 바꾸면 조용히 SF Symbol로 넘어갈 뿐 깨지지는 않는다.
    public var menuBarIcon: MenuBarIconSource {
        switch self {
        case .claudeCode:
            // Claude 데스크톱 앱의 메뉴바 아이콘(Claude 스파크).
            return MenuBarIconSource(
                bundledImages: [.init(bundleIdentifier: "com.anthropic.claudefordesktop", resourceName: "TrayIconTemplate")],
                fallbackSymbolName: "asterisk"
            )
        case .codex:
            // OpenAI 데스크톱 앱(번들 ID는 com.openai.codex, 이름은 ChatGPT)의 메뉴바 아이콘(OpenAI 매듭).
            return MenuBarIconSource(
                bundledImages: [.init(bundleIdentifier: "com.openai.codex", resourceName: "chatgptTemplate")],
                fallbackSymbolName: "chevron.left.forwardslash.chevron.right"
            )
        case .gemini:
            // Antigravity/Gemini 쪽은 이 Mac에 빌려 올 앱이 없다. Gemini 표식과 같은 4각 별을 쓴다.
            return MenuBarIconSource(bundledImages: [], fallbackSymbolName: "sparkle")
        }
    }
}

/// 메뉴바 항목의 글자 아닌 부분을 대신 말해 주는 문장.
public enum MenuBarAccessibility {
    /// VoiceOver가 메뉴바 항목에서 읽을 문장. "Claude 11%, Codex 19%, Gemini 12%"
    ///
    /// 화면에는 아이콘과 숫자만 남으므로 서비스 이름은 여기서 말해 준다.
    public static func label(for snapshot: UsageSnapshot?, now: Date, staleThreshold: TimeInterval) -> String {
        guard let snapshot, !snapshot.services.isEmpty else { return "AI 사용량 읽는 중" }
        return snapshot.services
            .map { spokenValue(for: $0, now: now, staleThreshold: staleThreshold) }
            .joined(separator: ", ")
    }

    static func spokenValue(for service: ServiceSnapshot, now: Date, staleThreshold: TimeInterval) -> String {
        let name = service.id.menuBarLabel
        switch service.status {
        case .failed:
            return "\(name) 오류"
        case .noData:
            return "\(name) 데이터 없음"
        case .ok:
            guard let gauge = service.primaryGauge else { return "\(name) 데이터 없음" }
            let stale = service.isStale(now: now, threshold: staleThreshold) ? " 예전 값" : ""
            return "\(name) \(Format.percent(gauge.percent))\(stale)"
        }
    }
}
