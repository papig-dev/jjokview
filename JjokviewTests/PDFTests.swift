import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Jjokview

/// PDF 만화: 스캔 PDF는 JPEG을 그대로 꺼내고, 나머지는 그린다. 암호 PDF는 암호 입력 흐름을 탄다.
final class PDFTests: XCTestCase {
    private func tmpURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
    }

    /// 단색 바탕에 대각선이 있는 JPEG.
    private func jpeg(width: Int, height: Int, gray: CGFloat) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(gray: gray, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 1)); ctx.setLineWidth(8)
        ctx.strokeLineSegments(between: [.zero, CGPoint(x: width, y: height)])
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    /// 쪽마다 JPEG 한 장을 쪽 전체에 깐 스캔 PDF(+ 마지막 쪽은 글자만 있는 벡터 쪽).
    private func makePDF(pages: [Data], vectorPage: Bool = false, password: String? = nil) -> URL {
        let url = tmpURL("book.pdf")
        var box = CGRect(x: 0, y: 0, width: 500, height: 700)
        var info: [CFString: Any] = [:]
        if let password { info[kCGPDFContextUserPassword] = password; info[kCGPDFContextOwnerPassword] = password }
        let ctx = CGContext(url as CFURL, mediaBox: &box, info as CFDictionary)!
        for d in pages {
            let src = CGImageSourceCreateWithData(d as CFData, nil)!
            let img = CGImageSourceCreateImageAtIndex(src, 0, nil)!
            var page = CGRect(x: 0, y: 0, width: 500, height: 500 * CGFloat(img.height) / CGFloat(img.width))
            ctx.beginPage(mediaBox: &page)
            ctx.draw(img, in: page)
            ctx.endPage()
        }
        if vectorPage {
            ctx.beginPage(mediaBox: &box)
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 50, y: 50, width: 400, height: 600))
            ctx.endPage()
        }
        ctx.closePDF()
        return url
    }

    func testScanPDFPassesJPEGThrough() throws {
        let j1 = jpeg(width: 800, height: 1120, gray: 0.9), j2 = jpeg(width: 1600, height: 1120, gray: 0.8)   // 2번은 펼침면
        let url = makePDF(pages: [j1, j2], vectorPage: true)
        let book = try BookLoader.load(.archive(url), cache: ArchiveCache())
        XCTAssertEqual(book.pages.count, 3)
        XCTAssertTrue(book.fingerprint.hasPrefix("p:"))
        // 크기는 이미지를 풀지 않고 안다. 펼침면은 가로로 넓다(두 쪽 보기·나누기 판정).
        XCTAssertEqual(book.pages[0].intrinsicSize, CGSize(width: 800, height: 1120))
        XCTAssertEqual(book.pages[1].intrinsicSize, CGSize(width: 1600, height: 1120))
        XCTAssertTrue(ImageGeometry.isWide(book.pages[1].intrinsicSize!))
        // 스캔 쪽: 원본 JPEG 바이트 그대로(다시 압축하지 않음).
        XCTAssertEqual(try book.pages[0].data(), j1)
        XCTAssertEqual(try book.pages[1].data(), j2)
        // 벡터 쪽: 그려서 만든 JPEG, 쪽 비율(500×700)을 지키고 긴 변 3200.
        let rendered = try book.pages[2].data()
        let size = try XCTUnwrap(ImagePipeline.size(of: rendered))
        XCTAssertEqual(size.height, PDFSource.renderLongSide)
        XCTAssertEqual(size.width / size.height, 500.0 / 700.0, accuracy: 0.01)
        XCTAssertEqual(book.pages[2].intrinsicSize, size)
        // 빨간 사각형이 실제로 그려졌는지(흰 종이만 나오면 안 된다).
        let img = try XCTUnwrap(ImagePipeline.decode(rendered, maxPixel: 64))
        XCTAssertTrue(hasRed(img))
    }

    func testEncryptedPDFAsksForPassword() throws {
        ArchivePasswords.shared.removeAll()
        defer { ArchivePasswords.shared.removeAll() }
        let url = makePDF(pages: [jpeg(width: 400, height: 560, gray: 0.5)], password: "manga123")
        let cache = ArchiveCache()
        XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache)) { e in
            guard case ArchivePasswordError.required(_, let key) = e else { return XCTFail("\(e)") }
            ArchivePasswords.shared.setEntered("wrong", for: key)
        }
        XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache)) { e in
            guard case ArchivePasswordError.incorrect(_, let key) = e else { return XCTFail("\(e)") }
            ArchivePasswords.shared.setEntered("manga123", for: key)
        }
        let book = try BookLoader.load(.archive(url), cache: cache)
        XCTAssertEqual(book.pages.count, 1)
        XCTAssertNotNil(ImagePipeline.decode(try book.pages[0].data(), maxPixel: 256))
    }

    func testPDFIsAVolumeInFolderSeries() throws {
        let dir = tmpURL("series")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in ["2권.pdf", "1권.pdf", "10권.pdf"] {
            try FileManager.default.copyItem(at: makePDF(pages: [jpeg(width: 100, height: 140, gray: 0.5)]), to: dir.appendingPathComponent(n))
        }
        try Data("x".utf8).write(to: dir.appendingPathComponent("readme.txt"))
        let shelf = try BookLoader.shelf(for: dir.appendingPathComponent("2권.pdf"), cache: ArchiveCache())
        XCTAssertEqual(shelf.volumes.map(\.displayName), ["1권", "2권", "10권"])
        XCTAssertEqual(shelf.index, 1)
    }

    /// 확장자만 .jpg로 바꾼 PDF는 그림으로 열리지 않는다(디코더 허용 목록). PDF로 열 때만 그린다.
    func testRenamedPDFIsNotDecodedAsImage() throws {
        // 허용 목록은 프로세스에서 한 번만 정할 수 있다(두 번째는 -50). 테스트 호스트(앱)가 시작할 때 이미 정했다.
        guard #available(macOS 14.2, *) else { throw XCTSkip("CGImageSourceSetAllowableTypes needs 14.2") }
        let pdf = try Data(contentsOf: makePDF(pages: [], vectorPage: true))
        XCTAssertNil(ImagePipeline.decode(pdf, maxPixel: 256))
    }

    /// PDF 안의 JPEG 2000(JPX) 이미지. 디코더 허용 목록에 jpeg-2000이 없으면 CoreGraphics가 빈 쪽을 그렸다(실측).
    func testJPEG2000InsidePDFRenders() throws {
        let ctx = CGContext(data: nil, width: 300, height: 420, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 420))
        let jp2 = NSMutableData()
        let dest = CGImageDestinationCreateWithData(jp2, UTType("public.jpeg-2000")!.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let url = tmpURL("jpx.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 420)
        let pdf = CGContext(url as CFURL, mediaBox: &box, nil)!
        let img = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(jp2, nil)!, 0, nil)!
        pdf.beginPage(mediaBox: &box); pdf.draw(img, in: box); pdf.endPage(); pdf.closePDF()
        XCTAssertNotNil(try Data(contentsOf: url).range(of: Data("JPXDecode".utf8)))
        let book = try BookLoader.load(.archive(url), cache: ArchiveCache())
        let page = try XCTUnwrap(ImagePipeline.decode(try book.pages[0].data(), maxPixel: 64))
        XCTAssertTrue(hasRed(page))
    }

    /// 원본 JPEG을 그대로 꺼내는 지름길은 "이미지 하나를 쪽 전체에"일 때만. 위에 글자·도형을 겹치거나 일부에만 그리면 렌더링한다.
    func testScanShortcutRespectsOverlayAndPlacement() throws {
        let j = jpeg(width: 500, height: 700, gray: 0.9)
        let img = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(j as CFData, nil)!, 0, nil)!
        func pdf(_ draw: (CGContext, CGRect) -> Void) -> URL {
            let url = tmpURL("o.pdf")
            var box = CGRect(x: 0, y: 0, width: 500, height: 700)
            let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
            ctx.beginPage(mediaBox: &box); draw(ctx, box); ctx.endPage(); ctx.closePDF()
            return url
        }
        let overlay = pdf { c, b in
            c.draw(img, in: b)
            c.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); c.fill(CGRect(x: 10, y: 10, width: 100, height: 100))
        }
        let quarter = pdf { c, b in c.draw(img, in: CGRect(x: 0, y: 0, width: b.width / 2, height: b.height / 2)) }
        let full = pdf { c, b in c.draw(img, in: b) }
        func data(_ url: URL) throws -> Data { try BookLoader.load(.archive(url), cache: ArchiveCache()).pages[0].data() }
        XCTAssertEqual(try data(full), j, "쪽 전체 이미지 하나 → 원본 그대로")
        XCTAssertNotEqual(try data(overlay), j, "겹친 도형이 사라지면 안 된다")
        XCTAssertTrue(hasRed(ImagePipeline.decode(try data(overlay), maxPixel: 128)!))
        XCTAssertNotEqual(try data(quarter), j, "일부에만 그린 이미지를 쪽 전체로 키우면 안 된다")
    }

    /// 아주 가는 쪽(10000×1)은 렌더 크기 한 변이 0이 되어 배치 계산 NaN → Int(NaN)으로 앱이 죽었다.
    func testThinPageHasNonZeroSize() throws {
        for size in [CGSize(width: 10000, height: 1), CGSize(width: 1, height: 10000)] {
            let url = tmpURL("thin.pdf")
            var box = CGRect(origin: .zero, size: size)
            let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
            ctx.beginPage(mediaBox: &box); ctx.fill(box); ctx.endPage(); ctx.closePDF()
            let book = try BookLoader.load(.archive(url), cache: ArchiveCache())
            let s = try XCTUnwrap(book.pages[0].intrinsicSize)
            XCTAssertGreaterThanOrEqual(s.width, 1); XCTAssertGreaterThanOrEqual(s.height, 1)
        }
    }

    /// 그려야 하는 쪽은 화면 크기로 바로 그린다(1000–3200px). 여러 스레드에서 동시에 그려도 되고(문서를 따로 연다),
    /// 암호 PDF는 그리기용 문서도 같은 암호로 연다.
    func testRenderedImagesAtRequestedSizeConcurrentlyAndEncrypted() throws {
        ArchivePasswords.shared.removeAll()
        defer { ArchivePasswords.shared.removeAll() }
        for password in [nil, "manga123"] as [String?] {
            let url = makePDF(pages: [], vectorPage: true, password: password)
            let cache = ArchiveCache()
            if let password {
                XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache)) { e in
                    guard case ArchivePasswordError.required(_, let key) = e else { return XCTFail("\(e)") }
                    ArchivePasswords.shared.setEntered(password, for: key)
                }
            }
            let book = try BookLoader.load(.archive(url), cache: cache)
            let small = try XCTUnwrap(try book.pages[0].renderedImage(maxPixel: 256))
            XCTAssertEqual(max(small.width, small.height), 1000, "작게 그려도 빠르지 않아(내장 이미지 해독이 대부분) 1000px 아래로는 안 내린다")
            let screen = try XCTUnwrap(try book.pages[0].renderedImage(maxPixel: 2048))
            XCTAssertEqual(max(screen.width, screen.height), 2048)
            XCTAssertTrue(hasRed(screen))
            let group = DispatchGroup()
            let lock = NSLock()
            var ok = 0
            for _ in 0..<8 {
                DispatchQueue.global().async(group: group) {
                    if let img = try? book.pages[0].renderedImage(maxPixel: 1500), self.hasRed(img) { lock.lock(); ok += 1; lock.unlock() }
                }
            }
            group.wait()
            XCTAssertEqual(ok, 8)
        }
    }

    /// 보정을 켜면 보정 전·후 요청이 같은 쪽을 동시에 그렸다(0.2.1은 한 번). 같은 쪽은 한 번만 그리고, 더 큰 그림이 있으면 그걸 쓴다.
    func testSamePageIsDrawnOnceWhenRequestedTogether() throws {
        let book = try BookLoader.load(.archive(makePDF(pages: [], vectorPage: true)), cache: ArchiveCache())
        guard case .pdf(let src, _) = book.pages[0].ref else { return XCTFail() }
        DispatchQueue.concurrentPerform(iterations: 6) { _ in _ = try? book.pages[0].renderedImage(maxPixel: 2048) }
        XCTAssertEqual(src.drawCount, 1)
        _ = try book.pages[0].renderedImage(maxPixel: 1500)   // 더 작은 요청은 이미 그린 2048을 쓴다
        XCTAssertEqual(src.drawCount, 1)
        _ = try book.pages[0].renderedImage(maxPixel: 3000)   // 더 크면 다시 그린다
        XCTAssertEqual(src.drawCount, 2)
    }

    private func hasRed(_ image: CGImage) -> Bool {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return stride(from: 0, to: px.count, by: 4).contains { px[$0] > 200 && px[$0 + 1] < 60 && px[$0 + 2] < 60 }
    }
}
