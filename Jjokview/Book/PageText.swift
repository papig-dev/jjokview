import CoreGraphics
import Foundation
import ImageIO
import Vision

/// 쪽 글자(말풍선 대사) 인식과 검색. 인식은 기기 안의 Vision 글자 인식만 쓴다(네트워크 없음).
///
/// 2026-12 실측(만화 한 권 170여 쪽, 쪽당 약 480×680): 한국어 말풍선은 대부분 맞게 읽고 가끔 한두 글자가 틀린다.
/// 크게 그린 효과음·세로쓰기는 잘 못 읽는다. 권 하나 약 30초(.accurate). 내장 언어 모델로 줄거리를 묻는 건
/// 같은 실험에서 답을 지어내 넣지 않았다 — 여기서는 찾은 글자를 그대로 보여주기만 한다.
enum PageText {
    /// 인식한 한 줄과 쪽 안의 위치(이미지 기준 0~1, 왼쪽 위가 원점). 위치는 검색 결과로 간 쪽에서 그 줄을 강조할 때 쓴다.
    struct Line: Codable, Equatable {
        var text: String
        var box: CGRect

        init(_ text: String, box: CGRect = .zero) {
            self.text = text
            self.box = box
        }

        private enum CodingKeys: String, CodingKey { case t, b }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = try c.decode(String.self, forKey: .t)
            let b = (try? c.decode([Double].self, forKey: .b)) ?? []
            box = b.count == 4 ? CGRect(x: b[0], y: b[1], width: b[2], height: b[3]) : .zero
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(text, forKey: .t)
            // 소수 넷째 자리면 2000px 쪽에서 0.2px. 파일이 작아진다.
            try c.encode([box.minX, box.minY, box.width, box.height].map { ($0 * 10_000).rounded() / 10_000 }, forKey: .b)
        }
    }

    /// 인식 언어. 맥 언어가 한·일·중이면 그 언어(+영어)로, 아니면 영어 + 언어 자동 감지(`run`).
    /// 영어만 주면 한글 쪽을 하나도 못 읽고, 자동 감지는 정확도는 같지만 두 배 느렸다(170여 쪽 27초 → 60초, 실측).
    static var languages: [String] {
        switch Locale.preferredLanguages.first?.prefix(2) {
        case "ko": return ["ko-KR", "en-US"]
        case "ja": return ["ja-JP", "en-US"]
        case "zh": return ["zh-Hans", "zh-Hant", "en-US"]
        default: return ["en-US"]
        }
    }

    /// 한 쪽의 글자 줄. 이미지를 못 풀거나 인식이 실패하면 nil(글자 없는 쪽과 구별해, 실패를 "빈 쪽"으로 저장하지 않는다).
    /// `isCancelled`는 띠마다 확인한다(긴 웹툰 조각 하나가 수십 번 인식된다).
    static func lines(of page: Page, languages: [String] = PageText.languages,
                      isCancelled: () -> Bool = { false }) -> [Line]? {
        if let rendered = try? page.renderedImage(maxPixel: 2400) {
            return recognize(rendered, languages: languages, isCancelled: isCancelled)
        }
        guard let data = try? page.data(), let image = decode(data) else { return nil }
        return recognize(image, languages: languages, isCancelled: isCancelled)
    }

    /// 인식에 넘기는 이미지 상한. 2000×100000 웹툰 조각을 그대로 풀면 400MB가 넘었다.
    static let maxPixels = 40_000_000

    /// 인식용으로 푼다. 짧은 변 2000px까지(긴 웹툰 조각은 긴 변으로 줄이면 글자가 뭉개진다), 전체 `maxPixels`까지.
    static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { return nil }
        let short = Double(min(w, h)), long = Double(max(w, h))
        var scale = min(1, 2000 / short)
        scale = min(scale, (Double(maxPixels) / (Double(w) * Double(h))).squareRoot())
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(long * scale)),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// 글자 줄을 위에서 아래로. 세로로 긴 이미지(웹툰 조각)는 폭의 2배 높이로 잘라 겹치게 읽는다
    /// (600×9000을 통째로 넘기면 Vision이 줄여서 보느라 한 줄도 못 읽었다 — 실측).
    static func recognize(_ image: CGImage, languages: [String] = PageText.languages,
                          isCancelled: () -> Bool = { false }) -> [Line]? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return [] }
        let tile = w * 2
        guard h > tile + tile / 4 else { return run(image, languages, isCancelled) }
        var out: [Line] = []
        var y = 0
        while !isCancelled() {
            let band = min(tile, h - y)
            if let part = image.cropping(to: CGRect(x: 0, y: y, width: w, height: band)) {
                guard let found = run(part, languages, isCancelled) else { return nil }
                for var line in found where !out.suffix(8).contains(where: { $0.text == line.text }) {
                    // 띠 안의 위치를 쪽 전체 기준으로 옮긴다(겹친 띠에서 같은 줄이 두 번 나오면 앞의 것을 둔다).
                    line.box = CGRect(x: line.box.minX, y: (Double(y) + line.box.minY * Double(band)) / Double(h),
                                      width: line.box.width, height: line.box.height * Double(band) / Double(h))
                    out.append(line)
                }
            }
            if y + tile >= h { break }
            y += tile - w / 4
        }
        return out
    }

    /// Vision이 실패하면 nil(한 앱 실행에서 쪽 82개가 연달아 빈 결과로 저장된 적이 있다 — 실패를 빈 쪽과 구별한다).
    private static func run(_ image: CGImage, _ languages: [String], _ isCancelled: () -> Bool) -> [Line]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.automaticallyDetectsLanguage = languages.first == "en-US"   // 한·일·중 맥이 아니면(다른 언어 만화일 수 있다)
        request.usesLanguageCorrection = true
        guard perform(request, on: image) else { return nil }
        let hanja = languages.first == "ko-KR"
        return (request.results ?? []).compactMap { o in
            guard let c = o.topCandidates(1).first, c.confidence > 0.3 else { return nil }
            // Vision은 왼쪽 아래가 원점이다.
            let b = o.boundingBox
            let text = hanja ? withHanja(c, line: b, in: image, isCancelled: isCancelled) : c.string
            return Line(text.precomposedStringWithCanonicalMapping,
                        box: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
        }
    }

    /// "도서관(圖書館)"처럼 괄호 속 한자는 한국어 인식기가 못 읽는다(엉뚱한 한글·기호·영문으로 나온다). 한·중 언어를 같이
    /// 줘도 한국어 쪽이 무시하고, 중국어를 앞에 두면 한글을 못 읽는다(실측). 그래서 괄호가 있는 줄을 잘라 번체 중국어로 한 번 더 읽고,
    /// 괄호 수가 같을 때 괄호마다 바꿀지 정한다:
    /// - 중국어 쪽 괄호 안이 모두 한자여야 한다.
    /// - 한국어 쪽이 한글만이면 그 부분을 잘라 한국어로 다시 읽어 같은 글자가 나오는지 본다. 진짜 한글("(웃음)", "(검)",
    ///   "(추석 특집호)")은 다시 읽어도 같고 한국어 확신도가 높다. 한자를 잘못 읽어 생긴 한글은 달라지거나 확신도가 낮다.
    /// 만화 한 권의 괄호 30여 곳에서 한자 이름·용어 대부분이 살아났고, 한자 자체를 틀리게 읽은 곳이 몇 군데 있었다(2026-12 실측).
    /// 닫는 괄호를 못 읽은 줄은 고칠 수 없다.
    private static func withHanja(_ c: VNRecognizedText, line box: CGRect, in image: CGImage,
                                  isCancelled: () -> Bool) -> String {
        let s = c.string
        // 겹괄호·짝 안 맞는 줄은 손대지 않는다("((…))"에서 괄호 하나가 사라졌다).
        guard let groups = parenRanges(s), !groups.isEmpty, !isCancelled() else { return s }
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let bounds = CGRect(x: 0, y: 0, width: W, height: H)
        func crop(_ b: CGRect, pad: CGFloat) -> CGImage? {
            let r = CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H)
                .insetBy(dx: -pad, dy: -pad).intersection(bounds).integral
            return r.width >= 4 && r.height >= 4 ? image.cropping(to: r) : nil
        }
        // 진짜 한글인지: 그 부분을 잘라 한국어로 다시 읽어 같은 글자가 나오고, 한자로 읽은 것보다 확신도가 낮지 않으면 한글.
        // 다시 읽기가 오류로 실패하면 판단할 수 없으니 한글로 둔다(오류 때문에 한글이 한자로 바뀌었다).
        // 오류 없이 빈 결과면 한국어로 안 읽히는 글자라는 뜻이라 한글로 보지 않는다.
        func isRealHangul(_ range: Range<String.Index>, _ core: String) -> Bool {
            guard let bb = (try? c.boundingBox(for: range))?.boundingBox else { return true }
            return [4, 10].contains { pad in
                guard let part = crop(bb, pad: CGFloat(pad)), let k = reread(part, ["ko-KR"]) else { return true }
                guard let z = reread(part, ["zh-Hant"]) else { return true }
                return k.text.filter(\.isLetter).contains(core) && k.confidence >= z.confidence
            }
        }
        // 괄호마다 한자 후보인지 정한다. 문장부호는 빼고 본다("(웃음!)"은 한글이다).
        let candidates: [Bool] = groups.map { r in
            let core = s[r].filter { $0.isLetter || $0.isNumber || $0.isSymbol || $0 == "#" }
            if core.isEmpty || core.allSatisfy(\.isNumber) { return false }                 // "(?)", "(02)"
            let hangul = core.unicodeScalars.allSatisfy { (0xAC00...0xD7A3).contains($0.value) }
            if !hangul { return true }                                                     // "(#)", "(Er)"처럼 기호·영문이 섞임
            if core.count > 6 { return false }                                             // 긴 한글은 문장(한자 주석은 짧다)
            return !isRealHangul(r, String(core))
        }
        guard candidates.contains(true), !isCancelled(), let lineImage = crop(box, pad: 8) else { return s }
        guard let zhRead = reread(lineImage, ["zh-Hant"]) else { return s }
        let zhText = zhRead.text.replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
        guard let zhRanges = parenRanges(zhText), zhRanges.count == groups.count else { return s }
        var out = ""
        var idx = s.startIndex
        for (i, r) in groups.enumerated() {
            out += s[idx..<r.lowerBound]
            let han = zhText[zhRanges[i]].unicodeScalars.filter { !"!！?？ ".unicodeScalars.contains($0) }
            if candidates[i], !han.isEmpty, han.allSatisfy({ $0.properties.isIdeographic }) {
                out += String(String.UnicodeScalarView(han))
            } else {
                out += s[r]
            }
            idx = r.upperBound
        }
        return out + s[idx...]
    }

    /// 반각 괄호 안쪽 범위들. 겹괄호가 있으면 nil. 짝 없는 괄호는 건너뛴다.
    static func parenRanges(_ s: String) -> [Range<String.Index>]? {
        var out: [Range<String.Index>] = []
        var open: String.Index?
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "(" {
                if open != nil { return nil }
                open = s.index(after: i)
            } else if s[i] == ")", let o = open {
                out.append(o..<i)
                open = nil
            }
            i = s.index(after: i)
        }
        return out
    }

    /// 다시 읽기. 인식 오류면 nil(빈 결과 ""와 구별한다 — 오류는 판단할 수 없음, 빈 결과는 그 글자로 안 읽힌다는 뜻).
    private static func reread(_ image: CGImage, _ languages: [String]) -> (text: String, confidence: Float)? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = false
        guard perform(request, on: image) else { return nil }
        let cs = (request.results ?? []).compactMap { $0.topCandidates(1).first }
        return (cs.map(\.string).joined(), cs.map(\.confidence).min() ?? 0)
    }

    /// Vision 실행. 신경망 엔진이 모델을 준비하지 못하면 `e5rtError(... 13)`·`unknownError`로 실패한다(디스크가 거의 차서
    /// 268MB 임시 파일을 못 만들었을 때 모든 인식이 실패 — 실측, CPU로 돌려도 같은 오류). 앱 안에서는 한 번에 하나만 돌리고
    /// (창 여러 개·⌘C·백그라운드 읽기가 겹치지 않게), 실패하면 잠깐 쉬었다가 세 번까지 다시 한다. 그래도 실패하면 nil
    /// (저장하지 않고 다음에 다시 읽음).
    private static func perform(_ request: VNRecognizeTextRequest, on image: CGImage) -> Bool {
        visionLock.lock(); defer { visionLock.unlock() }
        for (attempt, pause) in [0, 0.2, 0.5, 1.0].enumerated() {
            if pause > 0 { Thread.sleep(forTimeInterval: pause) }
            do {
                try VNImageRequestHandler(cgImage: image).perform([request])
                return true
            } catch {
                #if DEBUG
                NSLog("PageText: Vision failed (attempt %d): %@", attempt + 1, String(describing: error))
                #endif
            }
        }
        return false
    }

    private static let visionLock = NSLock()

    // MARK: - 복사용 대사

    /// ⌘C로 복사할 대사. 인식한 줄을 말풍선 단위로 묶어 한 문장으로 잇고(말풍선 안 줄바꿈 없앰), 읽는 순서로 놓는다.
    /// - 묶기: 위아래 간격이 줄 높이 정도 안이고 가로로 겹치는 줄끼리 한 말풍선.
    /// - 순서: 세로로 겹치거나 바로 이어지는 말풍선끼리 한 줄(행)로 보고 행 안에서는 읽기 방향(오른쪽→왼쪽 책은 오른쪽 먼저), 행은 위에서 아래.
    ///   칸(패널) 경계는 모르므로 칸 배치가 복잡한 쪽에서는 순서가 틀릴 수 있다.
    /// - 거르기: 숫자·기호 한두 자뿐인 조각(쪽 번호 등)은 뺀다.
    /// - 펼침면(두 쪽이 한 장으로 스캔된 가로 이미지, `spread`)은 반씩 나눠 한 쪽을 다 읽고 다음 쪽으로 간다. 나누지 않으면
    ///   왼쪽 쪽 위와 오른쪽 쪽 위가 한 행으로 묶여, 왼쪽 쪽 아래 말풍선이 맨 뒤로 갔다(실제 사례).
    /// 말풍선 사이는 빈 줄.
    static func dialogue(_ lines: [Line], rightToLeft: Bool, spread: Bool = false) -> String {
        if spread {
            let left = lines.filter { $0.box.midX < 0.5 }, right = lines.filter { $0.box.midX >= 0.5 }
            return (rightToLeft ? [right, left] : [left, right])
                .map { dialogue($0, rightToLeft: rightToLeft) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        let kept = lines.filter { l in
            let core = l.text.filter { $0.isLetter || $0.isNumber }
            return !core.isEmpty && !(core.count <= 3 && core.allSatisfy(\.isNumber))
        }
        guard !kept.isEmpty else { return "" }
        // 위치가 없는 줄(예전 저장분)은 묶지 않고 순서대로.
        guard kept.allSatisfy({ $0.box.width > 0 && $0.box.height > 0 }) else { return kept.map(\.text).joined(separator: "\n") }

        // 줄을 말풍선으로 묶는다(서로소 집합).
        var parent = Array(kept.indices)
        func root(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        for i in kept.indices {
            for j in kept.indices where j > i {
                let a = kept[i].box, b = kept[j].box
                let h = min(a.height, b.height)
                let gap = max(a.minY, b.minY) - min(a.maxY, b.maxY)          // 음수면 위아래로 겹침
                let overlapX = min(a.maxX, b.maxX) - max(a.minX, b.minX)
                // 글자 크기가 크게 다른 줄(크게 그린 효과음)은 옆 말풍선에 섞지 않는다(대사 중간에 "쾅" 같은 효과음이 끼어들었다).
                let sameSize = max(a.height, b.height) <= h * 1.8
                if sameSize, gap <= h * 0.9, overlapX >= min(a.width, b.width) * 0.3 { parent[root(j)] = root(i) }
            }
        }
        var bubbles: [Int: [Line]] = [:]
        for i in kept.indices { bubbles[root(i), default: []].append(kept[i]) }
        let groups: [(box: CGRect, text: String)] = bubbles.values.map { ls in
            let sorted = ls.sorted { $0.box.minY < $1.box.minY }
            let box = sorted.dropFirst().reduce(sorted[0].box) { $0.union($1.box) }
            return (box, sorted.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " "))
        }

        // 행으로 나눈다. 같은 행: 행 안의 어떤 말풍선과 위아래로 겹치거나, 높이가 조금(쪽 높이 4% 안) 어긋났지만
        // 가로로 멀리 떨어진 경우(다른 칸). 행 전체를 합친 영역과 비교하면 키 큰 효과음 하나가 옆 칸의 말풍선을 다 끌어들였다.
        // 겹칠 때만 묶으면 조금 더 위에 있는 오른쪽 칸 말풍선이 왼쪽 칸보다 먼저 와 이어지는 문장이 뒤집혔다.
        typealias Bubble = (box: CGRect, text: String)
        func xGap(_ a: CGRect, _ b: CGRect) -> CGFloat { max(a.minX, b.minX) - min(a.maxX, b.maxX) }
        var rows: [[Bubble]] = []
        for g in groups.sorted(by: { $0.box.minY < $1.box.minY }) {
            let joins = rows.last.map { row in
                row.contains { m in
                    min(m.box.maxY, g.box.maxY) - max(m.box.minY, g.box.minY) >= min(g.box.height, m.box.height) * 0.4
                } || row.allSatisfy { m in g.box.minY - m.box.maxY <= 0.04 && xGap(m.box, g.box) >= 0.1 }
            } ?? false
            if joins { rows[rows.count - 1].append(g) } else { rows.append([g]) }
        }
        // 행 안: 가로로 겹치는 말풍선끼리 한 세로줄(같은 칸에서 위아래로 쌓임 → 위 먼저), 세로줄은 읽기 방향 순서.
        return rows.flatMap { row -> [String] in
            var columns: [[Bubble]] = []
            for b in row.sorted(by: { $0.box.minX < $1.box.minX }) {
                if let i = columns.firstIndex(where: { col in col.contains { xGap($0.box, b.box) < 0 } }) {
                    columns[i].append(b)
                } else {
                    columns.append([b])
                }
            }
            func edge(_ col: [Bubble]) -> CGFloat { rightToLeft ? -col.map(\.box.maxX).max()! : col.map(\.box.minX).min()! }
            return columns.sorted { edge($0) < edge($1) }
                .flatMap { $0.sorted { $0.box.minY < $1.box.minY }.map(\.text) }
        }.joined(separator: "\n\n")
    }

    // MARK: - 검색

    struct Hit: Equatable, Identifiable {
        let page: Int
        /// 찾은 말 앞뒤 몇 글자.
        let snippet: String
        /// `snippet` 안에서 찾은 부분(Character 단위).
        let highlight: Range<Int>
        /// 글자 하나가 다른 채로 찾은 것인지(인식 오타 보완).
        let approximate: Bool
        /// 찾은 말이 걸친 줄들의 위치(쪽 기준 0~1, 왼쪽 위 원점).
        let boxes: [CGRect]
        var id: Int { page }
    }

    /// 쪽마다 처음 찾은 곳 하나. 띄어쓰기·문장부호·대소문자는 무시한다(말풍선은 줄이 바뀌어 띄어쓰기가 제각각이다).
    /// 네 글자 이상이면 한 글자가 틀린 것도 찾는다(세 글자는 "그래서"→"그래도"처럼 엉뚱한 말이 걸렸다).
    /// 정확히 찾은 쪽을 먼저, 한 글자 다른 쪽을 뒤에 둔다.
    static func search(_ query: String, in pages: [[Line]?]) -> [Hit] {
        let q = fold(query).map(\.char)
        guard !q.isEmpty else { return [] }
        var exact: [Hit] = [], similar: [Hit] = []
        for (page, lines) in pages.enumerated() {
            guard let lines, !lines.isEmpty else { continue }
            let texts = lines.map { Array($0.text.precomposedStringWithCanonicalMapping) }
            var text: [Character] = []
            var starts: [Int] = []
            for (i, t) in texts.enumerated() {
                if i > 0 { text.append(" ") }
                starts.append(text.count)
                text.append(contentsOf: t)
            }
            let folded = fold(text)
            guard let (start, mismatches) = find(q, in: folded.map(\.char)) else { continue }
            let from = folded[start].offset, to = folded[start + q.count - 1].offset + 1
            let lo = max(0, from - 16), hi = min(text.count, to + 28)
            let lead = lo > 0 ? "…" : ""
            let snippet = lead + String(text[lo..<hi]) + (hi < text.count ? "…" : "")
            let boxes = lines.indices.filter { i in
                starts[i] < to && starts[i] + texts[i].count > from
            }.map { lines[$0].box }.filter { $0.width > 0 && $0.height > 0 }
            let hit = Hit(page: page, snippet: snippet, highlight: (from - lo + lead.count)..<(to - lo + lead.count),
                          approximate: mismatches > 0, boxes: boxes)
            if mismatches > 0 { similar.append(hit) } else { exact.append(hit) }
        }
        return exact + similar
    }

    /// 글자·숫자만 남기고 소문자로. 원래 위치(`offset`)를 함께 둔다.
    private static func fold(_ s: String) -> [(char: Character, offset: Int)] {
        fold(Array(s.precomposedStringWithCanonicalMapping))
    }

    private static func fold(_ chars: [Character]) -> [(char: Character, offset: Int)] {
        var out: [(Character, Int)] = []
        for (i, c) in chars.enumerated() where c.isLetter || c.isNumber {
            out.append((String(c).lowercased().first ?? c, i))
        }
        return out
    }

    /// 정확히 같은 곳을 먼저, 없으면(네 글자 이상일 때) 한 글자만 다른 곳.
    private static func find(_ q: [Character], in s: [Character]) -> (Int, Int)? {
        guard s.count >= q.count else { return nil }
        var approx: Int?
        for i in 0...(s.count - q.count) {
            var miss = 0
            for k in q.indices where s[i + k] != q[k] {
                miss += 1
                if miss > 1 { break }
            }
            if miss == 0 { return (i, 0) }
            if miss == 1, q.count >= 4, approx == nil { approx = i }
        }
        return approx.map { ($0, 1) }
    }
}

/// 인식 결과 보관(앱 캐시 폴더, 권마다 JSON 하나). 키는 책 지문, 안은 쪽 ID별이라 파일명 인코딩을 바꿔도 다시 읽지 않는다.
/// 암호로 푼 책은 쓰지 않는다(풀린 내용을 디스크에 남기지 않는 규칙). 설정에서 끄면 모두 지운다.
enum PageTextCache {
    private struct File: Codable {
        var version: Int
        var languages: [String]
        var pages: [String: [PageText.Line]]
    }
    /// 2: 줄 위치 추가. 3: 괄호 속 한자 다시 읽기.
    private static let version = 3

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PageText", isDirectory: true)
    }

    private static func url(_ key: String) -> URL {
        directory.appendingPathComponent(Hashing.hex(Data(key.utf8)) + ".json")
    }

    /// 쪽 ID → 글자 줄. 버전·언어가 다르면 버린다.
    static func load(_ key: String, languages: [String]) -> [String: [PageText.Line]] {
        guard let data = try? Data(contentsOf: url(key)),
              let f = try? JSONDecoder().decode(File.self, from: data),
              f.version == version, f.languages == languages else { return [:] }
        return f.pages
    }

    /// 저장과 지우기를 한 줄로 세운다. 설정을 끄는 순간 진행 중이던 저장이 지운 폴더를 다시 만들지 않게,
    /// 저장은 잠금 안에서 켜짐을 다시 확인한다.
    private static let lock = NSLock()

    static func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url(key))
    }

    static func removeAll() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: directory)
    }

    static func save(_ key: String, languages: [String], pages: [String: [PageText.Line]],
                     if enabled: () -> Bool = { PageTextPreferences.enabled }) {
        guard let data = try? JSONEncoder().encode(File(version: version, languages: languages, pages: pages)) else { return }
        lock.lock(); defer { lock.unlock() }
        guard enabled() else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url(key), options: .atomic)
    }
}

/// 대사 검색용 글자 인식 켜기(앱 전체, 기본 켬).
enum PageTextPreferences {
    static let key = "textSearch.enabled"
    static let didChange = Notification.Name("PageTextPreferencesDidChange")
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}
