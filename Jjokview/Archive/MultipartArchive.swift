import Foundation
import zlib

/// 분할 압축(여러 파일로 나뉜 한 아카이브). 이름 규칙으로 묶고, libarchive에 파일 목록으로 넘겨 한 권으로 연다.
/// - `이름.part1.rar, 이름.part2.rar…` (part01·part001도)
/// - 예전 RAR: `이름.rar` + `이름.r00, .r01…` (.r99 다음은 .s00)
/// - 바이트 분할: `이름.7z.001, .002…` (zip·rar·tar·cb* 도. 7-Zip·HJSplit 형식)
/// - ZIP 분할: `이름.z01, .z02…` + `이름.zip`(마지막 조각)
/// 이름 판정·묶기는 파일 접근 없는 순수 함수(테스트 대상)이고, `resolve`만 폴더를 읽는다.
enum MultipartArchive {
    enum Style: Equatable {
        case rarPart     // 이름.partN.rar
        case rarOld      // 이름.rar + 이름.rNN
        case numbered    // 이름.7z.NNN
        case zipSpanned  // 이름.zNN + 이름.zip
    }

    struct Part: Equatable {
        var style: Style
        /// 조각 순서. rarPart·numbered·zipSpanned는 1부터, rarOld는 .rar = 0, .r00 = 1.
        /// zipSpanned의 .zip(마지막 조각)은 `Int.max`.
        var number: Int
        /// 번호 자릿수(빠진 조각 이름을 만들 때 쓴다).
        var width: Int
        /// 원래 대소문자의 앞부분. numbered는 안쪽 확장자 포함(`이름.7z`).
        var base: String
        /// rarPart의 확장자(rar/cbr), rarOld의 첫 조각 확장자.
        var ext: String

        /// 같은 묶음인지 판단하는 키(대소문자·정규화 무시).
        var key: String {
            let b = base.precomposedStringWithCanonicalMapping.lowercased()
            switch style {
            case .rarPart: return "p|" + b + "|" + ext.lowercased()
            case .rarOld: return "o|" + b
            case .numbered: return "n|" + b
            case .zipSpanned: return "z|" + b
            }
        }

        /// 이 묶음에서 한 권으로 보여 줄 조각인지(목록에서 대표). 실제 대표는 `representative`가 정한다.
        var isHeadCandidate: Bool {
            switch style {
            case .rarPart, .numbered: return number == 1
            case .rarOld: return number == 0
            case .zipSpanned: return number == Int.max
            }
        }

        /// 같은 묶음의 n번째 조각 이름.
        func name(for n: Int) -> String {
            switch style {
            case .rarPart: return "\(base).part\(Self.pad(n, width)).\(ext)"
            case .numbered: return "\(base).\(Self.pad(n, max(width, 3)))"
            case .rarOld:
                if n == 0 { return "\(base).\(ext)" }
                let letter = Character(UnicodeScalar(UInt8(ascii: "r") + UInt8(min((n - 1) / 100, 8))))
                return "\(base).\(letter)\(Self.pad((n - 1) % 100, 2))"
            case .zipSpanned:
                return n == Int.max ? "\(base).zip" : "\(base).z\(Self.pad(n, max(width, 2)))"
            }
        }

        private static func pad(_ n: Int, _ width: Int) -> String {
            let s = String(n)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
    }

    // MARK: - 이름 판정 (순수 함수)

