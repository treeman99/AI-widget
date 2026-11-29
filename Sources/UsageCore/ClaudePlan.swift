import Foundation

/// Claude 구독 등급 식별자를 현재 공식 요금제 이름으로 바꾼다.
///
/// 2026-10-30에 개인 요금제 이름이 바뀌었다. 가격은 그대로다.
///
/// | 예전 이름        | 지금 이름 | 식별자 (`rateLimitTier`)                        |
/// |------------------|-----------|-------------------------------------------------|
/// | Free             | Free      |                                                 |
/// | Pro              | Pro       |                                                 |
/// | Max 5x ($100)    | Max       | `default_claude_max_5x` (이 맥에서 실측)        |
/// | Max 20x ($200)   | Ultra     | `default_claude_max_20x` (이 맥에서 실측)       |
///
/// Team은 Standard / Premium 좌석으로 나뉘고, 그 위가 Enterprise다.
///
/// 내부 식별자는 옛 이름을 그대로 쓰는 것으로 보인다. 공식 가격 페이지는 Free/Pro/Max/Ultra만
/// 쓰지만 Ultra 결제 링크의 플랜 ID는 아직 `max_20x`다. 그래서 식별자를 글자 그대로 옮기면
/// 개편 뒤에는 어디에도 없는 "Max 5x"가 나온다. Ultra로 바꾼 계정의 프로필
/// (`~/.claude.json`의 `organizationRateLimitTier`)에서 `default_claude_max_20x`를 직접 봤다
/// (2026-11-29). 나중에 `ultra`가 들어간 새 이름으로 바뀌어도 Ultra로 읽히게 해 두었다.
///
/// **새 등급이 나오면 `rules`만 고친다.** 다른 곳은 이 표를 통해서만 이름을 얻는다
/// (`Credentials.claudeAccountPlanLabel`, `Credentials.Claude.planLabel`,
/// `AppConfig.claudePlanLabel`의 정규화).
public enum ClaudePlan {

    /// 식별자에 이 낱말이 모두 들어 있으면 `name`으로 보여준다.
    struct Rule {
        let words: Set<String>
        let name: String
    }

    /// 위에서부터 처음 맞는 규칙을 쓴다. 더 구체적인 규칙을 위에 둔다
    /// (`max` + `20x`가 `max`보다 먼저 와야 Ultra가 Max로 읽히지 않는다).
    ///
    /// 낱말은 식별자를 소문자로 바꿔 영숫자가 아닌 글자에서 자른 것이다. `default_claude_max_5x`,
    /// `max`, 설정 파일에 남은 `Max 20x`가 모두 같은 표로 읽힌다.
    ///
    /// 배수가 낯선 `max`(예: `max_10x`)도 Max로 읽힌다. 그런 식별자가 실제로 보이면 여기에
    /// 줄을 추가한다.
    static let rules: [Rule] = [
        Rule(words: ["ultra"], name: "Ultra"),
        Rule(words: ["max", "20x"], name: "Ultra"),  // 옛 Max 20x
        Rule(words: ["max", "5x"], name: "Max"),     // 옛 Max 5x
        Rule(words: ["max"], name: "Max"),           // subscriptionType "max"는 배수가 없다
        Rule(words: ["pro"], name: "Pro"),
        Rule(words: ["free"], name: "Free"),
        Rule(words: ["team", "premium"], name: "Team Premium"),
        Rule(words: ["team", "standard"], name: "Team Standard"),
        Rule(words: ["team"], name: "Team"),
        Rule(words: ["enterprise"], name: "Enterprise"),
    ]

    /// 등급을 가리지 않는 낱말. `default_claude_ai`의 `claude_ai`는 제품 이름(claude.ai)이다.
    static let noiseWords: Set<String> = ["default", "claude", "ai"]

    /// Claude Code 자격증명의 두 필드에서 표시 이름을 만든다.
    ///
    /// 둘 다 표에 있으면 `rateLimitTier`가 이긴다. `subscriptionType`은 Max와 Ultra를 똑같이
    /// `max`로 적을 수 있지만 등급 식별자에는 배수가 붙는다. 어느 쪽도 표에 없으면 사람이 읽을
    /// 만하게 다듬어 보여준다 — 원문을 그대로 노출하지도, 버리지도 않는다.
    public static func label(rateLimitTier: String?, subscriptionType: String?) -> String? {
        let candidates = [rateLimitTier, subscriptionType].compactMap { $0 }
        for candidate in candidates {
            if let name = knownName(for: candidate) { return name }
        }
        for candidate in candidates {
            if let name = humanized(candidate) { return name }
        }
        return nil
    }

    /// 설정 파일에 저장된 라벨을 현재 이름으로 맞춘다. "Max 5x" → "Max", "Max 20x" → "Ultra".
    ///
    /// 표에 없는 라벨은 사용자가 직접 적은 것일 수 있으므로 손대지 않는다. 비었으면 nil.
    public static func normalizedLabel(_ label: String?) -> String? {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return knownName(for: trimmed) ?? trimmed
    }

    /// 표에 있는 식별자면 현재 이름, 아니면 nil.
    static func knownName(for identifier: String) -> String? {
        let present = Set(words(in: identifier))
        guard !present.isEmpty else { return nil }
        return rules.first { $0.words.isSubset(of: present) }?.name
    }

    /// 표에 없는 식별자를 읽을 만하게 다듬는다. `default_claude_mega_plan` → "Mega Plan".
    /// 의미 있는 낱말이 하나도 없으면(`default`, `default_claude_ai`) nil.
    static func humanized(_ identifier: String) -> String? {
        let parts = words(in: identifier)
        guard !parts.isEmpty else { return nil }
        return parts.map { word in
            // "10x"는 배수라 그대로 둔다. 나머지는 첫 글자만 대문자로.
            isMultiplier(word) ? word : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    static func words(in identifier: String) -> [String] {
        identifier.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { !noiseWords.contains($0) }
    }

    private static func isMultiplier(_ word: String) -> Bool {
        word.count >= 2 && word.hasSuffix("x") && word.dropLast().allSatisfy { $0.isASCII && $0.isNumber }
    }
}
