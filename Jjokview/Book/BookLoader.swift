import Foundation

/// 열린 위치에서 만든 시리즈(권 목록)와 현재 권.
struct Shelf {
    var volumes: [VolumeRef]
    var index: Int
    /// 부모 폴더를 읽을 권한이 없어 형제 권을 못 찾았는지(샌드박스). 폴더 접근 허용을 제안할 때 쓴다.
    var needsFolderAccess: URL?

    var current: VolumeRef { volumes[index] }
    var next: VolumeRef? { index + 1 < volumes.count ? volumes[index + 1] : nil }
    var previous: VolumeRef? { index > 0 ? volumes[index - 1] : nil }
}

enum BookLoaderError: Error, LocalizedError {
    case noImages
    case unsupported

    var errorDescription: String? {
        switch self {
        case .noImages: return String(localized: "No images were found.")
        case .unsupported: return String(localized: "This file type is not supported.")
        }
    }
}

/// 바깥 아카이브를 한 번만 열어 두고 권 사이를 오갈 때 재사용한다.
final class ArchiveCache {
    private var zips: [URL: ZipArchive] = [:]
    private var others: [URL: LibArchiveReader] = [:]
    private var rars: [URL: UnrarReader] = [:]
    private var fingerprints: [URL: String] = [:]
    private var pdfs: [URL: PDFSource] = [:]
    private let lock = NSLock()

    func pdf(_ url: URL, key: String) throws -> PDFSource {
        lock.lock(); defer { lock.unlock() }
        if let p = pdfs[url] { return p }
        let p = try PDFSource(url: url, key: key)
        pdfs[url] = p
        return p
    }

    func zip(_ url: URL) throws -> ZipArchive {
        lock.lock(); defer { lock.unlock() }
        if let z = zips[url] { return z }
        let z = try ZipArchive(url: url)
        zips[url] = z
        return z
    }

    func fingerprint(_ url: URL) throws -> String {
        lock.lock()
        if let f = fingerprints[url] { lock.unlock(); return f }
        lock.unlock()
        let f = Hashing.fingerprint(of: try FileByteSource(url: url))
        lock.lock(); fingerprints[url] = f; lock.unlock()
        return f
    }

    /// 지금 보는 파일 말고는 놓는다(fd와 RAR/7z 해제 스레드가 쌓이지 않게).
    func keepOnly(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        zips = zips.filter { $0.key == url }
        pdfs = pdfs.filter { $0.key == url }
        for (u, r) in others where u != url { r.cancel() }
        others = others.filter { $0.key == url }
        for (u, r) in rars where u != url { r.cancel() }
        rars = rars.filter { $0.key == url }
    }

    /// - Parameter parts: 분할 압축의 조각들(첫 조각부터). `url`은 대표 조각.
    func other(_ url: URL, parts: [URL]? = nil, key: String) throws -> LibArchiveReader {
        lock.lock(); defer { lock.unlock() }
        if let r = others[url] { return r }
        let r = try LibArchiveReader(url: url, parts: parts, cacheKey: key)
        others[url] = r
        return r
    }

    /// 암호 ZIP을 libarchive로 연다. 입력한 암호 → 이번 실행에서 맞았던 암호 순서로 시도한다.
    /// 맞는 암호가 없으면 `ArchivePasswordError`(입력 요청 / 틀림)를 던진다.
    func encryptedZip(_ url: URL, key: String, passwordKey: String) throws -> LibArchiveReader {
        lock.lock(); defer { lock.unlock() }
        if let r = others[url] { return r }
        let passwords = ArchivePasswords.shared
        let (entered, remembered) = passwords.candidates(for: passwordKey)
        for pw in [entered].compactMap({ $0 }) + remembered {
            for bytes in ArchivePasswords.zipEncodings(of: pw) {
                do {
                    let r = try LibArchiveReader(url: url, cacheKey: key, passphrase: bytes)
                    passwords.confirm(pw, for: passwordKey)
                    others[url] = r
                    return r
                } catch LibArchiveReader.ReaderError.wrongPassword {
                    continue
                }
            }
        }
        let file = url.lastPathComponent
        if entered != nil {
            passwords.forgetEntered(for: passwordKey)
            throw ArchivePasswordError.incorrect(file: file, key: passwordKey)
        }
        throw ArchivePasswordError.required(file: file, key: passwordKey)
    }