    private static let rarPartRegex = try! NSRegularExpression(pattern: #"^(.+)\.part([0-9]{1,4})\.(rar|cbr)$"#, options: [.caseInsensitive])
    private static let rarOldRegex = try! NSRegularExpression(pattern: #"^(.+)\.([rs])([0-9]{2})$"#, options: [.caseInsensitive])
    private static let numberedRegex = try! NSRegularExpression(
        pattern: #"^(.+\.(7z|cb7|zip|cbz|rar|cbr|tar|cbt))\.([0-9]{3,4})$"#, options: [.caseInsensitive])
    private static let zipSpannedRegex = try! NSRegularExpression(pattern: #"^(.+)\.z([0-9]{2,3})$"#, options: [.caseInsensitive])

    /// 파일 이름이 분할 압축의 조각(또는 조각일 수 있는 첫 파일)인지. `이름.rar`·`이름.zip`도 후보로 돌려준다
    /// (형제 .r00/.z01이 있어야 실제 묶음).
    static func parse(_ fileName: String) -> Part? {
        let name = fileName.precomposedStringWithCanonicalMapping
        let ns = name as NSString
        let range = NSRange(location: 0, length: ns.length)
        func groups(_ re: NSRegularExpression) -> [String]? {
            guard let m = re.firstMatch(in: name, range: range) else { return nil }
            return (1..<m.numberOfRanges).map { ns.substring(with: m.range(at: $0)) }
        }
        if let g = groups(rarPartRegex), let n = Int(g[1]), n > 0 {
            return Part(style: .rarPart, number: n, width: g[1].count, base: g[0], ext: g[2])
        }
        if let g = groups(numberedRegex), let n = Int(g[2]), n > 0 {
            return Part(style: .numbered, number: n, width: g[2].count, base: g[0], ext: "")
        }
        if let g = groups(rarOldRegex), let n = Int(g[2]) {
            let hundreds = g[1].lowercased() == "s" ? 100 : 0
            return Part(style: .rarOld, number: hundreds + n + 1, width: 2, base: g[0], ext: "rar")
        }
        if let g = groups(zipSpannedRegex), let n = Int(g[1]), n > 0 {
            return Part(style: .zipSpanned, number: n, width: g[1].count, base: g[0], ext: "zip")
        }
        let ext = ns.pathExtension.lowercased()
        let base = ns.deletingPathExtension
        guard !base.isEmpty else { return nil }
        if ext == "rar" || ext == "cbr" {
            return Part(style: .rarOld, number: 0, width: 2, base: base, ext: ns.pathExtension)
        }
        if ext == "zip" {
            return Part(style: .zipSpanned, number: Int.max, width: 2, base: base, ext: "zip")
        }
        return nil
    }

    /// 분할 조각 이름인지(.r00·.z01·.7z.001 등 기존 확장자 목록에 없는 것까지). 첫 파일 후보(.rar·.zip)는 제외.
    static func isPartName(_ fileName: String) -> Bool {
        guard let p = parse(fileName) else { return false }
        switch p.style {
        case .rarPart, .numbered: return true
        case .rarOld: return p.number > 0
        case .zipSpanned: return p.number != Int.max
        }
    }

    /// 표시 이름(권 이름). `책.part1.rar` → `책`, `책.7z.001` → `책`. 분할 이름이 아니면 nil.
    static func displayName(_ fileName: String) -> String? {
        guard let p = parse(fileName) else { return nil }
        switch p.style {
        case .rarPart: return p.base
        case .numbered: return (p.base as NSString).deletingPathExtension
        case .rarOld, .zipSpanned: return p.base
        }
    }

    /// 묶음 하나: 순서대로 정렬된 조각.
    struct Group {
        var parts: [(name: String, part: Part)]
        var style: Style { parts[0].part.style }

        /// 실제로 여러 조각인지(.rar 하나, .zip 하나는 묶음이 아니다).
        var isMultipart: Bool {
            switch style {
            case .rarPart, .numbered: return true
            case .rarOld, .zipSpanned: return parts.count > 1
            }
        }

        /// 목록에 한 권으로 보일 조각: 첫 조각(.zip 분할은 .zip). 없으면 가장 앞 번호.
        var representative: String {
            if style == .zipSpanned, let z = parts.first(where: { $0.part.number == Int.max }) { return z.name }
            return parts[0].name
        }

        /// libarchive에 넘길 순서의 조각 이름, 또는 빠진 첫 조각 이름.
        func orderedNames() -> Result<[String], MultipartError> {
            let template = parts[0].part
            let numbers = parts.map(\.part.number)
            let first: Int = style == .rarOld ? 0 : 1
            var expected = first
            for n in numbers where n != Int.max {
                if n != expected { return .failure(.missingPart(template.name(for: expected))) }
                expected += 1
            }
            if style == .zipSpanned, numbers.last != Int.max {
                return .failure(.missingPart(template.name(for: Int.max)))
            }
            return .success(parts.map(\.name))
        }
    }

    /// 이름 목록을 묶음별로 나눈다(조각 순서로 정렬). 분할 후보가 아닌 이름은 빠진다.
    static func groups(_ names: [String]) -> [Group] {
        var byKey: [String: [(String, Part)]] = [:]
        var order: [String] = []
        for n in names {
            guard let p = parse(n) else { continue }
            if byKey[p.key] == nil { order.append(p.key) }
            byKey[p.key, default: []].append((n, p))
        }
        return order.map { key in
            // 같은 번호가 둘이면(대소문자만 다른 이름 등) 앞의 것만 쓴다.
            var seen = Set<Int>()
            let sorted = byKey[key]!.sorted { $0.1.number < $1.1.number }.filter { seen.insert($0.1.number).inserted }
            return Group(parts: sorted.map { (name: $0.0, part: $0.1) })
        }
    }

    /// 목록에서 숨길 이름: 묶음의 대표가 아닌 조각들(`]`로 part2에 들어가지 않게).
    /// `isRARVolume`: `책.part1.rar, 책.part2.rar`이 사실 따로따로인 권일 수 있어서(권 이름을 part로 붙인 경우),
    /// partN 묶음은 첫 조각 헤더가 분할이라고 할 때만 묶는다. 인자는 묶음의 첫 조각 이름.
    static func hiddenNames(in names: [String], isRARVolume: (String) -> Bool = { _ in true }) -> Set<String> {
        var hidden = Set<String>()
        for g in groups(names) where g.isMultipart {
            if g.style == .rarPart, !isRARVolume(g.parts[0].name) { continue }
            let rep = g.representative
            for p in g.parts where p.name != rep { hidden.insert(p.name) }
        }
        return hidden
    }

    /// `name`이 속한 묶음의 대표 이름. 묶음이 아니거나 이미 대표면 nil.
    static func representative(of name: String, in names: [String]) -> String? {
        guard let p = parse(name) else { return nil }
        var all = names
        if !all.contains(name) { all.append(name) }
        guard let g = groups(all).first(where: { $0.parts.contains { $0.part.key == p.key } }), g.isMultipart else { return nil }
        let rep = g.representative
        return rep == name ? nil : rep
    }

    // MARK: - 헤더 판정 (순수 함수)

    struct RARInfo: Equatable {
        var isVolume: Bool
        var headersEncrypted: Bool
    }

    /// RAR4/RAR5 앞부분(64바이트면 충분)에서 분할 여부와 헤더 암호화를 읽는다. RAR가 아니거나 모르면 nil.
    static func rarInfo(head d: Data) -> RARInfo? {
        let b = [UInt8](d.prefix(256))
        let rar4: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        let rar5: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        if b.count >= 7 + 7, Array(b[0..<7]) == rar4 {
            // 메인 헤더: CRC(2) TYPE(1)=0x73 FLAGS(2)
            guard b[9] == 0x73 else { return nil }
            let flags = UInt16(b[10]) | UInt16(b[11]) << 8
            return RARInfo(isVolume: flags & 0x0001 != 0, headersEncrypted: flags & 0x0080 != 0)
        }
        if b.count >= 8 + 4 + 3, Array(b[0..<8]) == rar5 {
            var p = 12   // 서명 8 + CRC32 4
            guard readVInt(b, &p) != nil, let type = readVInt(b, &p) else { return nil }
            if type == 4 { return RARInfo(isVolume: false, headersEncrypted: true) }   // 아카이브 암호화 헤더
            guard type == 1, let hflags = readVInt(b, &p) else { return nil }
            if hflags & 0x1 != 0 { guard readVInt(b, &p) != nil else { return nil } }
            if hflags & 0x2 != 0 { guard readVInt(b, &p) != nil else { return nil } }
            guard let aflags = readVInt(b, &p) else { return nil }
            return RARInfo(isVolume: aflags & 0x1 != 0, headersEncrypted: false)
        }
        return nil
    }

    /// RAR 조각의 끝부분(마지막 64바이트 정도)에서 "뒤에 조각이 더 있다" 표시를 읽는다. 모르면 nil.
    /// RAR4 끝 블록(0x7B)의 EARC_NEXT_VOLUME, RAR5 끝 헤더(type 5)의 "마지막 조각 아님" 플래그. CRC로 확인한다.
    static func rarHasMoreVolumes(tail d: Data) -> Bool? {
        let b = [UInt8](d)
        let n = b.count
        guard n >= 7 else { return nil }
        func zeros(from i: Int) -> Bool { i <= n && b[i..<n].allSatisfy { $0 == 0 } }
        func crc(_ r: Range<Int>) -> UInt32 { b[r].withUnsafeBufferPointer { UInt32(zlib.crc32(0, $0.baseAddress, uInt($0.count))) } }
        // RAR5: CRC32(4) size(vint) type=5 flags(vint) endFlags(vint). 조각 끝에 0이 채워져 있기도 하다.
        for start in stride(from: n - 7, through: max(0, n - 64), by: -1) {
            var p = start + 4
            guard let size = readVInt(b, &p), size >= 3, size < 16 else { continue }
            let body = p, end = p + Int(size)
            guard end <= n, zeros(from: end) else { continue }
            var q = body
            guard readVInt(b, &q) == 5, readVInt(b, &q) != nil, let endFlags = readVInt(b, &q), q <= end else { continue }
            let stored = UInt32(b[start]) | UInt32(b[start + 1]) << 8 | UInt32(b[start + 2]) << 16 | UInt32(b[start + 3]) << 24
            guard stored == crc(start + 4 ..< end) else { continue }
            return endFlags & 0x1 != 0
        }
        // RAR4: CRC16(2) TYPE=0x7B FLAGS(2) SIZE(2) …, 블록이 파일 끝(또는 0 채움 앞)에서 끝난다.
        for start in stride(from: n - 7, through: max(0, n - 64), by: -1) where b[start + 2] == 0x7B {
            let size = Int(b[start + 5]) | Int(b[start + 6]) << 8
            guard size >= 7, start + size <= n, zeros(from: start + size) else { continue }
            let stored = UInt32(b[start]) | UInt32(b[start + 1]) << 8
            guard stored == crc(start + 2 ..< start + size) & 0xFFFF else { continue }
            let flags = UInt16(b[start + 3]) | UInt16(b[start + 4]) << 8
            return flags & 0x0001 != 0
        }
        return nil
    }

    /// 7z 서명 헤더(앞 32바이트)가 말하는 아카이브 전체 크기. 분할 조각 크기 합과 비교해 마지막 조각이 빠졌는지 본다.
    static func sevenZipTotalSize(head d: Data) -> UInt64? {
        let b = [UInt8](d.prefix(32))
        guard b.count == 32, b[0..<6].elementsEqual([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) else { return nil }
        func u64(_ o: Int) -> UInt64 { (0..<8).reduce(UInt64(0)) { $0 | UInt64(b[o + $1]) << (8 * UInt64($1)) } }
        let (s1, o1) = u64(12).addingReportingOverflow(u64(20))
        let (s2, o2) = s1.addingReportingOverflow(32)
        return o1 || o2 ? nil : s2
    }

    private static func readVInt(_ b: [UInt8], _ p: inout Int) -> UInt64? {
        var v: UInt64 = 0
        var shift: UInt64 = 0
        while p < b.count, shift < 64 {
            let byte = b[p]; p += 1
            v |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return v }
            shift += 7
        }
        return nil
    }

    // MARK: - 실제 파일

    enum Resolution {
        /// 분할이 아니다(한 파일로 연다).
        case single
        /// 순서대로 정렬된 조각들(첫 조각부터).
        case parts([URL])
        case failure(MultipartError)
    }

    /// `url`이 분할 압축이면 조각 목록을 만든다. 폴더를 못 읽으면(샌드박스) 폴더 접근이 필요하다고 알린다.
    static func resolve(_ url: URL) -> Resolution {
        let name = url.lastPathComponent
        guard let part = parse(name), !isIndependentRAR(url, part) else { return .single }
        let folder = url.deletingLastPathComponent()
        let fm = FileManager.default

        // 흔한 한 파일 압축(.rar, .zip)은 증거가 있을 때만 분할로 본다(매번 폴더를 읽지 않게).
        if part.style == .rarOld, part.number == 0 {
            guard let info = rarInfo(head: readHead(url)), info.isVolume else { return .single }
        }
        if part.style == .zipSpanned, part.number == Int.max {
            guard fm.fileExists(atPath: folder.appendingPathComponent(part.name(for: 1)).path) else { return .single }
        }

        guard let children = try? fm.contentsOfDirectory(atPath: folder.path) else {
            // 형제 파일을 못 본다. 한 파일로 완결된 경우는 그대로 열고, 아니면 폴더 권한을 청한다.
            if part.style == .numbered, part.number == 1, let total = sevenZipTotalSize(head: readHead(url)),
               fileSize(url) >= total { return .single }
            return .failure(.needsFolderAccess(folder: folder, part: part.name(for: part.style == .rarOld ? 0 : 1)))
        }
        let names = children.filter { !$0.hasPrefix(".") }
        guard let group = groups(names + [name]).first(where: { $0.parts.contains { $0.part.key == part.key } }) else { return .single }
        let ordered: [String]
        switch group.orderedNames() {
        case .success(let n): ordered = n
        case .failure(let e): return .failure(e)
        }
        let urls = ordered.map { folder.appendingPathComponent($0) }
        // 마지막 조각이 빠졌는지: RAR는 끝 블록의 "다음 조각 있음", 7z는 서명 헤더의 전체 크기.
        let template = group.parts[0].part
        let lastNumber = group.parts.last!.part.number
        if group.style == .rarOld || group.style == .rarPart, let last = urls.last,
           rarHasMoreVolumes(tail: readTail(last)) == true {
            return .failure(.missingPart(template.name(for: lastNumber + 1)))
        }
        if group.style == .numbered, let total = sevenZipTotalSize(head: readHead(urls[0])) {
            let sum = urls.reduce(UInt64(0)) { $0 + fileSize($1) }
            if sum < total { return .failure(.missingPart(template.name(for: lastNumber + 1))) }
        }
        if !group.isMultipart || urls.count == 1 {
            // part1 하나뿐이고 뒤가 없다고 확인됐으면 그냥 한 파일이다.
            return .single
        }
        return .parts(urls)
    }

    /// 폴더 목록에서 `url`이 대표가 아닌 조각이면 대표 조각의 URL. 폴더를 못 읽으면 nil.
    static func representativeURL(for url: URL) -> URL? {
        guard isPartName(url.lastPathComponent), let part = parse(url.lastPathComponent), !isIndependentRAR(url, part) else { return nil }
        let folder = url.deletingLastPathComponent()
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              let rep = representative(of: url.lastPathComponent, in: children.filter { !$0.hasPrefix(".") }) else { return nil }
        return folder.appendingPathComponent(rep)
    }

    /// 폴더 안의 숨길 조각 이름(실제 파일 헤더로 partN 묶음을 확인한다).
    static func hiddenNames(in children: [URL]) -> Set<String> {
        let names = children.map(\.lastPathComponent)
        guard names.contains(where: isPartName) else { return [] }   // 조각 이름이 하나도 없으면 묶을 것도 없다
        let byName = Dictionary(children.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { a, _ in a })
        return hiddenNames(in: names) { first in
            guard let url = byName[first], let info = rarInfo(head: readHead(url)) else { return true }
            return info.isVolume || info.headersEncrypted   // RAR5 헤더 암호는 분할 여부를 못 읽는다: 이름을 믿는다
        }
    }

    /// `책.part2.rar`처럼 조각 이름이지만 헤더상 분할이 아닌 독립 RAR(권 이름에 part를 붙인 경우).
    /// RAR5 헤더 암호면 분할 표시까지 암호라 모른다(이름을 믿는다).
    private static func isIndependentRAR(_ url: URL, _ part: Part) -> Bool {
        guard part.style == .rarPart, let info = rarInfo(head: readHead(url)) else { return false }
        return !info.isVolume && !info.headersEncrypted
    }

    private static func readHead(_ url: URL) -> Data {
        guard let h = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? h.close() }
        return (try? h.read(upToCount: 256)) ?? Data()
    }

    private static func readTail(_ url: URL) -> Data {
        guard let h = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? h.close() }
        let size = fileSize(url)
        try? h.seek(toOffset: size > 64 ? size - 64 : 0)
        return (try? h.readToEnd()) ?? Data()
    }

    private static func fileSize(_ url: URL) -> UInt64 {
        UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}

enum MultipartError: Error, LocalizedError, Equatable {
    /// 묶음의 조각이 폴더에 없다.
    case missingPart(String)
    /// 조각을 찾으려면 폴더 권한이 필요하다(샌드박스에서 파일 하나만 열었을 때).
    case needsFolderAccess(folder: URL, part: String)

    var errorDescription: String? {
        switch self {
        case .missingPart(let name):
            return String(localized: "This split archive is incomplete. The part “\(name)” is missing.")
        case .needsFolderAccess(_, let name):
            return String(localized: "This is part of a split archive. Allow access to its folder to read the other parts (starting with “\(name)”).")
        }
    }
}
