import AppKit
import CoreGraphics
import CoreText
import XCTest
@testable import Jjokview

final class PageTextTests: XCTestCase {
    /// 말풍선은 줄이 제멋대로 바뀌어 띄어쓰기를 무시하고, 인식 오타는 네 글자 이상에서 한 글자까지 봐준다(맨 뒤에).
    func testSearchIgnoresSpacingAndForgivesOneMisreadLetter() {
        func page(_ lines: [String]) -> [PageText.Line] {
            lines.enumerated().map { PageText.Line($1, box: CGRect(x: 0.1, y: 0.1 + Double($0) * 0.1, width: 0.5, height: 0.05)) }
        }
        let pages: [[PageText.Line]?] = [
            page(["오래된 지도가", "다락방에 숨겨져 있었다…!!"]),
            nil,                                         // 아직 안 읽은 쪽
            page(["그럼 '지도' 가 있는 곳으로", "가 보자!"]),
            page(["바닷가로 떠나자."]),
            page(["바닷가로 떠냐자"]),                    // "떠나자"의 한 글자가 잘못 읽힌 줄로 친다
            [],
            page(["The SECRET Map"]),
            page(["그래도 괜찮아"]),
        ]
        let hits = PageText.search("지도", in: pages)
        XCTAssertEqual(hits.map(\.page), [0, 2])
        XCTAssertFalse(hits[0].approximate)
        XCTAssertEqual(String(Array(hits[1].snippet)[hits[1].highlight]), "지도")
        XCTAssertEqual(hits[0].boxes, [pages[0]![0].box])                         // 찾은 줄의 위치
        let across = PageText.search("지도가다락방", in: pages)                     // 줄바꿈 너머
        XCTAssertEqual(across.map(\.page), [0])
        XCTAssertEqual(across[0].boxes.count, 2)                                    // 두 줄에 걸침
        XCTAssertEqual(PageText.search("있는곳", in: pages).map(\.page), [2])        // 띄어쓰기 무시
        let typo = PageText.search("바닷가로떠나", in: pages)
        XCTAssertEqual(typo.map(\.page), [3, 4])                                    // 정확한 쪽이 먼저
        XCTAssertEqual(typo.map(\.approximate), [false, true])
        XCTAssertEqual(PageText.search("그래서", in: pages), [])                     // 세 글자는 정확히만("그래도" 아님)
        XCTAssertEqual(PageText.search("secret map", in: pages).map(\.page), [6])
        XCTAssertEqual(PageText.search("  ", in: pages), [])
        XCTAssertEqual(PageText.search("…!!", in: pages), [])
    }

