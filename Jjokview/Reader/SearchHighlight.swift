import AppKit

/// 대사 검색 결과를 눌러 간 쪽에서 찾은 줄을 잠깐 강조한다. 결과 목록에서 갔을 때만 생기고 몇 초 뒤 사라진다.
struct SearchHighlight: Equatable {
    let id: Int
    let bookKey: String
    let page: Int
    /// 쪽 기준 0~1, 왼쪽 위 원점(`PageText.Line.box`).
    let boxes: [CGRect]

    static let duration: Double = 3.0
}

/// 쪽 레이어 위에 강조 상자를 얹는다. 레이어를 다시 배치할 때마다 불러도 되고(같은 강조면 위치만 맞춘다),
/// 다른 쪽·다른 책이거나 강조가 없으면 지운다. 쪽 레이어 안에서 y=0이 위다(문서 뷰가 뒤집힌 좌표라 하위 레이어도 따른다).
enum SearchHighlightLayer {
    private static let name = "searchHighlight"

    static func apply(_ h: SearchHighlight?, on layer: CALayer, bookKey: String, part: PagePart) {
        let existing = layer.sublayers?.first { $0.name == name }
        guard let h, h.bookKey == bookKey, h.page == part.page else { existing?.removeFromSuperlayer(); return }
        let rects = h.boxes.compactMap { visible($0, in: part.half) }
        guard !rects.isEmpty else { existing?.removeFromSuperlayer(); return }

        let host: CALayer
        if let existing, existing.value(forKey: "hid") as? Int == h.id {
            host = existing
        } else {
            existing?.removeFromSuperlayer()
            host = CALayer()
            host.name = name
            host.setValue(h.id, forKey: "hid")
            host.zPosition = 10
            layer.addSublayer(host)
            // 나타나서 잠시 머문 뒤 사라진다. 끝난 뒤에도 투명하게 남아 있다가 다음 배치 때 지워진다.
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 1, 1, 0]
            fade.keyTimes = [0, 0.08, 0.72, 1]
            fade.duration = SearchHighlight.duration
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
            host.add(fade, forKey: "fade")
        }
        host.frame = layer.bounds
        var boxes = host.sublayers ?? []
        while boxes.count < rects.count {
            let b = CALayer()
            b.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.32).cgColor
            b.borderColor = NSColor.systemYellow.cgColor
            b.borderWidth = 2
            b.cornerRadius = 4
            host.addSublayer(b)
            boxes.append(b)
        }
        while boxes.count > rects.count { boxes.removeLast().removeFromSuperlayer() }
        let size = layer.bounds.size
        for (b, r) in zip(boxes, rects) {
            b.frame = CGRect(x: r.minX * size.width, y: r.minY * size.height,
                             width: r.width * size.width, height: r.height * size.height).insetBy(dx: -5, dy: -4)
        }
    }

    /// 두 쪽 스캔을 반씩 보여줄 때는 그 반 안의 좌표로 바꾼다. 다른 반에 있으면 nil.
    static func visible(_ r: CGRect, in half: PagePart.Half) -> CGRect? {
        switch half {
        case .full: return r
        case .left, .right:
            let x0 = half == .left ? 0.0 : 0.5
            let clipped = r.intersection(CGRect(x: x0, y: 0, width: 0.5, height: 1))
            guard !clipped.isNull, clipped.width > 0 else { return nil }
            return CGRect(x: (clipped.minX - x0) * 2, y: clipped.minY, width: clipped.width * 2, height: clipped.height)
        }
    }
}
