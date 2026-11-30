import XCTest
import zlib
@testable import Jjokview

/// 분할 압축(이름 묶기·헤더 판정)과 암호 ZIP.
final class MultipartTests: XCTestCase {
    typealias M = MultipartArchive

    // MARK: 이름 판정·묶기 (순수 함수)

    func testParseStyles() {
        XCTAssertEqual(M.parse("책.part1.rar")?.style, .rarPart)
        XCTAssertEqual(M.parse("책.part01.rar")?.number, 1)
        XCTAssertEqual(M.parse("책.PART003.CBR")?.number, 3)
        XCTAssertEqual(M.parse("책.rar")?.style, .rarOld)
        XCTAssertEqual(M.parse("책.rar")?.number, 0)
        XCTAssertEqual(M.parse("책.r00")?.number, 1)
        XCTAssertEqual(M.parse("책.r99")?.number, 100)
        XCTAssertEqual(M.parse("책.s00")?.number, 101)
        XCTAssertEqual(M.parse("책.7z.001")?.style, .numbered)
        XCTAssertEqual(M.parse("책.cbz.012")?.number, 12)
        XCTAssertEqual(M.parse("책.z01")?.style, .zipSpanned)
        XCTAssertEqual(M.parse("책.zip")?.number, Int.max)
        XCTAssertNil(M.parse("책.7z"))
        XCTAssertNil(M.parse("책.001"))          // 안쪽 확장자가 없으면 무엇인지 모른다
        XCTAssertNil(M.parse("책.part0.rar").flatMap { $0.style == .rarPart ? $0 : nil })
        XCTAssertNil(M.parse("01.jpg"))
    }

    func testPartNamesAndDisplay() {
        XCTAssertTrue(M.isPartName("책.part1.rar"))
        XCTAssertTrue(M.isPartName("책.r00"))
        XCTAssertTrue(M.isPartName("책.z01"))
        XCTAssertTrue(M.isPartName("책.7z.002"))
        XCTAssertFalse(M.isPartName("책.rar"))
        XCTAssertFalse(M.isPartName("책.zip"))
        XCTAssertEqual(M.displayName("만화책 01권.part01.rar"), "만화책 01권")
        XCTAssertEqual(M.displayName("만화책 01권.7z.001"), "만화책 01권")
        XCTAssertEqual(VolumeRef.archive(URL(fileURLWithPath: "/x/책.part1.rar")).displayName, "책")
        XCTAssertEqual(VolumeRef.archive(URL(fileURLWithPath: "/x/책.cb7.001")).displayName, "책")
        XCTAssertTrue(ImageFiles.isArchive("책.7z.001"))
        XCTAssertFalse(ImageFiles.isArchive("책.r00"))   // .rar가 대표한다
        // 빠진 조각 이름은 원래 자릿수·대소문자를 따른다.
        XCTAssertEqual(M.parse("Book.part01.rar")!.name(for: 7), "Book.part07.rar")
        XCTAssertEqual(M.parse("Book.7z.001")!.name(for: 12), "Book.7z.012")
        XCTAssertEqual(M.parse("Book.r05")!.name(for: 0), "Book.rar")
        XCTAssertEqual(M.parse("Book.r05")!.name(for: 101), "Book.s00")
        XCTAssertEqual(M.parse("Book.z03")!.name(for: Int.max), "Book.zip")
    }

    func testHiddenLaterParts() {
        let names = ["01권.part1.rar", "01권.part2.rar", "01권.part3.rar", "02권.rar", "02권.r00", "02권.r01",
                     "03권.7z.001", "03권.7z.002", "04권.zip", "04권.z01", "05권.zip", "06권.rar", "cover.jpg"]
        XCTAssertEqual(M.hiddenNames(in: names),
                       ["01권.part2.rar", "01권.part3.rar", "02권.r00", "02권.r01", "03권.7z.002", "04권.z01"])
        // 헤더상 분할이 아니면(권 이름이 part1, part2) 숨기지 않는다.
        XCTAssertEqual(M.hiddenNames(in: ["a.part1.rar", "a.part2.rar"], isRARVolume: { _ in false }), [])
    }