    /// 복사용 대사: 말풍선 안 줄은 한 문장으로 잇고, 같은 높이의 말풍선은 읽기 방향대로, 쪽 번호 같은 숫자 조각은 뺀다.
    func testDialogueGroupsBubblesInReadingOrder() {
        func line(_ t: String, x: Double, y: Double, w: Double = 0.25) -> PageText.Line {
            PageText.Line(t, box: CGRect(x: x, y: y, width: w, height: 0.02))
        }
        let lines = [
            line("왼쪽 위 말풍선", x: 0.1, y: 0.10), line("첫 줄 다음 줄", x: 0.1, y: 0.125),
            line("오른쪽 위", x: 0.6, y: 0.12), line("말풍선입니다", x: 0.6, y: 0.145),
            line("아래 말풍선", x: 0.4, y: 0.60),
            line("42", x: 0.05, y: 0.95, w: 0.04),
        ]
        XCTAssertEqual(PageText.dialogue(lines, rightToLeft: false),
                       "왼쪽 위 말풍선 첫 줄 다음 줄\n\n오른쪽 위 말풍선입니다\n\n아래 말풍선")
        XCTAssertEqual(PageText.dialogue(lines, rightToLeft: true),
                       "오른쪽 위 말풍선입니다\n\n왼쪽 위 말풍선 첫 줄 다음 줄\n\n아래 말풍선")
        XCTAssertEqual(PageText.dialogue([line("7", x: 0.5, y: 0.9)], rightToLeft: false), "")
        // 펼침면: 왼쪽 쪽을 위에서 아래까지 다 읽고 오른쪽 쪽으로(높이가 같아도 쪽을 넘지 않는다).
        let spread = [
            line("왼쪽 쪽 위", x: 0.1, y: 0.1, w: 0.15), line("오른쪽 쪽 위", x: 0.6, y: 0.1, w: 0.15),
            line("왼쪽 쪽 아래", x: 0.3, y: 0.7, w: 0.15),
        ]
        XCTAssertEqual(PageText.dialogue(spread, rightToLeft: false, spread: true), "왼쪽 쪽 위\n\n왼쪽 쪽 아래\n\n오른쪽 쪽 위")
        XCTAssertEqual(PageText.dialogue(spread, rightToLeft: true, spread: true), "오른쪽 쪽 위\n\n왼쪽 쪽 위\n\n왼쪽 쪽 아래")
        // 다른 칸(가로로 멀리)에서 조금 더 위에 있는 말풍선은 같은 행으로 보고 읽기 방향대로.
        let panels = [line("오른쪽 칸 조금 위", x: 0.8, y: 0.09, w: 0.1), line("왼쪽 칸", x: 0.5, y: 0.13, w: 0.1)]
        XCTAssertEqual(PageText.dialogue(panels, rightToLeft: false), "왼쪽 칸\n\n오른쪽 칸 조금 위")
        // 같은 칸에서 비스듬히 쌓인 말풍선(가로로 붙음)은 위의 것을 먼저.
        let stacked = [line("위 말풍선", x: 0.10, y: 0.06, w: 0.08), line("아래 말풍선", x: 0.02, y: 0.11, w: 0.08)]
        XCTAssertEqual(PageText.dialogue(stacked, rightToLeft: false), "위 말풍선\n\n아래 말풍선")
        // 크게 그린 효과음은 옆 말풍선에 섞지 않는다.
        let sfx = [line("오늘 저녁엔", x: 0.4, y: 0.40), line("비가 올까", x: 0.4, y: 0.42),
                   PageText.Line("쾅", box: CGRect(x: 0.45, y: 0.41, width: 0.2, height: 0.15))]
        XCTAssertEqual(PageText.dialogue(sfx, rightToLeft: false), "오늘 저녁엔 비가 올까\n\n쾅")
        // 키 큰 효과음 옆에 위아래로 쌓인 두 말풍선은 위의 것 먼저(행 전체 영역과 비교하면 x로만 정렬돼 뒤집혔다).
        let tall = [PageText.Line("쿵", box: CGRect(x: 0.7, y: 0.1, width: 0.2, height: 0.4)),
                    line("위 말풍선", x: 0.20, y: 0.12, w: 0.15), line("아래 말풍선", x: 0.10, y: 0.30, w: 0.15)]
        XCTAssertEqual(PageText.dialogue(tall, rightToLeft: false), "위 말풍선\n\n아래 말풍선\n\n쿵")
        XCTAssertEqual(PageText.dialogue([line("123", x: 0.5, y: 0.9)], rightToLeft: false), "")   // 세 자리 쪽 번호
    }

    /// 두 쪽 스캔을 반씩 볼 때 강조 상자는 그 반의 좌표로 바뀌고, 다른 반에 있으면 그리지 않는다.
    func testHighlightBoxesFollowSplitHalves() {
        let r = CGRect(x: 0.6, y: 0.2, width: 0.2, height: 0.1)
        XCTAssertEqual(SearchHighlightLayer.visible(r, in: .full), r)
        XCTAssertNil(SearchHighlightLayer.visible(r, in: .left))
        let right = SearchHighlightLayer.visible(r, in: .right)!
        XCTAssertEqual(right.minX, 0.2, accuracy: 1e-9)
        XCTAssertEqual(right.width, 0.4, accuracy: 1e-9)
        XCTAssertEqual(right.minY, 0.2, accuracy: 1e-9)
        let straddle = SearchHighlightLayer.visible(CGRect(x: 0.4, y: 0, width: 0.2, height: 0.1), in: .left)!
        XCTAssertEqual(straddle.minX, 0.8, accuracy: 1e-9)
        XCTAssertEqual(straddle.width, 0.2, accuracy: 1e-9)
    }

    func testRecognizesKoreanDialogue() {
        let image = render(["오래된 지도는 내 가방 속에 있어!", "등대지기의 약속을 지켜라"], width: 600, height: 850, top: 200)
        let lines = PageText.recognize(image, languages: ["ko-KR", "en-US"])
        let hit = PageText.search("지도는", in: [lines]).first
        XCTAssertNotNil(hit, "\(lines)")
        XCTAssertFalse(PageText.search("등대지기의약속", in: [lines]).isEmpty, "\(lines)")
        // 줄 위치: 첫 줄은 위에서 200px(850 중) 근처, 왼쪽 30px부터.
        if let box = hit?.boxes.first {
            XCTAssertEqual(box.minY, 175.0 / 850, accuracy: 0.05, "\(box)")
            XCTAssertEqual(box.minX, 30.0 / 600, accuracy: 0.05, "\(box)")
        }
    }

