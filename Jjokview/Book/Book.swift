import CryptoKit
import Foundation
import ImageIO

enum ImageFiles {
    static let extensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "avif", "jxl"]
    static let zipExtensions: Set<String> = ["zip", "cbz"]
    static let otherArchiveExtensions: Set<String> = ["rar", "cbr", "7z", "cb7", "tar", "cbt"]
    /// PDF도 권 하나로 다룬다(폴더 안의 PDF들 = 시리즈). 압축 안의 PDF는 열지 않는다.
    static let pdfExtensions: Set<String> = ["pdf"]
    static var archiveExtensions: Set<String> { zipExtensions.union(otherArchiveExtensions).union(pdfExtensions) }
    static func isPDF(_ url: URL) -> Bool { pdfExtensions.contains(url.pathExtension.lowercased()) }

    /// ImageIO가 이 형식들만 디코딩하게 한다(프로세스 전체). 압축 안의 파일은 남이 만든 입력이라,
    /// 만화에 안 쓰는 드문 형식의 디코더(실제 iOS 공격이 이런 경로로 들어왔다)를 아예 열지 않는다.
    /// icns는 앱 아이콘·알림 창 그림용. jpeg-2000은 PDF 안의 JPX 이미지용(CoreGraphics가 PDF를 그릴 때도 이 목록을 따라서,
    /// 빼면 스캔 책 PDF가 빈 쪽으로 나온다 — 실측). 확장자 목록(`extensions`)을 바꾸면 여기도 맞출 것.
    static let decoderTypes = ["public.jpeg", "public.png", "com.compuserve.gif", "org.webmproject.webp", "com.microsoft.bmp",
                               "public.tiff", "public.heic", "public.heif", "public.avif", "public.jpeg-xl", "public.jpeg-2000",
                               "com.apple.icns"]

    /// 프로세스에서 한 번만 부를 수 있다(두 번째 호출은 -50으로 실패). 앱 시작 때 부른다.
    static func restrictDecoders() {
        guard #available(macOS 14.2, *) else { return }   // 14.0–14.1은 API가 없다(확장자 검사만)
        let status = CGImageSourceSetAllowableTypes(decoderTypes as CFArray)
        if status != noErr { NSLog("Jjokview: CGImageSourceSetAllowableTypes failed (\(status))") }
    }

    static func isImage(_ name: String) -> Bool {
        guard !isJunk(name) else { return false }
        return extensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func isArchive(_ name: String) -> Bool {
        guard !isJunk(name) else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        if archiveExtensions.contains(ext) { return true }
        // 바이트 분할 조각(책.7z.001). .r00·.z01은 첫 파일(.rar·.zip)이 대표하므로 권으로 세지 않는다.
        guard ext.count >= 3, ext.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return false }
        return MultipartArchive.parse((name as NSString).lastPathComponent)?.style == .numbered
    }

    /// __MACOSX, AppleDouble(._), .DS_Store, Thumbs.db 등(윈도우에서 만든 만화 zip에는 Thumbs.db가 자주 섞여 있다).
    static func isJunk(_ path: String) -> Bool {
        let comps = path.split(separator: "/")
        if comps.contains(where: { $0 == "__MACOSX" || $0.hasPrefix(".") }) { return true }
        let last = comps.last.map(String.init)?.lowercased() ?? ""
        return last.hasPrefix("._") || last == "thumbs.db" || last == "desktop.ini"
    }
}

enum NaturalSort {
    /// 경로 컴포넌트 단위 자연 정렬(1 < 2 < 10). 폴더 구조가 섞여도 폴더끼리 먼저 묶인다.
    static func less(_ a: String, _ b: String) -> Bool {
        let ca = a.split(separator: "/"), cb = b.split(separator: "/")
        for (x, y) in zip(ca, cb) where x != y {
            let r = String(x).localizedStandardCompare(String(y))
            if r != .orderedSame { return r == .orderedAscending }
        }
        return ca.count < cb.count
    }
}

enum Hashing {
    static func hex(_ data: Data, length: Int = 32) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(length).description
    }

    /// 크기 + 앞 64KB + 뒤 64KB. 파일을 옮기거나 이름을 바꿔도 같은 책으로 인식한다.
    static func fingerprint(of source: ByteSource) -> String {
        var h = SHA256()
        var size = source.size
        h.update(data: Data(bytes: &size, count: 8))
        if let head = try? source.read(at: 0, count: 65_536) { h.update(data: head) }
        if source.size > 65_536, let tail = try? source.read(at: source.size - 65_536, count: 65_536) { h.update(data: tail) }
        return h.finalize().map { String(format: "%02x", $0) }.joined().prefix(32).description
    }
}

