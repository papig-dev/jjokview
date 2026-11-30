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
    /// CGPDFDocument를 여러 스레드에서 동시에 그리지 않는다(디코딩 큐가 3개).
    private let lock = NSLock()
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
        if doc.isEncrypted && !doc.isUnlocked {
            // 열람 암호 없이 권한(인쇄·복사 금지)만 걸린 PDF는 빈 암호로 풀린다.
            if !doc.unlockWithPassword("") {
                let name = url.lastPathComponent
                let (entered, others) = ArchivePasswords.shared.candidates(for: key)
                if let entered {
                    guard doc.unlockWithPassword(entered) else {
                        ArchivePasswords.shared.forgetEntered(for: key)
                        throw ArchivePasswordError.incorrect(file: name, key: key)
                    }
                    ArchivePasswords.shared.confirm(entered, for: key)
                } else if let ok = others.first(where: { doc.unlockWithPassword($0) }) {
                    ArchivePasswords.shared.confirm(ok, for: key)
                } else {
                    throw ArchivePasswordError.required(file: name, key: key)
                }
            }
        }
        guard doc.numberOfPages > 0 else { throw PDFError.empty }
        self.url = url
        self.document = doc
        self.pageCount = doc.numberOfPages
    }

    /// 쪽의 픽셀 크기(가로·세로). 꺼낼 JPEG이면 그 크기, 아니면 렌더링할 크기. 이미지를 풀지 않는다.
    func pixelSize(_ index: Int) -> CGSize? {
        lock.lock(); defer { lock.unlock() }
        return plan(index)?.size
    }

    func data(_ index: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let plan = plan(index) else { throw PDFError.page(index + 1) }
        switch plan {
        case .jpeg(let stream, _):
            var format = CGPDFDataFormat.raw
            if let d = CGPDFStreamCopyData(stream, &format) as Data?, format == .jpegEncoded { return d }
            return try render(index)
        case .render:
            return try render(index)
        }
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
        return CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
    }

    /// 스캔 PDF인지: 회전 없음, 이미지 XObject가 정확히 하나(폼 XObject 없음), DCT(JPEG) 압축, 마스크·디코드 배열 없음,
    /// 이미지 비율이 쪽 비율과 2% 안. 하나라도 어긋나면 그린다(겹친 글자·잘림이 사라지면 안 되므로 보수적으로).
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
        return (stream, CGSize(width: Int(w), height: Int(h)))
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

    private func render(_ index: Int) throws -> Data {
        if let hit = rendered.first(where: { $0.0 == index }) { return hit.1 }
        guard let page = document.page(at: index + 1) else { throw PDFError.page(index + 1) }
        let size = Self.renderSize(page)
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
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { throw PDFError.page(index + 1) }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw PDFError.page(index + 1) }
        let data = out as Data
        rendered.append((index, data))
        if rendered.count > 6 { rendered.removeFirst() }
        return data
    }
}