    /// 괄호 속 한자는 번체 중국어로 다시 읽어 바꾸고, 괄호 속이 한글이면 그대로 둔다.
    func testHanjaInParenthesesIsReread() {
        let image = render(["도서관(圖書館)의 비밀", "오늘은 (추석 특집호) 입니다", "그는 (웃음) 떠났다", "이건 칼(검)이다",
                            "(웃음!) 정말이야", "((겹괄호)) 줄"],
                           width: 700, height: 600, top: 100, fontSize: 34)
        let lines = PageText.recognize(image, languages: ["ko-KR", "en-US"]) ?? []
        let text = lines.map(\.text).joined(separator: " / ")
        XCTAssertTrue(text.contains("圖書館"), text)
        XCTAssertTrue(text.contains("추석"), text)
        XCTAssertTrue(text.contains("(웃음)"), text)
        XCTAssertTrue(text.contains("(검)"), text)
        XCTAssertTrue(text.contains("웃음!"), text)            // 문장부호가 섞여도 한글
        XCTAssertTrue(text.contains("겹괄호"), text)           // 겹괄호 줄은 손대지 않는다
        XCTAssertFalse(PageText.search("도서관", in: [lines]).isEmpty, text)
    }

    /// 세로로 긴 웹툰 조각은 띠로 잘라 읽는다. 맨 아래 대사까지 읽혀야 한다.
    func testTallStripIsReadInBands() {
        let image = render(["마지막 화의 대사입니다"], width: 600, height: 9000, top: 8700, fontSize: 24)
        let lines = PageText.recognize(image, languages: ["ko-KR", "en-US"])
        let hit = PageText.search("마지막화의대사", in: [lines]).first
        XCTAssertNotNil(hit, "\(lines)")
        // 띠 안의 위치를 쪽 전체 기준으로 옮겼는지(위에서 8700px 근처).
        if let box = hit?.boxes.first { XCTAssertEqual(box.minY, 8680.0 / 9000, accuracy: 0.01, "\(box)") }
    }

