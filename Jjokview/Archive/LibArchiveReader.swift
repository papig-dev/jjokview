import CLibArchive
import Foundation

/// RAR4/RAR5/7z 등 ZIP이 아닌 형식. libarchive는 순차 스트림 API라 임의 접근이 안 되고,
/// solid 압축은 뒤쪽 페이지를 보려면 앞을 모두 풀어야 한다(실측: 300MB solid 7z 마지막 장 약 12초).
/// 그래서 목록은 헤더만 훑어 즉시 만들고, 페이지 데이터는 백그라운드 스레드 하나가 물리 순서대로
/// 한 번 풀어 디스크 캐시에 쌓는다. 페이지 요청은 해당 파일이 생길 때까지 기다린다.
/// 분할 압축은 조각 파일 목록(`parts`)을 libarchive에 그대로 넘긴다.
/// 암호 ZIP(`passphrase`)은 풀린 내용을 디스크에 남기지 않도록 메모리로만 푼다. 열어 둔 핸들(`ForwardCursors`)로
/// 앞으로 이어 읽고(쪽마다 새로 열면 쪽당 13ms, 200쪽 남짓 크기 재기 2.6초였다), 최근 쪽 몇 개는 메모리에 둔다.
final class LibArchiveReader {
    struct Entry {
        var index: Int          // 아카이브 안의 물리 순서
        var rawName: Data
        var utf8Name: String?
        var size: Int64
        var isEncrypted: Bool
    }

    enum ReaderError: Error, LocalizedError {
        case open(String)
        case missing
        /// 암호가 틀렸다(BookLoader가 ArchivePasswordError로 바꿔 알린다).
        case wrongPassword

        var errorDescription: String? {
            switch self {
            case .open(let s): return String(localized: "Could not open the archive (\(s)).")
            case .missing: return String(localized: "The page could not be extracted.")
            case .wrongPassword: return String(localized: "The password is incorrect.")
            }
        }
    }

    let url: URL
    /// 실제로 읽는 파일들(분할 압축이면 조각 순서대로, 아니면 `url` 하나).
    let parts: [URL]
    /// 암호 바이트(끝에 0 없음). ZIP 암호는 문자열이 아니라 바이트라, 같은 한글 암호도 UTF-8과 CP949가 다르다.
    private let passphrase: Data?
    private var randomAccess: Bool { passphrase != nil }
    /// 암호로 푸는 읽기인지(풀린 내용을 디스크에 남기지 않는 판단용).
    var isEncrypted: Bool { passphrase != nil }
    private(set) var entries: [Entry] = []
    private let cacheDir: URL
    private let state = State()
    private var started = false
    /// 암호 ZIP: 앞으로만 읽는 열린 핸들과 최근에 푼 쪽(메모리, `recentBudget`까지).
    private var cursors: ForwardCursors<OpaquePointer>?
    private let recentLock = NSLock()
    private var recent: [(Int, Data)] = []
    private var recentBytes = 0
    static let recentBudget = 64 << 20

    /// 해제 스레드와 공유하는 상태. 스레드가 reader 자체를 붙잡지 않아서, 권을 넘기면
    /// reader가 사라지며 cancel()이 불리고 스레드가 멈춘다.
    private final class State {
        let condition = NSCondition()
        var extracted = Set<Int>()
        var finished = false
        var failure: Error?
        var cancelled = false
    }