    func testRepresentative() {
        let names = ["책.part1.rar", "책.part2.rar", "책.part3.rar", "옛.rar", "옛.r00", "z.z01", "z.z02", "z.zip"]
        XCTAssertEqual(M.representative(of: "책.part3.rar", in: names), "책.part1.rar")
        XCTAssertNil(M.representative(of: "책.part1.rar", in: names))
        XCTAssertEqual(M.representative(of: "옛.r00", in: names), "옛.rar")
        XCTAssertEqual(M.representative(of: "z.z02", in: names), "z.zip")
        // 대소문자·정규화가 달라도 같은 묶음(macOS는 NFD 이름을 줄 수 있다).
        let nfd = "책".decomposedStringWithCanonicalMapping
        XCTAssertEqual(M.representative(of: nfd + ".PART2.RAR", in: names), "책.part1.rar")
    }

    func testOrderAndMissingParts() {
        func ordered(_ names: [String]) -> Result<[String], MultipartError> { M.groups(names)[0].orderedNames() }
        XCTAssertEqual(try ordered(["a.part10.rar", "a.part2.rar", "a.part1.rar"] + (3...9).map { "a.part\($0).rar" }).get().first, "a.part1.rar")
        XCTAssertEqual(try ordered(["a.part10.rar", "a.part2.rar", "a.part1.rar"] + (3...9).map { "a.part\($0).rar" }).get().last, "a.part10.rar")
        XCTAssertEqual(try ordered(["a.r01", "a.rar", "a.r00"]).get(), ["a.rar", "a.r00", "a.r01"])
        XCTAssertEqual(try ordered(["a.zip", "a.z02", "a.z01"]).get(), ["a.z01", "a.z02", "a.zip"])
        XCTAssertEqual(try ordered(["a.7z.002", "a.7z.001"]).get(), ["a.7z.001", "a.7z.002"])
        XCTAssertEqual(ordered(["a.part1.rar", "a.part3.rar"]), .failure(.missingPart("a.part2.rar")))
        XCTAssertEqual(ordered(["a.part02.rar", "a.part03.rar"]), .failure(.missingPart("a.part01.rar")))
        XCTAssertEqual(ordered(["a.r00", "a.r01"]), .failure(.missingPart("a.rar")))
        XCTAssertEqual(ordered(["a.z01", "a.z02"]), .failure(.missingPart("a.zip")))
        XCTAssertEqual(ordered(["a.7z.001", "a.7z.003"]), .failure(.missingPart("a.7z.002")))
    }

    // MARK: 헤더 판정