    /// 읽기 화면처럼 뒤집힌 좌표 문서 뷰 안의 쪽 레이어에 상자를 얹고 그려 본다. 위쪽(0.1)에 둔 상자는
    /// 문서 위쪽에 둔 기준 레이어와 같은 쪽에 그려져야 한다. `render(in:)`은 뒤집힌 문서를 화면과 반대로 그리므로
    /// 절대 위치가 아니라 기준 레이어(세로 보기에서 1쪽이 놓이는 자리, y=0)와 비교한다.
    func testHighlightIsDrawnWhereTheLineIs() throws {
        let w = 200, ht = 400
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: ht))
        doc.wantsLayer = true
        let window = NSWindow(contentRect: doc.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = doc
        let part = CALayer()
        part.frame = doc.bounds
        part.backgroundColor = CGColor(gray: 1, alpha: 1)
        doc.layer!.addSublayer(part)
        func rows(where match: (UInt8, UInt8, UInt8) -> Bool) -> [Int] {
            var px = [UInt8](repeating: 0, count: w * ht * 4)
            let ctx = CGContext(data: &px, width: w, height: ht, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            doc.layer!.render(in: ctx)
            return (0..<ht).filter { y in (0..<w).contains { x in let i = (y * w + x) * 4; return match(px[i], px[i + 1], px[i + 2]) } }
        }
        // 기준: 문서 위쪽 띠(y 0~100)에 놓은 파란 레이어가 어느 줄에 그려지는지.
        let probe = CALayer()
        probe.frame = CGRect(x: 0, y: 0, width: w, height: 100)
        probe.backgroundColor = CGColor(red: 0, green: 0, blue: 1, alpha: 1)
        doc.layer!.addSublayer(probe)
        let blue = rows { r, _, b in b > 200 && r < 50 }
        probe.removeFromSuperlayer()
        let topIsLowRows = (blue.first ?? 0) < ht / 2

        let h = SearchHighlight(id: 1, bookKey: "k", page: 0, boxes: [CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.05)])
        SearchHighlightLayer.apply(h, on: part, bookKey: "k", part: PagePart(page: 0, half: .full))
        let yellow = rows { r, _, b in r > 180 && b < 150 }
        XCTAssertFalse(yellow.isEmpty)
        let mid = Double(yellow.reduce(0, +)) / Double(max(yellow.count, 1)) / Double(ht)
        XCTAssertEqual(topIsLowRows ? mid : 1 - mid, 0.125, accuracy: 0.05, "highlight at \(mid), page top at low rows: \(topIsLowRows)")
        // 다른 쪽이거나 강조가 없으면 지운다.
        SearchHighlightLayer.apply(nil, on: part, bookKey: "k", part: PagePart(page: 0, half: .full))
        XCTAssertTrue(part.sublayers?.isEmpty ?? true)
        _ = window
    }

    /// 암호로 푼 책은 인식 결과를 디스크에 남기지 않는다. 암호 없는 책은 남겨 다음에 바로 검색된다.
    func testEncryptedBookTextIsNotSavedToDisk() throws {
        ArchivePasswords.shared.removeAll()
        defer { ArchivePasswords.shared.removeAll() }
        let src = Bundle(for: Self.self).url(forResource: "enc_zipcrypto", withExtension: "zip")!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-enc.zip")
        try FileManager.default.copyItem(at: src, to: url)
        let cache = ArchiveCache()
        var key = ""
        XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache)) {
            if case ArchivePasswordError.required(_, let k) = $0 { key = k }
        }
        ArchivePasswords.shared.setEntered("jjok-pw", for: key)
        let encrypted = try BookLoader.load(.archive(url), cache: cache)
        let plain = try BookLoader.load(.archive(Bundle(for: Self.self).url(forResource: "pages", withExtension: "cbt")!), cache: ArchiveCache())
        XCTAssertTrue(encrypted.isEncrypted)
        XCTAssertFalse(plain.isEncrypted)
        let languages = PageText.languages
        for b in [encrypted, plain] { PageTextCache.remove(b.fingerprint) }
        defer { for b in [encrypted, plain] { PageTextCache.remove(b.fingerprint) } }

        let indexer = PageTextIndexer(isEnabled: { true })
        for book in [encrypted, plain] {
            indexer.start(book)
            // 빌드 직후 첫 Vision 호출은 모델을 올리느라 30초를 넘기기도 한다.
            let deadline = Date().addingTimeInterval(120)
            while indexer.isRunning, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertEqual(indexer.done, book.pages.count)
        }
        XCTAssertTrue(PageTextCache.load(encrypted.fingerprint, languages: languages).isEmpty)
        XCTAssertEqual(PageTextCache.load(plain.fingerprint, languages: languages).count, plain.pages.count)
    }

    /// 암호 걸린 묶음 zip(권 zip 여러 개). 안쪽 권 zip은 암호가 없어도 바깥을 암호로 풀었으니 암호 책이다
    /// (인식 글자를 디스크에 쓰면 안 된다). 이미지 없이 권 zip만 든 묶음은 0.2.2까지 암호를 묻지도 않고 열리지 않았다.
    func testVolumesInsideEncryptedBundleCountAsEncrypted() throws {
        for name in ["enc_bundle", "enc_bundle_cover"] {
            ArchivePasswords.shared.removeAll()
            defer { ArchivePasswords.shared.removeAll() }
            let src = Bundle(for: Self.self).url(forResource: name, withExtension: "zip")!
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name + ".zip")
            try FileManager.default.copyItem(at: src, to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let cache = ArchiveCache()
            let shelf = try BookLoader.shelf(for: url, cache: cache)
            guard let vol = shelf.volumes.first(where: { if case .nested = $0 { return true } else { return false } }) else {
                return XCTFail("\(name): no nested volume in \(shelf.volumes)")
            }
            var key = ""
            XCTAssertThrowsError(try BookLoader.load(vol, cache: cache), name) {
                guard case ArchivePasswordError.required(_, let k) = $0 else { return XCTFail("\(name): \($0)") }
                key = k
            }
            ArchivePasswords.shared.setEntered("jjok-pw", for: key)
            let book = try BookLoader.load(vol, cache: cache)
            XCTAssertEqual(book.pages.count, 1, name)
            XCTAssertTrue(book.isEncrypted, name)
        }
    }

    private func render(_ lines: [String], width: Int, height: Int, top: Int, fontSize: CGFloat = 28) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("AppleSDGothicNeo-Bold" as CFString, fontSize, nil)
        for (i, line) in lines.enumerated() {
            let s = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])
            ctx.textPosition = CGPoint(x: 30, y: CGFloat(height - top) - CGFloat(i) * fontSize * 1.6)
            CTLineDraw(CTLineCreateWithAttributedString(s), ctx)
        }
        return ctx.makeImage()!
    }
}