    /// - Parameters:
    ///   - parts: 분할 압축의 조각들(첫 조각부터). nil이면 `url` 하나.
    ///   - passphrase: 암호 ZIP. 주면 첫 암호 엔트리를 끝까지 풀어 암호를 확인한다(틀리면 `wrongPassword`).
    init(url: URL, parts: [URL]? = nil, cacheKey: String, passphrase: Data? = nil) throws {
        self.url = url
        self.parts = parts ?? [url]
        self.passphrase = passphrase
        cacheDir = Self.cacheRoot.appendingPathComponent(cacheKey, isDirectory: true)
        if let passphrase {
            let volumes = self.parts
            cursors = ForwardCursors(open: { try Self.open(volumes, passphrase: passphrase) }, close: { archive_read_free($0) })
        }
        do {
            entries = try Self.list(self.parts)
        } catch ReaderError.open(let message) where message.lowercased().contains("encrypt") {
            // 7z 헤더 암호화, RAR 헤더 암호화 등: 목록부터 못 읽는다.
            throw ArchivePasswordError.unsupported(file: url.lastPathComponent)
        }
        let encryptedEntries = entries.filter(\.isEncrypted)
        if !encryptedEntries.isEmpty {
            guard passphrase != nil else { throw ArchivePasswordError.unsupported(file: url.lastPathComponent) }
            // ZipCrypto는 암호 확인 바이트가 1바이트라 틀린 암호도 1/256로 통과한다. CRC까지 보려고 끝까지 푼다.
            // 크기 0인 엔트리는 CRC가 늘 맞으니 피하고, 그림 중 가장 작은 것을 고른다.
            let sized = encryptedEntries.filter { $0.size != 0 }
            let images = sized.filter { ImageFiles.isImage($0.utf8Name ?? String(decoding: $0.rawName, as: UTF8.self)) }
            let probe = (images.isEmpty ? sized : images).min { $0.size < $1.size } ?? encryptedEntries[0]
            do { _ = try Self.readEntry(self.parts, passphrase: passphrase, index: probe.index) }
            catch ReaderError.open(let message) where message.lowercased().contains("unsupported") {
                // 지원하지 않는 압축 방식(Deflate64, PKWARE 강한 암호화 등)은 암호 문제가 아니다. 다시 물으면 끝없이 묻는다.
                throw ReaderError.open(message)
            }
            catch { throw ReaderError.wrongPassword }
        }
    }

    deinit { cancel() }

    /// 해제를 멈춘다. 기다리던 쪽 요청은 오류로 끝난다.
    func cancel() {
        cursors?.closeAll()
        recentLock.lock(); recent = []; recentBytes = 0; recentLock.unlock()
        state.condition.lock(); state.cancelled = true; state.condition.broadcast(); state.condition.unlock()
    }