/// 한 권 안의 한 쪽(이미지 한 장).
struct Page {
    enum Ref {
        case file(URL)
        case zip(ZipArchive, ZipArchive.Entry)
        case libarchive(LibArchiveReader, Int)
        case pdf(PDFSource, Int)
        case unrar(UnrarReader, Int)
    }

    /// 북마크 앵커. 디코딩된 이름이 아니라 원본 바이트의 해시라서 인코딩을 바꿔도 유지된다.
    var id: String
    var name: String
    var ref: Ref

    func data() throws -> Data {
        switch ref {
        case .file(let url): return try Data(contentsOf: url, options: .mappedIfSafe)
        case .zip(let z, let e): return try z.data(of: e)
        case .libarchive(let r, let i): return try r.data(at: i)
        case .pdf(let s, let i): return try s.data(i)
        case .unrar(let r, let i): return try r.data(at: i)
        }
    }

    /// PDF에서 그려야 하는 쪽이면 화면 크기(`maxPixel`)로 그린 이미지. 아니면 nil(데이터를 풀어 디코딩한다).
    func renderedImage(maxPixel: Int) throws -> CGImage? {
        guard case .pdf(let s, let i) = ref, s.needsRender(i) else { return nil }
        return try s.renderImage(i, longSide: CGFloat(maxPixel))
    }

    /// 이미지를 풀지 않고 아는 픽셀 크기(PDF). 나머지는 nil(헤더를 읽어 잰다).
    var intrinsicSize: CGSize? {
        if case .pdf(let s, let i) = ref { return s.pixelSize(i) }
        return nil
    }

    /// 이미지 크기만 알아내기 위한 앞부분. 풀기 전인 solid 페이지는 nil.
    func headerData() -> Data? {
        switch ref {
        case .file(let url):
            guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? fh.close() }
            return try? fh.read(upToCount: 65_536)
        case .zip(let z, let e): return try? z.prefix(of: e, count: 65_536)
        case .libarchive(let r, let i): return r.headerData(at: i)
        case .pdf: return nil
        case .unrar(let r, let i): return r.headerData(at: i)
        }
    }
}

/// 한 권을 가리키는 위치. 시리즈 안에서 이전/다음 권으로 이동할 때 쓴다.
extension URL {
    /// 비교용 경로. 같은 파일도 URL(fileURLWithPath:)는 경로 전체가 NFD, 폴더 목록은 "NFD 폴더 + NFC 파일명"이라
    /// URL == 로는 다르게 나온다(한글 이름 시리즈에서 현재 권을 못 찾아 다음 권으로 못 넘어가던 원인).
    var comparablePath: String { standardizedFileURL.path.precomposedStringWithCanonicalMapping }
}

enum VolumeRef: Equatable {
    case folder(URL)
    case archive(URL)
    /// 바깥 zip 안에 들어 있는 권 zip. 경로는 바깥 zip 기준, 디코딩 후 NFC.
    case nested(outer: URL, path: String)
    /// 아카이브 안의 폴더 하나를 한 권으로 본다(회차 폴더가 든 웹툰 zip 등).
    case archiveFolder(outer: URL, prefix: String)

    static func == (a: VolumeRef, b: VolumeRef) -> Bool {
        switch (a, b) {
        case let (.folder(x), .folder(y)), let (.archive(x), .archive(y)): return x.comparablePath == y.comparablePath
        case let (.nested(x, p), .nested(y, q)), let (.archiveFolder(x, p), .archiveFolder(y, q)):
            return x.comparablePath == y.comparablePath && p == q
        default: return false
        }
    }

    var displayName: String {
        switch self {
        case .folder(let u): return u.lastPathComponent.precomposedStringWithCanonicalMapping
        case .archive(let u):
            // 분할 압축은 조각 표시를 뗀다(책.part1.rar → 책, 책.7z.001 → 책).
            if let name = MultipartArchive.displayName(u.lastPathComponent) { return name.precomposedStringWithCanonicalMapping }
            return u.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
        case .nested(_, let p): return ((p as NSString).lastPathComponent as NSString).deletingPathExtension
        case .archiveFolder(_, let p): return (p as NSString).lastPathComponent
        }
    }