    private func crc(_ b: [UInt8]) -> UInt32 { b.withUnsafeBufferPointer { UInt32(zlib.crc32(0, $0.baseAddress, uInt($0.count))) } }
    private func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)] }

    func testRARHeaders() {
        let rar4 = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00] as [UInt8]
        let rar5 = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00] as [UInt8]
        // RAR4 메인 헤더 플래그: 0x0001 분할, 0x0080 헤더 암호, 0x0100 첫 조각
        XCTAssertEqual(M.rarInfo(head: Data(rar4 + [0, 0, 0x73, 0x11, 0x01, 13, 0, 0, 0, 0, 0, 0, 0])), .init(isVolume: true, headersEncrypted: false))
        XCTAssertEqual(M.rarInfo(head: Data(rar4 + [0, 0, 0x73, 0x80, 0x00, 13, 0, 0, 0, 0, 0, 0, 0])), .init(isVolume: false, headersEncrypted: true))
        // RAR5: CRC(4) size type=1 hflags=0 aflags
        XCTAssertEqual(M.rarInfo(head: Data(rar5 + [0, 0, 0, 0, 3, 1, 0, 1])), .init(isVolume: true, headersEncrypted: false))
        XCTAssertEqual(M.rarInfo(head: Data(rar5 + [0, 0, 0, 0, 3, 1, 0, 4])), .init(isVolume: false, headersEncrypted: false))
        XCTAssertEqual(M.rarInfo(head: Data(rar5 + [0, 0, 0, 0, 6, 4, 0, 0, 0, 0, 0])), .init(isVolume: false, headersEncrypted: true))
        XCTAssertNil(M.rarInfo(head: Data("PK\u{3}\u{4}0000000000000000".utf8)))

        // RAR4 끝 블록: CRC16 0x7B flags size=7
        func end4(_ flags: UInt16) -> [UInt8] {
            let body: [UInt8] = [0x7B, UInt8(flags & 0xFF), UInt8(flags >> 8), 7, 0]
            let c = crc(body) & 0xFFFF
            return [UInt8(c & 0xFF), UInt8(c >> 8)] + body
        }
        let junk = [UInt8](repeating: 0x5A, count: 40)
        XCTAssertEqual(M.rarHasMoreVolumes(tail: Data(junk + end4(0x4001))), true)
        XCTAssertEqual(M.rarHasMoreVolumes(tail: Data(junk + end4(0x4000))), false)
        // RAR5 끝 헤더: CRC32 size=3 type=5 hflags eflags (조각 끝의 0 채움 허용)
        func end5(_ eflags: UInt8) -> [UInt8] { let body: [UInt8] = [3, 5, 4, eflags]; return le32(crc(body)) + body }
        XCTAssertEqual(M.rarHasMoreVolumes(tail: Data(junk + end5(1) + [0, 0, 0, 0, 0, 0, 0, 0])), true)
        XCTAssertEqual(M.rarHasMoreVolumes(tail: Data(junk + end5(0))), false)
        // CRC가 안 맞으면 모른다(우연히 0x7B가 있는 데이터).
        var broken = end4(0x0001); broken[0] ^= 0xFF
        XCTAssertNil(M.rarHasMoreVolumes(tail: Data(junk + broken)))
    }

    func testSevenZipTotalSize() throws {
        let data = try Data(contentsOf: Bundle(for: Self.self).url(forResource: "solid", withExtension: "7z")!)
        XCTAssertEqual(M.sevenZipTotalSize(head: data), UInt64(data.count))
        XCTAssertNil(M.sevenZipTotalSize(head: Data(repeating: 0, count: 32)))
    }

    // MARK: 실제 파일 (7z 바이트 분할 = 그냥 조각내기)

    private func splitFolder(_ data: Data, base: String, chunk: Int) throws -> (URL, [URL]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (i, start) in stride(from: 0, to: data.count, by: chunk).enumerated() {
            let url = dir.appendingPathComponent(String(format: "%@.%03d", base, i + 1))
            try data.subdata(in: start ..< min(start + chunk, data.count)).write(to: url)
            urls.append(url)
        }
        return (dir, urls)
    }

    func testSplit7zOpensAsOneVolume() throws {
        let data = try Data(contentsOf: Bundle(for: Self.self).url(forResource: "solid", withExtension: "7z")!)
        let (dir, parts) = try splitFolder(data, base: "권.7z", chunk: 100)
        XCTAssertEqual(parts.count, 4)
        let cache = ArchiveCache()
        let series = try BookLoader.shelf(for: dir, cache: cache)
        XCTAssertEqual(series.volumes.count, 1, "뒤 조각은 권 목록에 없어야 한다")
        // 가운데 조각을 열어도 첫 조각부터 연다.
        let shelf = try BookLoader.shelf(for: parts[2], cache: cache)
        XCTAssertEqual(shelf.current.fileURL.lastPathComponent, "권.7z.001")
        XCTAssertEqual(shelf.current.displayName, "권")
        let book = try BookLoader.load(shelf.current, cache: cache)
        XCTAssertEqual(book.pages.map(\.name), ["권/01.png", "권/02.png", "권/03.png"])
        XCTAssertEqual(ImagePipeline.size(of: try book.pages[1].data()), CGSize(width: 40, height: 30))
    }

    func testSplit7zMissingPartsAreNamed() throws {
        let data = try Data(contentsOf: Bundle(for: Self.self).url(forResource: "solid", withExtension: "7z")!)
        let (_, parts) = try splitFolder(data, base: "권.7z", chunk: 100)
        try FileManager.default.removeItem(at: parts[3])
        // 마지막 조각: 7z 서명 헤더의 전체 크기로 안다.
        XCTAssertThrowsError(try BookLoader.load(.archive(parts[0]), cache: ArchiveCache())) {
            XCTAssertEqual($0 as? MultipartError, .missingPart("권.7z.004"))
        }
        try FileManager.default.removeItem(at: parts[1])
        XCTAssertThrowsError(try BookLoader.load(.archive(parts[0]), cache: ArchiveCache())) {
            XCTAssertEqual($0 as? MultipartError, .missingPart("권.7z.002"))
            XCTAssertTrue($0.localizedDescription.contains("권.7z.002"))
        }
    }

    func testSplitZipBytesOpenViaLibarchive() throws {
        var zb = ZipBuilder()
        let png = try Data(contentsOf: Bundle(for: Self.self).url(forResource: "solid", withExtension: "7z")!)  // 내용은 상관없다
        for i in 1...3 { zb.add(Data("p\(i).png".utf8), png + Data([UInt8(i)])) }
        let (dir, parts) = try splitFolder(zb.build(), base: "책.zip", chunk: 300)
        XCTAssertGreaterThan(parts.count, 2)
        let shelf = try BookLoader.shelf(for: dir, cache: ArchiveCache())
        XCTAssertEqual(shelf.volumes.count, 1)
        let book = try BookLoader.load(shelf.current, cache: ArchiveCache())
        XCTAssertEqual(book.pages.map(\.name), ["p1.png", "p2.png", "p3.png"])
        XCTAssertEqual(try book.pages[1].data(), png + Data([2]))
    }

    // MARK: 암호

    private func copyFixture(_ name: String, _ ext: String) throws -> URL {
        let src = Bundle(for: Self.self).url(forResource: name, withExtension: ext)!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name + "." + ext)
        try FileManager.default.copyItem(at: src, to: url)
        return url
    }

    func testEncryptedZipAsksRetriesAndDecrypts() throws {
        for (name, ext) in [("enc_zipcrypto", "zip"), ("enc_aes", "cbz")] {
            ArchivePasswords.shared.removeAll()
            let url = try copyFixture(name, ext)
            let cache = ArchiveCache()
            var key = ""
            XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache)) {
                guard case ArchivePasswordError.required(_, let k) = $0 else { return XCTFail("\($0)") }
                key = k
            }
            ArchivePasswords.shared.setEntered("wrong", for: key)
            XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache)) {
                guard case ArchivePasswordError.incorrect = $0 else { return XCTFail("\($0)") }
            }
            ArchivePasswords.shared.setEntered("jjok-pw", for: key)
            let book = try BookLoader.load(.archive(url), cache: cache)
            XCTAssertEqual(book.pages.map(\.name), ["01.png", "02.png"], name)
            XCTAssertEqual(ImagePipeline.size(of: try book.pages[1].data()), CGSize(width: 40, height: 30), name)
            XCTAssertNotNil(book.pages[0].headerData())
        }
        // 이번 실행에서 맞았던 암호는 같은 암호의 다른 권에 먼저 시도한다(묻지 않는다).
        let other = try copyFixture("enc_zipcrypto", "zip")
        XCTAssertEqual(try BookLoader.load(.archive(other), cache: ArchiveCache()).pages.count, 2)
        ArchivePasswords.shared.removeAll()
    }

    func testEncrypted7zSaysUnsupported() throws {
        let url = try copyFixture("enc", "7z")
        XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: ArchiveCache())) {
            guard case ArchivePasswordError.unsupported = $0 else { return XCTFail("\($0)") }
        }
    }
}
