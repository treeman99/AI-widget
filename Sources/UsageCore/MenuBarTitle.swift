import Foundation

/// 메뉴바 제목에 보이는 내용: 서비스 순서, 숫자, 숫자 색 단계, 오류·예전 값 표시.
///
/// 메뉴바 앱은 제목을 **이 값에서만** 그린다. 그래서 값이 같으면 화면도 같고, 버튼에는 값이
/// 바뀔 때만 다시 설정하면 된다. 갱신이 돌 때마다 무조건 다시 설정하면 안 된다 — 설정할
/// 때마다 AppKit이 메뉴바 복제본을 새로 그리고, 그 과정이 외관 관찰자를 다시 불러 끝없는
/// 다시 그리기 고리가 생긴다(`StatusItemController.updateTitle` 참고).
public struct MenuBarTitle: Equatable, Sendable {
    public enum Value: Equatable, Sendable {
        /// 조회 실패. 빨간 "!"로 그린다.
        case failed
        /// 보여 줄 숫자가 없다. "–"로 그린다.
        case noData
        /// 대표 게이지의 사용률. `stale`이면 예전 값이라는 "˟"를 붙인다.
        case percent(text: String, level: ColorThresholds.Level, stale: Bool)
    }

    public struct Item: Equatable, Sendable {
        public let service: ServiceID
        public let value: Value

        public init(service: ServiceID, value: Value) {
            self.service = service
            self.value = value
        }
    }

    /// 비어 있으면 아직 읽는 중이다("AI …").
    public let items: [Item]

    public init(items: [Item]) {
        self.items = items
    }

    /// 화면에 드러나는 것만 남긴다. 반올림한 숫자가 같고 색 단계와 표시가 같으면, 원래
    /// 퍼센트나 관측 시각이 달라도 같은 값이다.
    public init(snapshot: UsageSnapshot?, thresholds: ColorThresholds, staleThreshold: TimeInterval, now: Date) {
        guard let snapshot else {
            self.init(items: [])
            return
        }
        self.init(items: snapshot.services.map { service in
            let value: Value
            switch service.status {
            case .failed:
                value = .failed
            case .noData:
                value = .noData
            case .ok:
                if let gauge = service.primaryGauge {
                    value = .percent(
                        text: Format.percent(gauge.percent),
                        level: thresholds.level(for: gauge.percent),
                        stale: service.isStale(now: now, threshold: staleThreshold)
                    )
                } else {
                    value = .noData
                }
            }
            return Item(service: service.id, value: value)
        })
    }
}

/// 마지막으로 반영한 값을 기억해, 그와 다른 값만 통과시킨다.
public struct ChangeGate<Value: Equatable> {
    public private(set) var current: Value?

    public init() {}

    /// `value`가 마지막으로 통과한 값과 다르면 기억하고 true, 같으면 false.
    public mutating func pass(_ value: Value) -> Bool {
        if let current, current == value { return false }
        current = value
        return true
    }
}