    /// 암호 RAR를 unrar로 연다. 암호 ZIP과 같은 순서(입력한 암호 → 이번 실행에서 맞았던 암호)로 시도한다.
    func encryptedRAR(_ url: URL, parts: [URL]?, passwordKey: String) throws -> UnrarReader {
        lock.lock(); defer { lock.unlock() }
        if let r = rars[url] { return r }
        let passwords = ArchivePasswords.shared
        let (entered, remembered) = passwords.candidates(for: passwordKey)
        for pw in [entered].compactMap({ $0 }) + remembered {
            do {
                let r = try UnrarReader(url: url, parts: parts, password: pw)
                passwords.confirm(pw, for: passwordKey)
                rars[url] = r
                return r
            } catch UnrarReader.ReaderError.wrongPassword {
                continue
            } catch UnrarReader.ReaderError.passwordRequired {
                continue   // 빈 암호
            }
        }
        let file = url.lastPathComponent
        if entered != nil {
            passwords.forgetEntered(for: passwordKey)
            throw ArchivePasswordError.incorrect(file: file, key: passwordKey)
        }
        throw ArchivePasswordError.required(file: file, key: passwordKey)
    }
}

/// 암호 ZIP의 엔트리를 libarchive 쪽 엔트리 번호와 짝지은 것. 목록·이름은 우리 ZIP 파서(인코딩 판정 포함)를 그대로 쓰고,
/// 데이터만 libarchive가 암호를 풀어 준다. 짝은 이름 원본 바이트(또는 UTF-8 이름)로 맞춘다.
struct ZipDecryptor {
    let reader: LibArchiveReader
    private var map: [Int: Int] = [:]

    init(reader: LibArchiveReader, zip: ZipArchive) {
        self.reader = reader
        var queues: [Data: [Int]] = [:]
        for e in reader.entries {
            var keys: [Data] = []
            if !e.rawName.isEmpty { keys.append(e.rawName) }
            if let u = e.utf8Name { keys.append(Data(u.utf8)) }
            for k in Set(keys) { queues[k, default: []].append(e.index) }
        }
        var used = Set<Int>()
        for (j, e) in zip.entries.enumerated() where !e.isDirectory {
            var keys = [e.rawName]
            if let u = e.unicodeName { keys.append(Data(u.utf8)) }
            for k in keys {
                guard let q = queues[k], let hit = q.first(where: { !used.contains($0) }) else { continue }
                used.insert(hit)
                map[j] = hit
                break
            }
        }
    }

    /// ZIP 엔트리 번호(z.entries의 위치) → libarchive 엔트리 번호.
    func libIndex(ofZipEntry j: Int) -> Int? { map[j] }
}

enum BookLoader {
    /// 확장자가 zip/cbz여도 내용이 RAR·7z·TAR면 libarchive로 연다(이름만 .cbz인 파일이 흔하다).
    /// 반대(.cbr인데 zip)는 지금처럼 libarchive로 연다. 경로를 바꾸면 책 ID(r:/z:)가 바뀌어 북마크·위치를 잃는다.
    static func isZip(_ url: URL) -> Bool {
        guard ImageFiles.zipExtensions.contains(url.pathExtension.lowercased()) else { return false }
        return !looksLikeOtherArchive(url)
    }

