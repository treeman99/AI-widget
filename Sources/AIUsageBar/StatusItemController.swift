import AppKit
import Combine
import SwiftUI
import UsageCore

/// 메뉴바 항목과 드롭다운 팝오버를 관리한다.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let store: UsageStore
    private var cancellables = Set<AnyCancellable>()
    private var settingsWindow: NSWindow?
    /// 메뉴바 외관은 다크 모드뿐 아니라 **바탕화면 밝기에 따라서도** 바뀐다.
    /// 제목의 색(labelColor, 아이콘 칠)은 그리는 순간의 외관으로 풀리므로 그것만으로 따라가지만,
    /// 버튼 외관이 라이트↔다크로 바뀌면 제목도 한 번 새로 만든다.
    private var appearanceObservation: NSKeyValueObservation?

    /// 마지막으로 버튼에 설정한 제목. 같으면 다시 설정하지 않는다(`updateTitle` 참고).
    private struct RenderedTitle: Equatable {
        let title: MenuBarTitle
        let spoken: String
        let appearance: NSAppearance.Name
    }
    private var renderedTitle = ChangeGate<RenderedTitle>()

    init(store: UsageStore) {
        self.store = store
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        configureButton()
        configurePopover()

        store.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateTitle() }
            .store(in: &cancellables)
        store.$config
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateTitle() }
            .store(in: &cancellables)

        updateTitle()
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(togglePopover)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])

        // 이 알림은 진짜 외관 변화보다 훨씬 자주 온다. AppKit은 메뉴바 복제본(디스플레이마다
        // 하나)을 그릴 때마다 버튼 외관을 복제본의 외관으로 바꿨다가 되돌린다. 그래서
        // `updateTitle`은 바뀐 것이 없으면 버튼을 건드리지 않아야 한다.
        appearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.updateTitle() }
        }
    }

    private func configurePopover() {
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let root = DropdownView(
            store: store,
            onOpenSettings: { [weak self] in self?.openSettings() },
            onQuit: { NSApp.terminate(nil) }
        )
        popover.contentViewController = NSHostingController(rootView: root)
    }

    // MARK: - 메뉴바 제목

    private func updateTitle() {
        guard let button = statusItem.button else { return }
        let now = Date()
        let title = MenuBarTitle(
            snapshot: store.snapshot,
            thresholds: store.config.thresholds,
            staleThreshold: store.config.staleThreshold,
            now: now
        )
        // 화면에는 아이콘과 숫자만 있으므로, VoiceOver에는 서비스 이름을 붙인 문장을 준다.
        // 제목(아이콘 자리에 대체 문자가 든 문자열)이 그대로 읽히지 않게 제목도 같은 문장으로 둔다.
        let spoken = MenuBarAccessibility.label(
            for: store.snapshot, now: now, staleThreshold: store.config.staleThreshold
        )
        let appearance = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) ?? .aqua

        // 바뀐 것이 없으면 버튼을 건드리지 않는다. 같은 제목이라도 설정하면 AppKit이 메뉴바
        // 복제본을 다시 그리고, 그 과정이 버튼 외관을 바꿨다 되돌려 외관 관찰자가 이 함수를
        // 다시 부른다. 무조건 설정하면 이 고리가 쉬지 않고 돌아 CPU 코어 하나를 계속 쓴다.
        guard renderedTitle.pass(RenderedTitle(title: title, spoken: spoken, appearance: appearance)) else {
            return
        }

        button.effectiveAppearance.performAsCurrentDrawingAppearance {
            button.attributedTitle = makeTitle(title)
        }
        button.setAccessibilityTitle(spoken)
        button.setAccessibilityLabel(spoken)
    }

    /// 제목은 `title`만 보고 그린다. 그래야 `title`이 같을 때 화면도 같다.
    private func makeTitle(_ title: MenuBarTitle) -> NSAttributedString {
        let size = NSFont.systemFontSize - 1
        // 서비스는 이름 글자 대신 아이콘으로 구분한다(이름까지 적으면 메뉴바를 너무 많이 차지한다).
        // 굵은 글꼴은 "!"와, 아이콘을 못 만들었을 때의 대체 이름에만 쓴다.
        let labelFont = NSFont.systemFont(ofSize: size, weight: .bold)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        let result = NSMutableAttributedString()

        func append(_ text: String, font: NSFont, color: NSColor) {
            result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        }

        guard !title.items.isEmpty else {
            append("AI …", font: valueFont, color: .labelColor)
            return result
        }

        var first = true
        for item in title.items {
            // 메뉴바는 반투명이라 옅은 색이 배경에 묻힌다. 구분은 색이 아니라 간격으로 준다.
            if !first { append("   ", font: valueFont, color: .labelColor) }
            first = false
            if let icon = ServiceIconImages.attachment(for: item.service, font: valueFont, color: .labelColor) {
                result.append(icon)
                append(" ", font: valueFont, color: .labelColor)
            } else {
                // 빌려 올 아이콘도 SF Symbol도 없을 때만 예전처럼 이름을 적는다.
                append("\(item.service.menuBarLabel) ", font: labelFont, color: .labelColor)
            }

            switch item.value {
            case .failed:
                append("!", font: labelFont, color: .systemRed)
            case .noData:
                append("–", font: valueFont, color: .labelColor)
            case let .percent(text, level, stale):
                let font = level == .critical
                    ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: .bold)
                    : valueFont
                append(text, font: font, color: Self.color(for: level))
                if stale {
                    // 실시간 조회가 안 돼 예전 값을 쓰는 중이라는 표시.
                    append("˟", font: valueFont, color: .labelColor)
                }
            }
        }
        return result
    }

    /// 메뉴바는 밝은 배경과 어두운 배경 양쪽에 올라간다. 두 경우 모두 읽히는 색만 쓴다.
    /// (systemYellow는 밝은 메뉴바에서 거의 안 보여 쓰지 않는다.)
    static func color(for level: ColorThresholds.Level) -> NSColor {
        switch level {
        case .normal: return .labelColor
        case .caution: return .systemOrange
        case .warning: return .systemRed
        case .critical: return .systemRed
        }
    }

    // MARK: - 팝오버

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            guard let button = statusItem.button else { return }
            store.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    // MARK: - 설정 창

    private func openSettings() {
        popover.performClose(nil)

        if settingsWindow == nil {
            let controller = NSHostingController(rootView: SettingsView(store: store))
            let window = NSWindow(contentViewController: controller)
            window.title = "AI Usage 설정"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            // 메뉴바 전용 앱은 비활성화될 때 창을 숨기기 쉬운데, 설정 창은 계속 떠 있어야 한다.
            window.hidesOnDeactivate = false
            window.center()
            settingsWindow = window
        }

        // LSUIElement 앱은 먼저 앱을 활성화해야 창이 키 윈도우가 되고 텍스트 입력이 들어간다.
        // 팝오버가 닫히는 사이클 안에서 바로 하면 포커스를 뺏길 수 있어 다음 런루프로 미룬다.
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.settingsWindow?.makeKeyAndOrderFront(nil)
        }
    }
}
