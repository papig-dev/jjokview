import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// PDF 한 권. 쪽마다 이미지 데이터(JPEG)를 돌려줘서 나머지(디코딩·보정·캐시)는 압축 권과 같은 길을 탄다.
///
/// - 스캔 만화 PDF(쪽마다 JPEG 한 장이 쪽 전체를 덮음)는 렌더링하지 않고 그 JPEG 바이트를 그대로 꺼낸다(화질 손실·시간 없음).
/// - 나머지(벡터, 여러 이미지, 회전, 마스크)는 CoreGraphics로 그려 JPEG로 만든다.
/// - CoreGraphics PDF 렌더러는 JavaScript를 실행하지 않는다(엔진이 없다). PDF 안의 스크립트·링크·폼은 무시된다.
/// - 이미지 디코더 허용 목록(`ImageFiles.decoderTypes`)에 PDF는 없다. 확장자를 .jpg로 바꾼 PDF는 여전히 그림으로 안 열린다.
final class PDFSource {
    enum PDFError: Error, LocalizedError {
        case unreadable
        case empty
        case page(Int)

        var errorDescription: String? {
            switch self {
            case .unreadable: return String(localized: "This PDF could not be opened.")
            case .empty: return String(localized: "This PDF has no pages.")
            case .page(let n): return String(localized: "Page \(n) of this PDF could not be drawn.")
            }
        }
    }

    let url: URL
    let pageCount: Int
    private let document: CGPDFDocument
    /// 쪽 분석(`plans`)과 원본 JPEG 꺼내기는 `document` 하나로, 잠금 안에서.
    private let lock = NSLock()
    /// 그리기용 문서들(최대 `maxRenderers`개). 한 CGPDFDocument를 여러 스레드에서 동시에 그리지 않으려고 따로 연다.
    /// 쪽 하나 그리는 데 PDF 안의 JBIG2·JPX를 푸느라 100–270ms가 걸려서, 하나로 줄 세우면 다음 쪽·썸네일이 밀렸다.
    private let renderPool = NSCondition()
    private var spareRenderers: [CGPDFDocument] = []
    private var renderersCreated = 0
    static let maxRenderers = 3
    /// 최근에 그린 쪽(최대 2장)과 지금 그리는 쪽. 보정을 켜면 보정 전·후 요청이 같은 쪽을 동시에 그려서
    /// (0.2.1은 한 번) 렌더러 2개를 쓰고 다음 쪽이 밀렸다. 같은 쪽은 한 번만 그리고, 더 크게 그린 게 있으면 그걸 쓴다.
    private let imageLock = NSCondition()
    private var recentImages: [(index: Int, target: CGFloat, image: CGImage)] = []
    private var drawing: [Int: CGFloat] = [:]
    /// 실제로 그린 횟수(테스트용: 같은 쪽 동시 요청이 한 번만 그리는지).
    private(set) var drawCount = 0
    /// 그리기용 문서를 열 때 쓸 암호(빈 문자열 = 권한 암호만 있음). 메모리에만 있다.
    private let unlockPassword: String?
    /// 열람 암호로 연 PDF인지(권한만 걸려 빈 암호로 풀린 PDF는 아님).
    var isPasswordProtected: Bool { !(unlockPassword ?? "").isEmpty }
    private var plans: [Int: Plan] = [:]
    /// 렌더링한 쪽은 비싸다. 최근 몇 장은 들고 있는다(같은 쪽을 크기만 달리 다시 요청할 때).
    private var rendered: [(Int, Data)] = []

    /// 렌더링 결과의 긴 변(픽셀). 5K 화면 전체 높이(2880)보다 조금 크게. 픽셀 수는 24MP를 넘지 않는다.
    static let renderLongSide: CGFloat = 3200
    static let maxRenderPixels: CGFloat = 24_000_000

    private enum Plan {
        case jpeg(CGPDFStreamRef, CGSize)
        case render(CGSize)
        var size: CGSize {
            switch self { case .jpeg(_, let s), .render(let s): return s }
        }
    }