    /// 시리즈 이름: 폴더·압축 한 권이면 들어 있는 폴더, 묶음 압축 안의 권이면 그 압축 이름. 루트면 빈 문자열.
    var seriesName: String {
        let name: String
        switch self {
        case .nested(let o, _), .archiveFolder(let o, _): name = o.deletingPathExtension().lastPathComponent
        case .folder(let u), .archive(let u): name = u.deletingLastPathComponent().lastPathComponent
        }
        return name == "/" ? "" : name.precomposedStringWithCanonicalMapping
    }

    /// 권 목록 정렬: 이름(확장자 뗀) 자연 정렬, 같으면 전체 파일 이름으로(a, a.cbz, a.zip 순서가 늘 같게).
    static func naturalOrder(_ a: VolumeRef, _ b: VolumeRef) -> Bool {
        let x = a.displayName, y = b.displayName
        if x != y { return NaturalSort.less(x, y) }
        return a.fileURL.lastPathComponent < b.fileURL.lastPathComponent
    }

    /// 창 제목·이어보기 목록용. 권 이름이 숫자뿐이면(시리즈.zip 안의 "12.zip") 시리즈 이름을 앞에 붙인다.
    var title: String {
        let name = displayName
        guard !name.contains(where: \.isLetter) else { return name }
        let series: String
        switch self {
        case .nested(let o, _), .archiveFolder(let o, _): series = o.deletingPathExtension().lastPathComponent
        case .folder(let u), .archive(let u): series = u.deletingLastPathComponent().lastPathComponent
        }
        guard !series.isEmpty, series != "/" else { return name }
        return "\(series.precomposedStringWithCanonicalMapping) · \(name)"
    }

    /// 보안 범위 북마크를 만들 실제 파일/폴더.
    var fileURL: URL {
        switch self {
        case .folder(let u), .archive(let u): return u
        case .nested(let o, _), .archiveFolder(let o, _): return o
        }
    }
}

final class Book {
    let volume: VolumeRef
    let title: String
    let fingerprint: String
    /// 방향·레이아웃 같은 설정을 공유하는 시리즈 단위 키.
    let seriesKey: String
    let pages: [Page]
    let detectedEncoding: NameEncoding
    let usedEncoding: NameEncoding
    /// 목록이 손상돼 로컬 헤더 스캔으로 복구했는지.
    let recovered: Bool
    /// 이름에 인코딩 판정이 필요한 비ASCII 이름이 있었는지(인코딩 메뉴 활성화용).
    let hasAmbiguousNames: Bool
    /// 이미지·크기 캐시 키. 인코딩을 바꾸면 정렬이 달라져 쪽 번호가 다른 이미지를 가리키므로 인코딩까지 넣는다.
    var cacheKey: String { fingerprint + "@" + usedEncoding.rawValue }
    /// 바깥을 암호로 풀어 메모리에서 연 책(암호 묶음 zip 안의 권 zip). 쪽 참조는 평범한 `.zip`이라 따로 표시한다.
    let encryptedSource: Bool
    /// 암호로 푼 쪽이 있는 책인지. 풀린 내용(쪽 글자 인식 결과 등)을 디스크에 남기지 않는 판단에 쓴다.
    var isEncrypted: Bool {
        encryptedSource || pages.contains { p in
            switch p.ref {
            case .unrar: return true   // unrar는 암호 RAR만 연다
            case .libarchive(let r, _): return r.isEncrypted
            case .pdf(let s, _): return s.isPasswordProtected
            default: return false
            }
        }
    }

    init(volume: VolumeRef, title: String, fingerprint: String, seriesKey: String, pages: [Page],
         detectedEncoding: NameEncoding, usedEncoding: NameEncoding, recovered: Bool, hasAmbiguousNames: Bool,
         encryptedSource: Bool = false) {
        self.volume = volume
        self.title = title
        self.fingerprint = fingerprint
        self.seriesKey = seriesKey
        self.pages = pages
        self.detectedEncoding = detectedEncoding
        self.usedEncoding = usedEncoding
        self.recovered = recovered
        self.hasAmbiguousNames = hasAmbiguousNames
        self.encryptedSource = encryptedSource
    }
}