    static var cacheRoot: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("extracted", isDirectory: true)
    }

    private static func errorString(_ a: OpaquePointer) -> String {
        archive_error_string(a).map { String(cString: $0) } ?? "unknown error"
    }

    /// 아카이브를 연다. 조각이 여럿이면 libarchive가 순서대로 이어 읽는다. 돌려받은 포인터는 archive_read_free로 놓을 것.
    private static func open(_ parts: [URL], passphrase: Data?) throws -> OpaquePointer {
        guard let a = archive_read_new() else { throw ReaderError.open("alloc") }
        archive_read_support_filter_all(a)
        archive_read_support_format_all(a)
        if let passphrase {
            var bytes = [CChar](passphrase.map { CChar(bitPattern: $0) })
            bytes.append(0)
            archive_read_add_passphrase(a, bytes)
        }
        let r: Int32
        if parts.count == 1 {
            r = archive_read_open_filename(a, parts[0].path, 1 << 16)
        } else {
            // libarchive가 이름을 복사해 두므로 열고 나서 놓아도 된다.
            let names = parts.map { strdup($0.path) }
            defer { names.forEach { free($0) } }
            var list: [UnsafePointer<CChar>?] = names.map { UnsafePointer($0) } + [nil]
            r = list.withUnsafeMutableBufferPointer { archive_read_open_filenames(a, $0.baseAddress, 1 << 16) }
        }
        guard r == ARCHIVE_OK else {
            let message = errorString(a)
            archive_read_free(a)
            throw ReaderError.open(message)
        }
        return a
    }

    private static func list(_ parts: [URL]) throws -> [Entry] {
        let a = try open(parts, passphrase: nil)
        defer { archive_read_free(a) }
        var result: [Entry] = []
        var entry: OpaquePointer?
        var i = 0
        while true {
            let r = archive_read_next_header(a, &entry)
            if r == ARCHIVE_EOF { break }
            guard r == ARCHIVE_OK || r == ARCHIVE_WARN, let e = entry else {
                if result.isEmpty { throw ReaderError.open(errorString(a)) }
                break   // 손상: 읽힌 데까지만 쓴다
            }
            if archive_entry_filetype(e) & mode_t(AE_IFMT) == mode_t(AE_IFREG) {
                let raw = archive_entry_pathname(e).map { Data(bytes: $0, count: strlen($0)) } ?? Data()
                let utf8 = archive_entry_pathname_utf8(e).map { String(cString: $0) }
                result.append(Entry(index: i, rawName: raw, utf8Name: utf8,
                                    size: archive_entry_size_is_set(e) != 0 ? archive_entry_size(e) : -1,
                                    isEncrypted: archive_entry_is_encrypted(e) != 0))
            }
            archive_read_data_skip(a)
            i += 1
        }
        return result
    }

    /// 백그라운드 순차 해제를 시작한다. `indices`는 실제로 필요한 엔트리(이미지)만. 두 번 불러도 한 번만 돈다.
    func startExtraction(indices: Set<Int>) {
        guard !started, !randomAccess else { return }
        started = true
        let fm = FileManager.default
        let dir = cacheDir
        // 이전 실행에서 끝까지 풀어 둔 캐시는, 필요한 파일이 실제로 다 있을 때만 믿는다.
        if fm.fileExists(atPath: dir.appendingPathComponent(".complete").path),
           indices.allSatisfy({ fm.fileExists(atPath: dir.appendingPathComponent(String($0)).path) }) {
            state.condition.lock(); state.extracted = indices; state.finished = true; state.condition.unlock()
            return
        }
        try? fm.removeItem(at: dir.appendingPathComponent(".complete"))
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let state = self.state
        let parts = self.parts
        let thread = Thread { Self.runExtraction(parts: parts, dir: dir, wanted: indices, state: state) }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private static func runExtraction(parts: [URL], dir: URL, wanted: Set<Int>, state: State) {
        func finish(_ error: Error?) {
            state.condition.lock(); state.finished = true; state.failure = error; state.condition.broadcast(); state.condition.unlock()
        }
        let a: OpaquePointer
        do { a = try open(parts, passphrase: nil) } catch { finish(error); return }
        defer { archive_read_free(a) }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        var entry: OpaquePointer?
        var i = 0
        var written = 0
        var allWritten = true
        while written < wanted.count {
            state.condition.lock(); let stop = state.cancelled; state.condition.unlock()
            if stop { finish(nil); return }
            let r = archive_read_next_header(a, &entry)
            if r == ARCHIVE_EOF { break }
            guard r == ARCHIVE_OK || r == ARCHIVE_WARN else {
                finish(ReaderError.open(errorString(a)))
                return
            }
            defer { i += 1 }
            guard wanted.contains(i) else { archive_read_data_skip(a); continue }
            var data = Data()
            while true {
                let n = archive_read_data(a, buffer, 1 << 20)
                if n <= 0 { break }
                data.append(buffer.assumingMemoryBound(to: UInt8.self), count: n)
                if data.count > Int(ZipArchive.maxEntryBytes) { break }
            }
            written += 1
            // 쓰기에 실패하면(디스크 가득 등) 준비됨으로 표시하지 않는다. 그 쪽은 오류로 끝난다.
            guard (try? data.write(to: dir.appendingPathComponent(String(i)), options: .atomic)) != nil else {
                allWritten = false
                continue
            }
            state.condition.lock()
            state.extracted.insert(i)
            state.condition.broadcast()
            state.condition.unlock()
        }
        // 필요한 엔트리를 다 풀면 거기서 멈춘다. 나머지를 끝까지 읽지 않는다.
        if allWritten && written == wanted.count {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(".complete").path, contents: nil)
        }
        finish(nil)
    }

    private func file(for index: Int) -> URL { cacheDir.appendingPathComponent(String(index)) }

    func isReady(_ index: Int) -> Bool {
        if randomAccess { return true }
        state.condition.lock(); defer { state.condition.unlock() }
        return state.extracted.contains(index)
    }

    /// 해당 엔트리가 풀릴 때까지 기다린다. 메인 스레드에서 부르면 안 된다.
    func data(at index: Int) throws -> Data {
        if randomAccess {
            recentLock.lock()
            let hit = recent.first { $0.0 == index }?.1
            recentLock.unlock()
            if let hit { return hit }
            let data = try readWithCursor(index, limit: Int(ZipArchive.maxEntryBytes))
            recentLock.lock()
            if data.count <= Self.recentBudget {
                recent.append((index, data)); recentBytes += data.count
                while recentBytes > Self.recentBudget, !recent.isEmpty { recentBytes -= recent.removeFirst().1.count }
            }
            recentLock.unlock()
            return data
        }
        state.condition.lock()
        while !state.extracted.contains(index) && !state.finished && !state.cancelled {
            state.condition.wait()
        }
        let ready = state.extracted.contains(index)
        let err = state.failure
        state.condition.unlock()
        if ready { return try Data(contentsOf: file(for: index), options: .mappedIfSafe) }
        throw err ?? ReaderError.missing
    }

    /// 크기 재기용 앞부분. 암호 ZIP은 앞 64KB만 풀고(쪽 전체를 풀지 않는다), 나머지는 디스크 캐시에 풀린 쪽만.
    func headerData(at index: Int) -> Data? {
        if randomAccess {
            recentLock.lock()
            let hit = recent.first { $0.0 == index }?.1
            recentLock.unlock()
            if let hit { return hit.prefix(65_536) }
            return try? readWithCursor(index, limit: 65_536)
        }
        return isReady(index) ? try? data(at: index) : nil
    }

    /// 열어 둔 핸들로 엔트리 하나를 앞에서부터 `limit`바이트까지 푼다(덜 읽고 넘어가도 다음 헤더에서 libarchive가 건너뛴다).
    private func readWithCursor(_ index: Int, limit: Int) throws -> Data {
        guard let cursors else { throw ReaderError.missing }
        do {
            return try cursors.read(index) { a, next, target in
                var entry: OpaquePointer?
                while true {
                    let r = archive_read_next_header(a, &entry)
                    if r == ARCHIVE_EOF { throw ReaderError.missing }
                    guard r == ARCHIVE_OK || r == ARCHIVE_WARN else { throw ReaderError.open(Self.errorString(a)) }
                    if next < target { archive_read_data_skip(a); next += 1; continue }
                    next += 1
                    return (try Self.readCurrent(a, limit: limit), true)
                }
            }
        } catch is CancellationError {
            throw ReaderError.missing
        }
    }

    private static func readCurrent(_ a: OpaquePointer, limit: Int) throws -> Data {
        let bufSize = min(1 << 20, max(limit, 1))
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buffer.deallocate() }
        var data = Data()
        while data.count < limit {
            let n = archive_read_data(a, buffer, min(bufSize, limit - data.count))
            if n < 0 { throw ReaderError.open(errorString(a)) }
            if n == 0 { break }
            data.append(buffer.assumingMemoryBound(to: UInt8.self), count: n)
        }
        return data
    }

    /// 엔트리 하나만 푼다(암호 확인용). 앞 엔트리는 건너뛴다. 호출마다 따로 열어서 여러 스레드에서 불러도 된다.
    private static func readEntry(_ parts: [URL], passphrase: Data?, index: Int) throws -> Data {
        let a = try open(parts, passphrase: passphrase)
        defer { archive_read_free(a) }
        var entry: OpaquePointer?
        var i = 0
        while true {
            let r = archive_read_next_header(a, &entry)
            if r == ARCHIVE_EOF { throw ReaderError.missing }
            guard r == ARCHIVE_OK || r == ARCHIVE_WARN else { throw ReaderError.open(errorString(a)) }
            if i < index { archive_read_data_skip(a); i += 1; continue }
            let bufSize = 1 << 20
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
            defer { buffer.deallocate() }
            var data = Data()
            while true {
                let n = archive_read_data(a, buffer, bufSize)
                if n < 0 { throw ReaderError.open(errorString(a)) }
                if n == 0 { break }
                data.append(buffer.assumingMemoryBound(to: UInt8.self), count: n)
                if data.count > Int(ZipArchive.maxEntryBytes) { break }
            }
            return data
        }
    }

    /// 7일 넘게 안 쓴 캐시와 총량 상한(5GB)을 넘는 오래된 캐시를 지운다.
    static func pruneCache(limitBytes: Int64 = 5 << 30) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        var items: [(URL, Date, Int64)] = dirs.map { d in
            let date = (try? d.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let size = (fm.enumerator(at: d, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL] ?? [])
                .reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            return (d, date, size)
        }
        items.sort { $0.1 > $1.1 }
        var total: Int64 = 0
        let weekAgo = Date().addingTimeInterval(-7 * 86400)
        for (url, date, size) in items {
            total += size
            let recentlyUsed = date > Date().addingTimeInterval(-86400)
            if !recentlyUsed && (total > limitBytes || date < weekAgo) { try? fm.removeItem(at: url) }
        }
    }
}