    /// - Parameter key: 암호를 기억할 키(책 지문). 암호가 필요하면 `ArchivePasswordError`를 던진다.
    init(url: URL, key: String) throws {
        guard let doc = CGPDFDocument(url as CFURL) else { throw PDFError.unreadable }
        var used: String?
        if doc.isEncrypted && !doc.isUnlocked {
            // 열람 암호 없이 권한(인쇄·복사 금지)만 걸린 PDF는 빈 암호로 풀린다.
            if doc.unlockWithPassword("") { used = "" } else {
                let name = url.lastPathComponent
                let (entered, others) = ArchivePasswords.shared.candidates(for: key)
                func unlock(_ pw: String) -> String? { ArchivePasswords.pdfVariants(of: pw).first { doc.unlockWithPassword($0) } }
                if let entered {
                    guard let ok = unlock(entered) else {
                        ArchivePasswords.shared.forgetEntered(for: key)
                        throw ArchivePasswordError.incorrect(file: name, key: key)
                    }
                    ArchivePasswords.shared.confirm(entered, for: key)
                    used = ok
                } else if let pw = others.first(where: { unlock($0) != nil }), let ok = unlock(pw) {
                    ArchivePasswords.shared.confirm(pw, for: key)
                    used = ok
                } else {
                    throw ArchivePasswordError.required(file: name, key: key)
                }
            }
        }
        guard doc.numberOfPages > 0 else { throw PDFError.empty }
        self.url = url
        self.document = doc
        self.pageCount = doc.numberOfPages
        self.unlockPassword = used
    }

    /// 그려야 하는 쪽인지(원본 JPEG을 그대로 꺼낼 수 없는 쪽).
    func needsRender(_ index: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if case .render = plan(index) { return true }
        return false
    }

    /// 화면 표시용: 긴 변 `longSide`(1000–3200)로 그린 이미지. JPEG으로 압축했다 다시 푸는 왕복이 없다.
    /// 여러 스레드에서 동시에 불러도 된다(문서를 따로 연다).
    func renderImage(_ index: Int, longSide: CGFloat) throws -> CGImage {
        let target = min(max(longSide, 1000), Self.renderLongSide)
        imageLock.lock()
        while true {
            if let hit = recentImages.first(where: { $0.index == index && $0.target >= target }) {
                imageLock.unlock()
                return hit.image   // 더 크면 파이프라인(`fit`)이 줄인다
            }
            if let t = drawing[index], t >= target { imageLock.wait(); continue }   // 같은(더 큰) 크기로 그리는 중
            break
        }
        drawing[index] = max(drawing[index] ?? 0, target)
        imageLock.unlock()
        var result: CGImage?
        defer {
            imageLock.lock()
            if drawing[index] == target { drawing[index] = nil }
            if let result {
                recentImages.removeAll { $0.index == index && $0.target <= target }
                recentImages.append((index, target, result))
                if recentImages.count > 2 { recentImages.removeFirst() }
            }
            imageLock.broadcast()
            imageLock.unlock()
        }
        result = try draw(index, target: target)
        return result!
    }

    private func draw(_ index: Int, target: CGFloat) throws -> CGImage {
        imageLock.lock(); drawCount += 1; imageLock.unlock()
        let doc = try borrowRenderer()
        defer { returnRenderer(doc) }
        guard let page = doc.page(at: index + 1) else { throw PDFError.page(index + 1) }
        let full = Self.renderSize(page)
        let k = min(target / max(full.width, full.height), 1)
        let size = CGSize(width: max((full.width * k).rounded(), 1), height: max((full.height * k).rounded(), 1))
        return try Self.draw(page, size: size, index: index)
    }