    static func looksLikeOtherArchive(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 262), d.count >= 6 else { return false }
        let b = [UInt8](d)
        if b.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return true }          // Rar!
        if b.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return true }          // 7z
        if b.count >= 262, Array(b[257..<262]) == Array("ustar".utf8) { return true }   // tar
        return false
    }

    // MARK: - 시리즈 구성

    /// 시리즈에서 이 권과 같은 파일인 다른 권(크기와 앞뒤 64KB 지문이 같음). 17권을 18권 이름으로 받은 경우 등.
    /// 책 ID가 내용 지문이라 이런 두 권은 읽던 위치·북마크를 함께 쓴다. 크기가 같은 파일만 지문을 잰다.
    static func sameFileVolumes(as volume: VolumeRef, in shelf: Shelf, cache: ArchiveCache) -> [VolumeRef] {
        guard case .archive(let url) = volume, shelf.volumes.count > 1 else { return [] }
        func size(_ u: URL) -> Int? { try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize }
        guard let mine = size(url), let fp = try? cache.fingerprint(url) else { return [] }
        return shelf.volumes.filter { v in
            guard case .archive(let other) = v, v != volume, size(other) == mine else { return false }
            return (try? cache.fingerprint(other)) == fp
        }
    }

    /// 사용자가 연 위치에서 시리즈와 시작 권을 정한다.
    static func shelf(for url: URL, cache: ArchiveCache, preferred: (([VolumeRef]) -> Int?)? = nil) throws -> Shelf {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        // 분할 압축의 뒤 조각(part2, .r03, .002)을 열었으면 묶음의 첫 조각으로 연다.
        var url = url
        if !isDir.boolValue, let rep = MultipartArchive.representativeURL(for: url) { url = rep }

        if isDir.boolValue {
            let children = try listFolder(url)
            if children.contains(where: { ImageFiles.isImage($0.lastPathComponent) }) {
                return siblingShelf(for: .folder(url), in: url.deletingLastPathComponent())
            }
            // 이미지 없이 권(폴더·압축)만 있으면 시리즈 폴더로 본다(웹툰 회차 폴더, 권 zip 모음).
            let volumes = volumeRefs(children).sorted(by: VolumeRef.naturalOrder)
            guard !volumes.isEmpty else { throw BookLoaderError.noImages }
            return Shelf(volumes: volumes, index: preferred?(volumes) ?? 0)
        }

        let ext = url.pathExtension.lowercased()
        guard ImageFiles.archiveExtensions.contains(ext) || MultipartArchive.isPartName(url.lastPathComponent) else {
            if ImageFiles.isImage(url.lastPathComponent) {
                return siblingShelf(for: .folder(url.deletingLastPathComponent()), in: url.deletingLastPathComponent().deletingLastPathComponent())
            }
            throw BookLoaderError.unsupported
        }

        // 분할 ZIP(.z01 + .zip, .zip.001)은 우리 파서로 못 읽는다. libarchive가 한 권으로 연다.
        if isZip(url), case .single = MultipartArchive.resolve(url) {
            let z = try cache.zip(url)
            let enc = FilenameDecoder.detect(z.entries.map(rawName))
            let names = z.entries.map { FilenameDecoder.decode(rawName($0), using: enc) }
            // 바깥 zip 안에 권 zip이 들어 있으면(사용자 샘플 대부분) 그 권들이 시리즈다.
            let nested = names.filter { ImageFiles.isArchive($0) && ImageFiles.zipExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
            if !nested.isEmpty {
                let volumes = nested.sorted(by: NaturalSort.less).map { VolumeRef.nested(outer: url, path: $0) }
                return Shelf(volumes: volumes, index: preferred?(volumes) ?? 0)
            }
            let folders = imageFolders(names)
            if folders.count > 1 {
                let volumes = folders.map { VolumeRef.archiveFolder(outer: url, prefix: $0) }
                return Shelf(volumes: volumes, index: preferred?(volumes) ?? 0)
            }
        }
        return siblingShelf(for: .archive(url), in: url.deletingLastPathComponent())
    }

    /// 이미지가 들어 있는 폴더들(자연 정렬). 폴더가 둘 이상이면 폴더마다 한 권으로 나눈다.
    private static func imageFolders(_ names: [String]) -> [String] {
        let dirs = Set(names.filter(ImageFiles.isImage).map { ($0 as NSString).deletingLastPathComponent })
        return dirs.sorted(by: NaturalSort.less)
    }

    private static func siblingShelf(for volume: VolumeRef, in parent: URL) -> Shelf {
        guard let children = try? listFolder(parent) else {
            return Shelf(volumes: [volume], index: 0, needsFolderAccess: parent)
        }
        var volumes = volumeRefs(children).sorted(by: VolumeRef.naturalOrder)
        if !volumes.contains(volume) { volumes.append(volume) }
        return Shelf(volumes: volumes, index: volumes.firstIndex(of: volume) ?? 0)
    }

    private static func listFolder(_ url: URL) throws -> [URL] {
        // 크기는 같은 파일 권 찾기(`sameFileVolumes`)가 쓴다. 미리 읽어 두면 권마다 따로 stat하지 않는다.
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                                    options: [.skipsHiddenFiles])
    }

    /// 폴더 안의 권들. 분할 압축은 첫 조각 하나만 권으로 센다(`]`로 part2에 들어가지 않게).
    private static func volumeRefs(_ children: [URL]) -> [VolumeRef] {
        let hidden = MultipartArchive.hiddenNames(in: children)
        return children.filter { !hidden.contains($0.lastPathComponent) }.compactMap(volumeRef(for:))
    }

    private static func volumeRef(for url: URL) -> VolumeRef? {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if isDir { return .folder(url) }
        return ImageFiles.isArchive(url.lastPathComponent) ? .archive(url) : nil
    }

    static func rawName(_ e: ZipArchive.Entry) -> FilenameDecoder.RawName {
        FilenameDecoder.RawName(bytes: e.rawName, utf8Flag: e.utf8Flag, unicodeName: e.unicodeName)
    }

    // MARK: - 권 읽기

    static func load(_ volume: VolumeRef, cache: ArchiveCache, encoding override: NameEncoding = .automatic) throws -> Book {
        switch volume {
        case .folder(let url):
            let files = try listFolder(url).filter { ImageFiles.isImage($0.lastPathComponent) }
            let named = files.map { ($0, $0.lastPathComponent.precomposedStringWithCanonicalMapping) }
                .sorted { NaturalSort.less($0.1, $1.1) }
            guard !named.isEmpty else { throw BookLoaderError.noImages }
            // 폴더 지문: 정렬된 (이름, 크기) 목록. 폴더를 옮기거나 이름을 바꿔도 같다.
            var sig = Data()
            for (u, n) in named {
                sig.append(Data(n.utf8))
                sig.append(Data(String((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0).utf8))
            }
            let pages = named.map { Page(id: $0.1, name: $0.1, ref: .file($0.0)) }
            return Book(volume: volume, title: volume.title, fingerprint: "d:" + Hashing.hex(sig),
                        seriesKey: "s:" + url.deletingLastPathComponent().path.precomposedStringWithCanonicalMapping,
                        pages: pages, detectedEncoding: .utf8, usedEncoding: .utf8, recovered: false, hasAmbiguousNames: false)

        case .archive(let url):
            let fp = try cache.fingerprint(url)
            let series = "s:" + url.deletingLastPathComponent().path.precomposedStringWithCanonicalMapping
            if ImageFiles.isPDF(url) {
                let source = try cache.pdf(url, key: "p:" + fp)
                // 쪽 ID = 쪽 번호. PDF는 쪽 순서가 파일 안에 고정돼 있다.
                let pages = (0..<source.pageCount).map { Page(id: "pdf\($0 + 1)", name: String($0 + 1), ref: .pdf(source, $0)) }
                return Book(volume: volume, title: volume.title, fingerprint: "p:" + fp, seriesKey: series, pages: pages,
                            detectedEncoding: .utf8, usedEncoding: .utf8, recovered: false, hasAmbiguousNames: false)
            }
            var parts: [URL]?
            switch MultipartArchive.resolve(url) {
            case .single: break
            case .parts(let p): parts = p
            case .failure(let e): throw e
            }
            if parts == nil, isZip(url) {
                let z = try cache.zip(url)
                return try zipBook(z, volume: volume, fingerprint: "z:" + fp, seriesKey: series, prefix: nil, override: override,
                                   decryptor: decryptor(for: z, url: url, fingerprint: "z:" + fp, cache: cache))
            }
            // 암호 RAR는 libarchive가 못 푼다(RAR5 파일 암호는 암호인 줄도 모르고 목록을 낸다). 헤더만 훑어 보고 unrar로 보낸다.
            if UnrarReader.isEncryptedRAR(parts ?? [url]) {
                return try unrarBook(url, parts: parts, volume: volume, fingerprint: "r:" + fp, seriesKey: series, cache: cache, override: override)
            }
            return try libarchiveBook(url, parts: parts, volume: volume, fingerprint: "r:" + fp, seriesKey: series, cache: cache, override: override)

        case .nested(let outerURL, let path):
            let outer = try cache.zip(outerURL)
            let enc = FilenameDecoder.detect(outer.entries.map(rawName))
            guard let j = outer.entries.firstIndex(where: { FilenameDecoder.decode(rawName($0), using: enc) == path }) else {
                throw BookLoaderError.noImages
            }
            let entry = outer.entries[j]
            let source: ByteSource
            if entry.isEncrypted {
                // 암호 걸린 바깥 zip: 권 zip 하나를 libarchive로 풀어 메모리에서 연다.
                let outerKey = "z:" + (try cache.fingerprint(outerURL))
                guard let d = try decryptor(for: outer, url: outerURL, fingerprint: outerKey, cache: cache, force: true),
                      let li = d.libIndex(ofZipEntry: j) else { throw ZipArchive.ZipError.encrypted }
                source = DataByteSource(data: try d.reader.data(at: li))
            } else {
                // 바깥이 무압축(STORED)이면 풀지 않고 그 구간을 바로 zip으로 연다(실측 약 1.5ms).
                source = try outer.storedSlice(of: entry) ?? DataByteSource(data: outer.data(of: entry))
            }
            let inner = try ZipArchive(source: source)
            let fp = try cache.fingerprint(outerURL) + "/" + Hashing.hex(entry.rawName, length: 16)
            return try zipBook(inner, volume: volume, fingerprint: "n:" + fp, seriesKey: "o:" + (try cache.fingerprint(outerURL)),
                               prefix: nil, override: override, encryptedSource: entry.isEncrypted)

        case .archiveFolder(let outerURL, let prefix):
            let fp = try cache.fingerprint(outerURL)
            let z = try cache.zip(outerURL)
            return try zipBook(z, volume: volume, fingerprint: "f:" + fp + "#" + prefix,
                               seriesKey: "o:" + fp, prefix: prefix, override: override,
                               decryptor: decryptor(for: z, url: outerURL, fingerprint: "z:" + fp, cache: cache))
        }
    }

    /// 암호 걸린 이미지 엔트리가 있으면 libarchive로 풀 준비를 한다(암호가 없거나 틀리면 ArchivePasswordError). 없으면 nil.
    /// - Parameter force: 이미지가 아니라 권 zip이 암호인 묶음(`.nested`). 그림이 하나도 없는 암호 묶음은 0.2.2까지
    ///   이 조건에 안 걸려 암호를 묻지도 않고 열리지 않았다.
    private static func decryptor(for z: ZipArchive, url: URL, fingerprint: String, cache: ArchiveCache,
                                  force: Bool = false) throws -> ZipDecryptor? {
        // 그림 쪽이 암호일 때만 암호를 묻는다. 그림은 그대로이고 메모(txt) 하나만 암호인 CBZ는 0.2.0처럼 그냥 연다.
        let enc = FilenameDecoder.detect(z.entries.map(rawName))
        guard force || z.entries.contains(where: {
            $0.isEncrypted && !$0.isDirectory && ImageFiles.isImage(FilenameDecoder.decode(rawName($0), using: enc))
        }) else { return nil }
        let reader = try cache.encryptedZip(url, key: fingerprint.replacingOccurrences(of: ":", with: "_"), passwordKey: fingerprint)
        return ZipDecryptor(reader: reader, zip: z)
    }

    private static func zipBook(_ z: ZipArchive, volume: VolumeRef, fingerprint: String, seriesKey: String,
                                prefix: String?, override: NameEncoding, decryptor: ZipDecryptor? = nil,
                                encryptedSource: Bool = false) throws -> Book {
        let raws = z.entries.map(rawName)
        let detected = FilenameDecoder.detect(raws)
        let enc = override == .automatic ? detected : override
        var pages: [Page] = []
        for (j, (e, raw)) in zip(z.entries, raws).enumerated() where !e.isDirectory {
            let name = FilenameDecoder.decode(raw, using: enc)
            guard ImageFiles.isImage(name) else { continue }
            // 권 폴더(prefix)는 시리즈를 만들 때 자동 판정 인코딩으로 정했다. 사용자가 인코딩을 바꿔도
            // 같은 기준으로 걸러야 권이 사라지지 않는다(바꾼 인코딩은 쪽 이름 표시에만 쓴다).
            if let prefix {
                let autoName = enc == detected ? name : FilenameDecoder.decode(raw, using: detected)
                if (autoName as NSString).deletingLastPathComponent != prefix { continue }
            }
            var ref = Page.Ref.zip(z, e)
            if e.isEncrypted {
                // 압축 안의 압축(권 zip)이 암호면 풀 방법이 없다(libarchive는 파일로만 연다).
                guard let decryptor else { throw ArchivePasswordError.nestedUnsupported(file: volume.displayName) }
                if let li = decryptor.libIndex(ofZipEntry: j) { ref = .libarchive(decryptor.reader, li) }
            }
            pages.append(Page(id: Hashing.hex(e.rawName, length: 16), name: name, ref: ref))
        }
        pages.sort { NaturalSort.less($0.name, $1.name) }
        guard !pages.isEmpty else { throw BookLoaderError.noImages }
        let ambiguous = raws.contains { !$0.utf8Flag && $0.unicodeName == nil && !FilenameDecoder.isASCII($0.bytes) }
        return Book(volume: volume, title: volume.title, fingerprint: fingerprint, seriesKey: seriesKey,
                    pages: pages, detectedEncoding: detected, usedEncoding: enc, recovered: z.recovered, hasAmbiguousNames: ambiguous,
                    encryptedSource: encryptedSource)
    }

    private static func libarchiveBook(_ url: URL, parts: [URL]? = nil, volume: VolumeRef, fingerprint: String, seriesKey: String,
                                       cache: ArchiveCache, override: NameEncoding) throws -> Book {
        let reader = try cache.other(url, parts: parts, key: fingerprint.replacingOccurrences(of: ":", with: "_"))
        // RAR5·7z는 이름이 유니코드로 저장된다. 오래된 RAR만 코드페이지라 원본 바이트로 판정한다.
        let raws = reader.entries.map { e in
            FilenameDecoder.RawName(bytes: e.rawName, utf8Flag: false, unicodeName: e.utf8Name)
        }
        let detected = FilenameDecoder.detect(raws)
        let enc = override == .automatic ? detected : override
        var pages: [Page] = []
        for (e, raw) in zip(reader.entries, raws) {
            let name = override == .automatic ? FilenameDecoder.decode(raw, using: enc)
                : FilenameDecoder.decode(FilenameDecoder.RawName(bytes: raw.bytes, utf8Flag: false, unicodeName: nil), using: enc)
            guard ImageFiles.isImage(name) else { continue }
            pages.append(Page(id: Hashing.hex(e.rawName, length: 16), name: name, ref: .libarchive(reader, e.index)))
        }
        pages.sort { NaturalSort.less($0.name, $1.name) }
        guard !pages.isEmpty else { throw BookLoaderError.noImages }
        // 표시 순서가 아니라 물리 순서로 풀되, 필요한 이미지만 푼다.
        reader.startExtraction(indices: Set(pages.compactMap { if case .libarchive(_, let i) = $0.ref { return i } else { return nil } }))
        return Book(volume: volume, title: volume.title, fingerprint: fingerprint, seriesKey: seriesKey,
                    pages: pages, detectedEncoding: detected, usedEncoding: enc, recovered: false, hasAmbiguousNames: false)
    }
}
