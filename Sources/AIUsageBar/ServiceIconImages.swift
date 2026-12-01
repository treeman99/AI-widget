import AppKit
import UsageCore

/// 메뉴바 제목 안에 끼울 서비스 아이콘을 만든다.
///
/// 아이콘은 모양만 쓰고 색은 글자와 같은 색으로 칠한다. 메뉴바는 바탕화면 밝기에 따라
/// 밝아졌다 어두워졌다 하므로, 원본 색 그대로 그리면 어느 한쪽에서 묻힌다.
@MainActor
enum ServiceIconImages {
    /// 아이콘 그림(투명 여백을 뺀 부분)의 긴 변. 다른 메뉴바 아이콘과 같은 16pt다.
    /// 14pt로 줄이면 1배율 모니터에서 Claude 스파크의 빛살과 OpenAI 매듭의 선이 뭉개져 구분이 어렵다.
    static let side: CGFloat = 16

    /// 서비스별 아이콘 모양(흰색 = 칠할 곳). 앱이 떠 있는 동안 출처가 바뀔 일이 없어 한 번만 만든다.
    /// 끝내 못 만든 서비스는 `.some(nil)`로 기억해 다시 시도하지 않는다.
    private static var masks: [ServiceID: CGImage?] = [:]

    /// 아이콘을 `color`로 칠해 글자 사이에 끼울 수 있는 문자열로 돌려준다.
    /// 아이콘을 하나도 만들지 못했으면 nil — 호출한 쪽이 이름 글자로 대신한다.
    static func attachment(for id: ServiceID, font: NSFont, color: NSColor) -> NSAttributedString? {
        guard let mask = mask(for: id) else { return nil }

        let aspect = CGFloat(mask.width) / CGFloat(mask.height)
        let size = aspect >= 1
            ? NSSize(width: side, height: side / aspect)
            : NSSize(width: side * aspect, height: side)

        // 색은 그리는 순간에 정한다. 이때 현재 외관이 메뉴바 버튼의 외관이라 labelColor 같은
        // 다이내믹 색이 글자와 똑같이 풀린다.
        let image = NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.clip(to: rect, mask: mask)
            color.setFill()
            context.fill(rect)
            context.restoreGState()
            return true
        }
        image.accessibilityDescription = id.menuBarLabel

        let attachment = NSTextAttachment()
        attachment.image = image
        // 숫자(대문자 높이)의 가운데에 아이콘의 가운데를 맞춘다. 1배율 모니터에서도 번지지 않게
        // 반 포인트가 아니라 정수 포인트로 반올림한다.
        let y = ((font.capHeight - size.height) / 2).rounded()
        attachment.bounds = CGRect(x: 0, y: y, width: size.width, height: size.height)

        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.font, value: font, range: NSRange(location: 0, length: result.length))
        return result
    }

    // MARK: - 아이콘 모양 만들기

    private static func mask(for id: ServiceID) -> CGImage? {
        if let cached = masks[id] { return cached }
        let made = makeMask(for: id)
        masks[id] = .some(made)
        return made
    }

    private static func makeMask(for id: ServiceID) -> CGImage? {
        let source = id.menuBarIcon
        for borrowed in source.bundledImages {
            if let image = bundledImage(borrowed), let mask = trimmedMask(of: image) {
                return mask
            }
        }
        // 크게 그려 두고 잘라 쓰므로 포인트 크기는 넉넉하게 준다.
        let configuration = NSImage.SymbolConfiguration(pointSize: 64, weight: .semibold)
        if let symbol = NSImage(systemSymbolName: source.fallbackSymbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) {
            return trimmedMask(of: symbol)
        }
        return nil
    }

    /// 다른 앱 번들 안의 이미지. `image(forResource:)`가 `@2x`/`@3x` 파일까지 함께 읽는다.
    private static func bundledImage(_ borrowed: MenuBarIconSource.BundledImage) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: borrowed.bundleIdentifier),
              let bundle = Bundle(url: url) else { return nil }
        return bundle.image(forResource: borrowed.resourceName)
    }

    /// 그림을 큰 비트맵에 그린 뒤 불투명한 부분만 잘라, 그 알파 값을 회색조 마스크로 돌려준다.
    ///
    /// 앱마다 아이콘 캔버스 안의 여백이 다르다(Claude는 24pt 안에 16pt, OpenAI는 18pt 안에
    /// 17pt). 여백째로 같은 크기에 맞추면 그림 크기가 들쭉날쭉해지므로 여백을 걷어 낸다.
    private static func trimmedMask(of image: NSImage) -> CGImage? {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = 128 / longest
        let width = Int((image.size.width * scale).rounded(.up))
        let height = Int((image.size.height * scale).rounded(.up))

        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()

        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[(y * width + x) * 4 + 3] }

        // 메모리의 행 순서 그대로 경계를 찾는다(0행이 그림의 위쪽). 마스크도 같은 순서로 만든다.
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where alpha(x, y) > 8 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }

        let maskWidth = maxX - minX + 1
        let maskHeight = maxY - minY + 1
        var gray = [UInt8](repeating: 0, count: maskWidth * maskHeight)
        for y in 0..<maskHeight {
            for x in 0..<maskWidth {
                gray[y * maskWidth + x] = alpha(minX + x, minY + y)
            }
        }
        guard let provider = CGDataProvider(data: Data(gray) as CFData) else { return nil }
        // 알파 없는 DeviceGray 이미지는 clip(to:mask:)에서 값 그대로 투명도로 쓰인다.
        return CGImage(
            width: maskWidth, height: maskHeight, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: maskWidth, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}