    private func borrowRenderer() throws -> CGPDFDocument {
        renderPool.lock(); defer { renderPool.unlock() }
        while true {
            if let d = spareRenderers.popLast() { return d }
            if renderersCreated < Self.maxRenderers {
                renderersCreated += 1
                guard let d = CGPDFDocument(url as CFURL) else { renderersCreated -= 1; throw PDFError.unreadable }
                if d.isEncrypted && !d.isUnlocked, !d.unlockWithPassword(unlockPassword ?? "") {
                    renderersCreated -= 1
                    throw PDFError.unreadable
                }
                return d
            }
            renderPool.wait()
        }
    }

    private func returnRenderer(_ d: CGPDFDocument) {
        renderPool.lock(); spareRenderers.append(d); renderPool.signal(); renderPool.unlock()
    }

    /// 쪽의 픽셀 크기(가로·세로). 꺼낼 JPEG이면 그 크기, 아니면 렌더링할 크기. 이미지를 풀지 않는다.
    func pixelSize(_ index: Int) -> CGSize? {
        lock.lock(); defer { lock.unlock() }
        return plan(index)?.size
    }

    /// 쪽 데이터(JPEG). 스캔 쪽은 원본 바이트, 나머지는 최대 크기로 그려 압축(⌘C 복사 등). 잠금은 짧게만 잡는다.
    func data(_ index: Int) throws -> Data {
        lock.lock()
        guard let plan = plan(index) else { lock.unlock(); throw PDFError.page(index + 1) }
        if case .jpeg(let stream, _) = plan {
            var format = CGPDFDataFormat.raw
            let d = CGPDFStreamCopyData(stream, &format) as Data?
            lock.unlock()
            if let d, format == .jpegEncoded { return d }
        } else {
            let hit = rendered.first(where: { $0.0 == index })?.1
            lock.unlock()
            if let hit { return hit }
        }
        return try render(index)
    }

    // MARK: - 쪽 분석

    private func plan(_ index: Int) -> Plan? {
        if let p = plans[index] { return p }
        guard let page = document.page(at: index + 1) else { return nil }
        let p = Self.embeddedJPEG(page).map { Plan.jpeg($0.0, $0.1) } ?? .render(Self.renderSize(page))
        plans[index] = p
        return p
    }

    /// 쪽을 그릴 크기. 쪽 비율(회전 반영)을 지키고 긴 변을 `renderLongSide`로.
    static func renderSize(_ page: CGPDFPage) -> CGSize {
        let box = page.getBoxRect(.cropBox)
        var w = max(box.width, 1), h = max(box.height, 1)
        if page.rotationAngle % 180 != 0 { swap(&w, &h) }
        var scale = renderLongSide / max(w, h)
        if w * h * scale * scale > maxRenderPixels { scale = (maxRenderPixels / (w * h)).squareRoot() }
        // 아주 가는 쪽(10000×1 등)은 한 변이 0으로 반올림돼 배치 계산이 NaN이 되어 앱이 죽었다. 최소 1px.
        return CGSize(width: max((w * scale).rounded(), 1), height: max((h * scale).rounded(), 1))
    }

