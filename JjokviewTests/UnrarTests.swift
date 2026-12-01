import XCTest
import zlib
import CUnrar
@testable import Jjokview

/// 암호 RAR(unrar). 픽스처는 RAR 7.23(RAR5)·6.24(RAR4, -ma4)로 만들었다. 암호는 모두 "jjok-pw".
/// 내용: 권/01.png(20×10), 권/02.png(40×30), 권/03 한글.png(30×20), 권/readme.txt, 권/(폴더).
final class UnrarTests: XCTestCase {
    private let password = "jjok-pw"
    private let expectedNames = ["권/01.png", "권/02.png", "권/03 한글.png"]
    private let expectedSizes = [CGSize(width: 20, height: 10), CGSize(width: 40, height: 30), CGSize(width: 30, height: 20)]

    override func setUp() { ArchivePasswords.shared.removeAll() }
    override func tearDown() { ArchivePasswords.shared.removeAll() }

    private func fixtureURL(_ file: String) -> URL {
        let ns = file as NSString
        return Bundle(for: Self.self).url(forResource: ns.deletingPathExtension, withExtension: ns.pathExtension)!
    }

    /// 픽스처를 새 임시 폴더로 복사한다(지문이 같아도 테스트끼리 섞이지 않게 폴더를 나눈다).
    private func copy(_ files: [String]) throws -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("unrar-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try files.map { f in
            let url = dir.appendingPathComponent(f)
            try FileManager.default.copyItem(at: fixtureURL(f), to: url)
            return url
        }
    }

    private func assertPages(_ book: Book, _ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(book.pages.map(\.name), expectedNames, label, file: file, line: line)
        for (page, size) in zip(book.pages, expectedSizes) {
            XCTAssertEqual(ImagePipeline.size(of: try page.data()), size, label, file: file, line: line)
        }
    }

    /// 묻고(required) → 틀리면 다시 묻고(incorrect) → 맞으면 쪽이 풀린다. RAR5 파일 암호 / RAR5 헤더 암호+solid / RAR4 solid / RAR4 헤더 암호.
    func testEncryptedRARAsksRetriesAndDecrypts() throws {
        for name in ["rar5_enc.cbr", "rar5_hp_solid.rar", "rar4_enc_solid.rar", "rar4_hp.rar"] {
            ArchivePasswords.shared.removeAll()
            let url = try copy([name])[0]
            XCTAssertTrue(UnrarReader.isEncryptedRAR([url]), name)
            let cache = ArchiveCache()
            var key = ""
            XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache), name) {
                guard case ArchivePasswordError.required(_, let k) = $0 else { return XCTFail("\(name): \($0)") }
                key = k
            }
            XCTAssertTrue(key.hasPrefix("r:"), "책 지문 체계(r:)를 그대로 쓴다")
            ArchivePasswords.shared.setEntered("wrong", for: key)
            XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache), name) {
                guard case ArchivePasswordError.incorrect = $0 else { return XCTFail("\(name): \($0)") }
            }
            ArchivePasswords.shared.setEntered(password, for: key)
            let book = try BookLoader.load(.archive(url), cache: cache)
            XCTAssertEqual(book.fingerprint, key)
            try assertPages(book, name)
            XCTAssertNotNil(book.pages[0].headerData(), "\(name): 한 번 푼 쪽은 메모리에 있다")
        }
        // 이번 실행에서 맞았던 암호는 같은 암호의 다른 권에 먼저 시도한다(묻지 않는다).
        let other = try copy(["rar5_enc.cbr"])[0]
        XCTAssertEqual(try BookLoader.load(.archive(other), cache: ArchiveCache()).pages.count, 3)
    }

    /// 암호 없는 RAR·7z·ZIP은 지금처럼 libarchive/자체 파서로 간다.
    func testPlainArchivesStayOnLibarchive() throws {
        for name in ["rar5_plain.rar", "rar4_plain.rar", "rar4_cp949_plain.rar"] {
            let url = try copy([name])[0]
            XCTAssertFalse(UnrarReader.isEncryptedRAR([url]), name)
            let book = try BookLoader.load(.archive(url), cache: ArchiveCache())
            guard case .libarchive = book.pages[0].ref else { return XCTFail("\(name) should use libarchive") }
        }
        XCTAssertFalse(UnrarReader.isEncryptedRAR([fixtureURL("solid.7z")]))
        XCTAssertFalse(UnrarReader.isEncryptedRAR([fixtureURL("enc_zipcrypto.zip")]))
    }

    /// 같은 RAR를 libarchive와 unrar로 열었을 때 쪽 이름·순서·ID·데이터가 같아야 한다(북마크 = 쪽 ID).
    /// 암호 RAR가 나중에 같은 내용의 암호 없는 RAR로 바뀌어도, 혹은 그 반대여도 쪽 ID가 이어진다.
    func testUnrarMatchesLibarchiveOnPlainRAR() throws {
        for name in ["rar5_plain.rar", "rar4_plain.rar", "rar4_cp949_plain.rar"] {
            let url = try copy([name])[0]
            let viaLibarchive = try BookLoader.load(.archive(url), cache: ArchiveCache())
            ArchivePasswords.shared.setEntered("unused", for: "r:test-" + name)
            let viaUnrar = try BookLoader.unrarBook(url, parts: nil, volume: .archive(url), fingerprint: "r:test-" + name,
                                                     seriesKey: "s", cache: ArchiveCache(), override: .automatic)
            guard case .unrar = viaUnrar.pages[0].ref else { return XCTFail(name) }
            XCTAssertEqual(viaUnrar.pages.map(\.id), viaLibarchive.pages.map(\.id), name)
            XCTAssertEqual(viaUnrar.pages.map(\.name), viaLibarchive.pages.map(\.name), name)
            XCTAssertEqual(viaUnrar.detectedEncoding, viaLibarchive.detectedEncoding, name)
            for (a, b) in zip(viaUnrar.pages, viaLibarchive.pages) {
                XCTAssertEqual(try a.data(), try b.data(), name)
            }
        }
        // 암호 RAR의 쪽 ID도 같은 이름이면 암호 없는 RAR와 같다.
        let plain = try BookLoader.load(.archive(try copy(["rar5_plain.rar"])[0]), cache: ArchiveCache())
        ArchivePasswords.shared.setEntered(password, for: "r:enc")
        let enc = try BookLoader.unrarBook(try copy(["rar5_enc.cbr"])[0], parts: nil, volume: .archive(URL(fileURLWithPath: "/x.cbr")),
                                           fingerprint: "r:enc", seriesKey: "s", cache: ArchiveCache(), override: .automatic)
        XCTAssertEqual(enc.pages.map(\.id), plain.pages.map(\.id))
    }

    /// 오래된 RAR4 코드페이지 이름(CP949 바이트, 유니코드 이름 없음). 원본 unrar는 macOS에서 이 이름을 빈 문자열로 만든다
    /// (ThirdParty/unrar/strfn.cpp 패치로 원본 바이트를 받는다). 이름 판정은 ZIP과 같은 CP949 점수 비교.
    func testLegacyCP949NamesInEncryptedRAR4() throws {
        let url = try copy(["rar4_cp949_enc.rar"])[0]
        XCTAssertTrue(UnrarReader.isEncryptedRAR([url]))
        let reader = try UnrarReader(url: url, password: password)
        XCTAssertEqual(reader.entries.map(\.rawName), [Data([0xB1, 0xC7]) + Data("/01.png".utf8), Data([0xB1, 0xC7]) + Data("/02.png".utf8)])
        XCTAssertEqual(reader.entries.map(\.utf8Name), [nil, nil])
        ArchivePasswords.shared.setEntered(password, for: "r:cp949")
        let book = try BookLoader.unrarBook(url, parts: nil, volume: .archive(url), fingerprint: "r:cp949", seriesKey: "s",
                                            cache: ArchiveCache(), override: .automatic)
        XCTAssertEqual(book.pages.map(\.name), ["권/01.png", "권/02.png"])
        XCTAssertEqual(book.detectedEncoding, .cp949)
        XCTAssertEqual(ImagePipeline.size(of: try book.pages[1].data()), CGSize(width: 40, height: 30))
    }

    /// 분할 암호 RAR: RAR5 헤더 암호(.partN.rar, 헤더로는 분할인지 못 읽는다), RAR4 옛 이름(.rar + .r00 .r01).
    func testEncryptedSplitRAR() throws {
        let sets = [["rar5_hp_vol.part1.rar", "rar5_hp_vol.part2.rar", "rar5_hp_vol.part3.rar"],
                    ["rar4_vol.rar", "rar4_vol.r00", "rar4_vol.r01"]]
        for files in sets {
            ArchivePasswords.shared.removeAll()
            let urls = try copy(files)
            let dir = urls[0].deletingLastPathComponent()
            let cache = ArchiveCache()
            let shelf = try BookLoader.shelf(for: dir, cache: cache)
            XCTAssertEqual(shelf.volumes.count, 1, "\(files[0]): 뒤 조각은 권 목록에 없어야 한다")
            // 가운데 조각을 열어도 첫 조각부터 연다.
            XCTAssertEqual(try BookLoader.shelf(for: urls[1], cache: cache).current.fileURL.lastPathComponent, files[0])
            var key = ""
            XCTAssertThrowsError(try BookLoader.load(shelf.current, cache: cache)) {
                guard case ArchivePasswordError.required(_, let k) = $0 else { return XCTFail("\(files[0]): \($0)") }
                key = k
            }
            ArchivePasswords.shared.setEntered(password, for: key)
            let book = try BookLoader.load(shelf.current, cache: cache)
            XCTAssertEqual(book.pages.count, 3, files[0])
            for page in book.pages { XCTAssertNotNil(ImagePipeline.size(of: try page.data()), files[0]) }

            // 넘겨준 조각 목록 밖의 파일은 읽지 않는다(샌드박스 밖 조각을 unrar가 스스로 찾아 여는 일이 없게).
            XCTAssertThrowsError(try UnrarReader(url: urls[0], parts: Array(urls.prefix(2)), password: password)) {
                guard case UnrarReader.ReaderError.missingVolume = $0 else { return XCTFail("\(files[0]): \($0)") }
            }
            // 마지막 조각이 없으면 오류(빠진 조각). 쪽 일부만 보여 주지 않는다.
            try FileManager.default.removeItem(at: urls[2])
            XCTAssertThrowsError(try BookLoader.load(.archive(urls[0]), cache: ArchiveCache())) {
                switch $0 {
                case UnrarReader.ReaderError.missingVolume, MultipartError.missingPart: break
                default: XCTFail("\(files[0]): \($0)")
                }
            }
        }
    }

    /// 손상된 암호 RAR: 크래시 없이 오류. 데이터 영역을 깨면 그 쪽만 실패한다.
    func testDamagedEncryptedRARDoesNotCrash() throws {
        let src = try Data(contentsOf: fixtureURL("rar5_enc.cbr"))
        for cut in [10, 100, src.count / 2, src.count - 20] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("cut-\(cut)-" + UUID().uuidString + ".rar")
            try src.prefix(cut).write(to: url)
            _ = UnrarReader.isEncryptedRAR([url])
            _ = try? UnrarReader(url: url, password: password).entries
        }
        for name in ["rar5_enc.cbr", "rar5_hp_solid.rar", "rar4_enc_solid.rar", "rar4_hp.rar"] {
            var data = try Data(contentsOf: fixtureURL(name))
            for i in stride(from: data.count / 3, to: data.count / 3 + 64, by: 1) { data[i] ^= 0x5A }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("flip-" + UUID().uuidString + "-" + name)
            try data.write(to: url)
            if let reader = try? UnrarReader(url: url, password: password) {
                for e in reader.entries { _ = try? reader.data(at: e.index) }
            }
        }
    }

    /// solid 암호 RAR에서 메모리 상한을 넘은 쪽은 쌓지 않고, 요청 때 처음부터 다시 풀어 준다.
    func testSolidOverBudgetFallsBackToRereading() throws {
        for name in ["rar5_hp_solid.rar", "rar4_enc_solid.rar"] {
            let url = try copy([name])[0]
            let reader = try UnrarReader(url: url, password: password, solidBudget: 1000)   // 01.png(678B)만 들어간다
            XCTAssertTrue(reader.isSolid, name)
            let images = reader.entries.filter { ImageFiles.isImage(String(decoding: $0.rawName, as: UTF8.self)) }
            XCTAssertEqual(images.count, 3, name)
            reader.startExtraction(indices: Set(images.map(\.index)))
            for (e, size) in zip(images.sorted { $0.size < $1.size }, [CGSize(width: 20, height: 10), CGSize(width: 30, height: 20), CGSize(width: 40, height: 30)]) {
                XCTAssertEqual(ImagePipeline.size(of: try reader.data(at: e.index)), size, name)
            }
            let ready = images.filter { reader.isReady($0.index) }.map(\.size)
            XCTAssertEqual(ready, [678], "\(name): 상한 안에 든 쪽만 메모리에")
            reader.cancel()
            XCTAssertThrowsError(try reader.data(at: images[0].index), "취소 후에는 놓는다")
        }
    }

    func testEncrypted7zMessageMentionsOnly7z() {
        let message = ArchivePasswordError.unsupported(file: "a.7z").localizedDescription
        XCTAssertTrue(message.contains("7z"))
        XCTAssertFalse(message.contains("RAR and 7z"))
    }

    // MARK: 조작된 RAR (2026-11-30 출시 전 점검)

    /// "split before" 머리글 2만 개짜리 RAR5(약 500KB). UnRAR 7.23은 머리글마다 RARReadHeaderEx를 재귀 호출해
    /// 512KB 스택 스레드(GCD 전역 큐)에서 스택이 넘쳐 앱이 죽었다(SIGBUS). 7.30 beta 2의 반복문을 가져왔다.
    func testManySplitBeforeHeadersDoNotOverflowStack() throws {
        func vint(_ n: Int) -> [UInt8] {
            var n = n, out: [UInt8] = []
            repeat { var b = UInt8(n & 0x7F); n >>= 7; if n != 0 { b |= 0x80 }; out.append(b) } while n != 0
            return out
        }
        func header(_ body: [UInt8]) -> [UInt8] {
            let size = vint(body.count)
            let crc = (size + body).withUnsafeBufferPointer { UInt32(zlib.crc32(0, $0.baseAddress, uInt($0.count))) }
            return withUnsafeBytes(of: crc.littleEndian) { Array($0) } + size + body
        }
        var out: [UInt8] = Array("Rar!".utf8) + [0x1A, 0x07, 0x01, 0x00]
        out += header(vint(1) + vint(0) + vint(0))
        for i in 0..<20_000 {
            let name = Array(String(format: "p%06d.png", i).utf8)
            var body = vint(2) + vint(0x0008 | 0x0002) + vint(0)   // 파일 머리글, split before, 데이터 0
            body += vint(0) + vint(0) + vint(0x20) + vint(0) + vint(1) + vint(name.count) + name
            out += header(body)
        }
        out += header(vint(5) + vint(0) + vint(0))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-deep.rar")
        try Data(out).write(to: url)

        let done = expectation(description: "scan")
        let t = Thread {
            _ = UnrarReader.isEncryptedRAR([url])
            _ = try? BookLoader.load(.archive(url), cache: ArchiveCache())
            done.fulfill()
        }
        t.stackSize = 512 * 1024   // GCD 전역 큐 스레드와 같은 크기
        t.start()
        wait(for: [done], timeout: 60)
    }

    /// RAR4는 암호 확인 값이 없다. 크기 0인 암호 엔트리로 확인하면 CRC가 늘 맞아 틀린 암호가 통과했고,
    /// 그 암호를 기억해 다시 묻지도 않았다. 확인은 크기 있는 그림으로 한다.
    func testRAR4WrongPasswordIsNotAcceptedViaEmptyEntry() throws {
        ArchivePasswords.shared.removeAll()
        defer { ArchivePasswords.shared.removeAll() }
        let url = try copy(["rar4_emptyprobe.rar"])[0]   // 00empty.txt(0바이트) + 01.png + 02.png, 암호 "pw"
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
        ArchivePasswords.shared.setEntered("pw", for: key)
        let book = try BookLoader.load(.archive(url), cache: cache)
        XCTAssertEqual(book.pages.count, 2)
        for p in book.pages { XCTAssertNotNil(ImagePipeline.size(of: try p.data())) }
    }

    // MARK: 속도 개선(열어 둔 핸들로 이어 읽기, 2026-12-01)

    /// 암호 RAR·ZIP은 열어 둔 핸들로 앞으로 이어 읽고, 뒤로 가면 다시 연다. 어떤 순서로 읽어도 그 쪽이 나와야 한다.
    /// 픽스처: 12쪽, n번째 쪽은 가로 10+n px(크기로 어느 쪽인지 안다). 암호 "jjok-pw".
    func testEncryptedRandomOrderReadsReturnTheRightPage() throws {
        for name in ["order_enc.rar", "order_enc.zip"] {
            ArchivePasswords.shared.removeAll()
            let url = try copy([name])[0]
            let cache = ArchiveCache()
            var key = ""
            XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache)) {
                guard case ArchivePasswordError.required(_, let k) = $0 else { return XCTFail("\(name): \($0)") }
                key = k
            }
            ArchivePasswords.shared.setEntered(password, for: key)
            let book = try BookLoader.load(.archive(url), cache: cache)
            XCTAssertEqual(book.pages.count, 12, name)
            func width(_ i: Int) throws -> CGFloat? { ImagePipeline.size(of: try book.pages[i].data())?.width }
            func headerWidth(_ i: Int) -> CGFloat? { book.pages[i].headerData().flatMap(ImagePipeline.size(of:))?.width }
            // 앞으로, 뒤로, 같은 쪽 두 번, 건너뛰기, 크기 재기(앞부분)와 섞어서.
            for i in [7, 2, 9, 0, 11, 5, 5, 3, 10, 1] {
                XCTAssertEqual(try width(i), CGFloat(10 + i), "\(name) p\(i)")
                let h = (i * 5) % 12
                XCTAssertEqual(headerWidth(h), CGFloat(10 + h), "\(name) header p\(h)")
            }
            // 여러 스레드에서 동시에.
            let group = DispatchGroup()
            let lock = NSLock()
            var wrong: [Int] = []
            for i in (0..<12).reversed() + Array(0..<12) {
                DispatchQueue.global().async(group: group) {
                    let w = try? width(i)
                    if w != CGFloat(10 + i) { lock.lock(); wrong.append(i); lock.unlock() }
                }
            }
            group.wait()
            XCTAssertEqual(wrong, [], name)
        }
    }

    /// 한글 암호. ZIP 암호는 바이트라 한국어 윈도우 ZipCrypto는 CP949, 맥 zip은 UTF-8로 저장된다 — 둘 다 열려야 한다.
    /// AES-256 PDF는 NFC로만 열린다(CoreGraphics). 입력이 자모 분리형(NFD)이어도 열려야 한다. 암호 "만화암호".
    func testKoreanPasswordsForZipAndPDF() throws {
        let nfc = "만화암호".precomposedStringWithCanonicalMapping
        let nfd = "만화암호".decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Data(nfc.utf8), Data(nfd.utf8))
        for name in ["kopw_cp949.zip", "kopw_utf8.zip", "kopw_r6.pdf"] {
            for typed in [nfc, nfd] {
                ArchivePasswords.shared.removeAll()
                let url = try copy([name])[0]
                let cache = ArchiveCache()
                var key = ""
                XCTAssertThrowsError(try BookLoader.load(.archive(url), cache: cache)) {
                    guard case ArchivePasswordError.required(_, let k) = $0 else { return XCTFail("\(name): \($0)") }
                    key = k
                }
                ArchivePasswords.shared.setEntered(typed, for: key)
                let book = try BookLoader.load(.archive(url), cache: cache)
                XCTAssertFalse(book.pages.isEmpty, name)
                XCTAssertNotNil(ImagePipeline.size(of: try book.pages[0].data()), "\(name) \(typed == nfc ? "NFC" : "NFD")")
            }
        }
        ArchivePasswords.shared.removeAll()
    }

    /// RAR 오류 원인은 문장 그대로. "압축파일을 열 수 없습니다 (RAR 파일을 열 수 없습니다)."처럼 겹치지 않게.
    func testRARErrorMessagesAreNotWrapped() {
        for code in [JV_RAR_BAD_DATA, JV_RAR_EOPEN, JV_RAR_TOO_LARGE, Int32(99)] {
            let text = UnrarReader.ReaderError.open(code).localizedDescription
            XCTAssertEqual(text, UnrarReader.ReaderError.describe(code))
            XCTAssertTrue(text.hasSuffix("."), text)
        }
    }
}
