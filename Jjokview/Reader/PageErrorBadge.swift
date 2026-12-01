import AppKit

/// 읽거나 디코딩하지 못한 쪽 위에 띄우는 안내. 빈 검은 칸만 보이면 고장인지 로딩 중인지 알 수 없다.
enum PageErrorBadge {
    private static let name = "pageError"

    static func show(on layer: CALayer, message: String, scale: CGFloat) {
        clear(layer)
        let text = CATextLayer()
        text.name = name
        text.string = String(localized: "This page couldn’t be shown") + "\n" + message
        text.font = NSFont.systemFont(ofSize: 13)
        text.fontSize = 13
        let bg = ReaderBackground.current
        text.foregroundColor = NSColor(white: bg == .white ? 0.30 : 0.75, alpha: 1).cgColor
        text.alignmentMode = .center
        text.isWrapped = true
        text.contentsScale = scale
        let w = min(layer.bounds.width - 24, 360)
        text.frame = CGRect(x: (layer.bounds.width - w) / 2, y: layer.bounds.midY - 30, width: max(w, 40), height: 60)
        layer.addSublayer(text)
        layer.backgroundColor = bg.placeholder   // 흰 배경에서 어두운 덩어리가 튀지 않게
    }

    static func isShown(on layer: CALayer) -> Bool { layer.sublayers?.contains { $0.name == name } ?? false }

    static func clear(_ layer: CALayer) {
        layer.sublayers?.filter { $0.name == name }.forEach { $0.removeFromSuperlayer() }
    }
}