    /// 스캔 PDF인지: 회전 없음, 이미지 XObject가 정확히 하나(폼 XObject 없음), DCT(JPEG) 압축, 마스크·디코드 배열 없음,
    /// 일반 색 공간, 이미지 비율이 쪽 비율과 2% 안, **쪽 내용이 그 이미지를 쪽 전체에 그리기만 함**(글자·도형·잘라내기 없음),
    /// JPEG에 EXIF 회전 없음. 하나라도 어긋나면 그린다(겹친 글자·잘림이 사라지면 안 되므로 보수적으로).
    static func embeddedJPEG(_ page: CGPDFPage) -> (CGPDFStreamRef, CGSize)? {
        guard page.rotationAngle % 360 == 0, let resources = resources(of: page) else { return nil }
        var xobjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects else { return nil }
        var images: [CGPDFStreamRef] = []
        var other = false
        CGPDFDictionaryApplyBlock(xobjects, { _, object, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream, let dict = CGPDFStreamGetDictionary(stream) else {
                other = true; return true
            }
            var subtype: UnsafePointer<CChar>?
            if CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype, String(cString: subtype) == "Image" {
                images.append(stream)
            } else {
                other = true
            }
            return true
        }, nil)
        guard !other, images.count == 1, let stream = images.first, let dict = CGPDFStreamGetDictionary(stream) else { return nil }
        guard filterNames(dict) == ["DCTDecode"] else { return nil }
        var obj: CGPDFObjectRef?
        for key in ["SMask", "Mask", "Decode"] where CGPDFDictionaryGetObject(dict, key, &obj) { return nil }
        var isMask: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(dict, "ImageMask", &isMask), isMask != 0 { return nil }
        var w: CGPDFInteger = 0, h: CGPDFInteger = 0
        guard CGPDFDictionaryGetInteger(dict, "Width", &w), CGPDFDictionaryGetInteger(dict, "Height", &h), w > 0, h > 0 else { return nil }
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let imageRatio = CGFloat(w) / CGFloat(h), pageRatio = box.width / box.height
        guard abs(imageRatio / pageRatio - 1) < 0.02 else { return nil }
        guard plainColorSpace(dict), drawsOnlyOneFullPageImage(page, box: box) else { return nil }
        // EXIF 회전이 든 JPEG: PDF 렌더러는 무시하지만 ImageIO는 적용해 옆으로 누운 쪽이 된다.
        var format = CGPDFDataFormat.raw
        guard let jpeg = CGPDFStreamCopyData(stream, &format) as Data?, format == .jpegEncoded,
              let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        if let o = props?[kCGImagePropertyOrientation] as? Int, o != 1 { return nil }
        return (stream, CGSize(width: Int(w), height: Int(h)))
    }

    /// DeviceGray/RGB/CMYK 또는 ICCBased. Separation·DeviceN·Indexed·Lab은 JPEG 바이트만으로 같은 색이 안 나온다.
    private static func plainColorSpace(_ dict: CGPDFDictionaryRef) -> Bool {
        var name: UnsafePointer<CChar>?
        if CGPDFDictionaryGetName(dict, "ColorSpace", &name), let name {
            return ["DeviceGray", "DeviceRGB", "DeviceCMYK"].contains(String(cString: name))
        }
        var array: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dict, "ColorSpace", &array), let array {
            var first: UnsafePointer<CChar>?
            return CGPDFArrayGetName(array, 0, &first) && first.map { String(cString: $0) } == "ICCBased"
        }
        return true   // 없으면 JPEG 자체 색 공간
    }

    /// 쪽 내용 스트림을 훑어, 그리기가 이미지 XObject 한 번(`Do`)뿐이고 그 이미지가 뒤집힘 없이 쪽(crop box) 전체를 덮는지 본다.
    /// 글자(BT/Tj), 도형 칠·선(f/S…), 셰이딩(sh), 인라인 이미지(BI), 잘라내기(W)가 하나라도 있으면 false.
    private static func drawsOnlyOneFullPageImage(_ page: CGPDFPage, box: CGRect) -> Bool {
        final class State {
            var ctm = CGAffineTransform.identity
            var stack: [CGAffineTransform] = []
            var draws = 0
            var bad = false
            var placed: CGAffineTransform?
        }
        let state = State()
        guard let table = CGPDFOperatorTableCreate() else { return false }
        let reject: CGPDFOperatorCallback = { _, info in
            Unmanaged<State>.fromOpaque(info!).takeUnretainedValue().bad = true
        }
        for op in ["BT", "Tj", "TJ", "'", "\"", "f", "F", "f*", "B", "B*", "b", "b*", "S", "s", "sh", "BI", "W", "W*", "d0", "d1"] {
            CGPDFOperatorTableSetCallback(table, op, reject)
        }
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            let st = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            st.stack.append(st.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            let st = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            if let t = st.stack.popLast() { st.ctm = t } else { st.bad = true }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            let st = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            var v = [CGPDFReal](repeating: 0, count: 6)
            for i in (0..<6).reversed() where !CGPDFScannerPopNumber(scanner, &v[i]) { st.bad = true; return }
            st.ctm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(st.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { _, info in
            let st = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            st.draws += 1
            st.placed = st.ctm
        }
        let content = CGPDFContentStreamCreateWithPage(page)
        let scanner = CGPDFScannerCreate(content, table, Unmanaged.passUnretained(state).toOpaque())
        let ok = CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFContentStreamRelease(content)
        CGPDFOperatorTableRelease(table)
        guard ok, !state.bad, state.draws == 1, let m = state.placed else { return false }
        // 이미지 단위 정사각형 → 쪽 좌표. 회전·기울임·뒤집힘 없이(b, c ≈ 0, a, d > 0) crop box를 1% 안으로 덮어야 한다.
        guard abs(m.b) < 1e-3 * abs(m.a), abs(m.c) < 1e-3 * abs(m.d), m.a > 0, m.d > 0 else { return false }
        let rect = CGRect(x: m.tx, y: m.ty, width: m.a, height: m.d)
        let tolX = box.width * 0.01, tolY = box.height * 0.01
        return abs(rect.minX - box.minX) <= tolX && abs(rect.maxX - box.maxX) <= tolX
            && abs(rect.minY - box.minY) <= tolY && abs(rect.maxY - box.maxY) <= tolY
    }

    /// 쪽의 Resources. 쪽에 없으면 부모(Pages 노드)에서 물려받는다.
    private static func resources(of page: CGPDFPage) -> CGPDFDictionaryRef? {
        var node: CGPDFDictionaryRef? = page.dictionary
        var depth = 0
        while let n = node, depth < 32 {
            var res: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(n, "Resources", &res), let res { return res }
            var parent: CGPDFDictionaryRef?
            node = CGPDFDictionaryGetDictionary(n, "Parent", &parent) ? parent : nil
            depth += 1
        }
        return nil
    }

    /// Filter 항목(이름 하나 또는 이름 배열).
    private static func filterNames(_ dict: CGPDFDictionaryRef) -> [String] {
        var name: UnsafePointer<CChar>?
        if CGPDFDictionaryGetName(dict, "Filter", &name), let name { return [String(cString: name)] }
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, "Filter", &array), let array else { return [] }
        return (0..<CGPDFArrayGetCount(array)).compactMap { i in
            var n: UnsafePointer<CChar>?
            return CGPDFArrayGetName(array, i, &n) ? n.map { String(cString: $0) } : nil
        }
    }

    // MARK: - 렌더링

    /// ⌘C 복사 등 Data가 필요한 곳: 최대 크기로 그려 JPEG으로. 최근 몇 장은 들고 있는다.
    private func render(_ index: Int) throws -> Data {
        let image = try renderImage(index, longSide: Self.renderLongSide)
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { throw PDFError.page(index + 1) }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw PDFError.page(index + 1) }
        let data = out as Data
        lock.lock()
        rendered.append((index, data))
        if rendered.count > 6 { rendered.removeFirst() }
        lock.unlock()
        return data
    }

    private static func draw(_ page: CGPDFPage, size: CGSize, index: Int) throws -> CGImage {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw PDFError.page(index + 1) }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))   // PDF 배경은 투명이다. 종이처럼 흰색.
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.interpolationQuality = .high
        let box = page.getBoxRect(.cropBox)
        let rotated = page.rotationAngle % 180 != 0
        let natural = rotated ? CGSize(width: box.height, height: box.width) : box.size
        // getDrawingTransform은 키우지 않는다. 원래 크기로 회전·이동만 맞추고 배율은 따로 준다.
        ctx.scaleBy(x: size.width / natural.width, y: size.height / natural.height)
        ctx.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: natural), rotate: 0, preserveAspectRatio: true))
        ctx.clip(to: box)
        ctx.drawPDFPage(page)
        guard let image = ctx.makeImage() else { throw PDFError.page(index + 1) }
        return image
    }
}
