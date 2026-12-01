import CUnrar
import Foundation

/// 암호 걸린 RAR(RAR4·RAR5, 파일 암호·헤더 암호, 분할 포함). RARLAB unRAR 소스(ThirdParty/unrar, unRAR 라이선스)로 푼다.
/// 시스템 libarchive는 RAR 암호를 못 풀어서, 암호 RAR만 이쪽으로 보낸다(암호 없는 RAR는 지금처럼 libarchive:
/// 책·쪽 ID와 디스크 캐시 동작을 그대로 두려고).
///
/// 풀린 데이터는 디스크에 쓰지 않는다.
/// - 일반 RAR: 열어 둔 핸들(`ForwardCursors`, 2개)로 앞으로 이어 읽으며 그 엔트리만 메모리로 푼다. 쪽마다 새로 열면
///   암호 키를 매번 다시 계산해 쪽당 13–40ms였다(이어 읽으면 0.5ms). 최근 쪽 몇 개는 메모리에 둔다.
/// - solid RAR: 뒤 쪽을 풀려면 앞을 모두 풀어야 해서 쪽마다 열면 O(n²)이다. 백그라운드 스레드 하나가 물리 순서대로
///   한 번 풀어 메모리에 쌓는다(상한 `solidBudget`). 상한을 넘은 쪽은 요청 때 처음부터 다시 풀어 준다(느리지만 맞다).
final class UnrarReader {
    struct Entry {
        var index: Int          // 아카이브 안의 순서(분할 이어짐 헤더는 세지 않는다)
        var rawName: Data       // libarchive의 archive_entry_pathname과 같은 바이트(쪽 ID용, 아래 `libarchiveStyleName`)
        var utf8Name: String?   // 유니코드 이름. 오래된 RAR4 코드페이지 이름이면 nil
        var size: Int64
        var isEncrypted: Bool
    }

    enum ReaderError: Error, LocalizedError {
        case open(Int32)
        case missingVolume
        case wrongPassword
        case passwordRequired
        case missing

        var errorDescription: String? {
            switch self {
            case .open(let code): return String(localized: "Could not open the archive (\(Self.describe(code))).")
            case .missingVolume: return String(localized: "A part of this split archive is missing or could not be read.")
            case .wrongPassword: return String(localized: "The password is incorrect.")
            case .passwordRequired, .missing: return String(localized: "The page could not be extracted.")
            }
        }

        static func describe(_ code: Int32) -> String {
            switch code {
            case JV_RAR_BAD_DATA: return String(localized: "The RAR data is damaged")
            case JV_RAR_BAD_ARCHIVE: return String(localized: "Not a valid RAR archive")
            case JV_RAR_UNKNOWN_FORMAT: return String(localized: "Unknown RAR format")
            case JV_RAR_EOPEN: return String(localized: "The RAR file can’t be opened")
            case JV_RAR_EREAD: return String(localized: "Error reading the RAR file")
            case JV_RAR_NO_MEMORY: return String(localized: "Not enough memory for this RAR file")
            case JV_RAR_LARGE_DICT: return String(localized: "The RAR dictionary is too large")
            case JV_RAR_TOO_LARGE: return String(localized: "This page is too large")
            default: return String(localized: "RAR error \(code)")
            }
        }
    }

    let url: URL
    let parts: [URL]
    private(set) var entries: [Entry] = []
    let isSolid: Bool
    private let password: String
    private let budget: Int
    private let state = State()
    private var started = false
    /// 앞으로만 읽는 열린 핸들(일반 RAR, solid의 상한 밖 쪽). 사전이 큰 파일은 읽고 바로 닫는다.
    private var cursors: ForwardCursors<OpaquePointer>!
    /// 이보다 큰 사전(KB)은 핸들을 열어 두지 않는다(unrar가 사전 크기만큼 메모리를 잡는다).
    static let keepOpenDictKB: UInt32 = 64 << 10

    /// solid 순차 해제가 메모리에 쌓는 상한.
    static var solidBudget: Int { Int(min(UInt64(1) << 30, ProcessInfo.processInfo.physicalMemory / 8)) }
    /// 일반 RAR에서 최근에 푼 쪽을 들고 있는 양(썸네일·크기 계산이 같은 쪽을 다시 풀지 않게).
    static let recentBudget = 96 << 20

    /// 해제 스레드와 공유하는 상태. 스레드는 reader를 붙잡지 않는다(권을 넘기면 cancel()로 멈춘다).
    private final class State {
        let condition = NSCondition()
        var store: [Int: Data] = [:]
        var order: [Int] = []          // 일반 RAR: 넣은 순서(오래된 것부터 버린다)
        var storedBytes = 0
        var finished = false
        var failure: Error?
        var cancelled = false
    }

    // MARK: - 판정

    /// 파일 앞이 RAR 서명인지(RAR4·RAR5).
    static func isRAR(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 7), d.count >= 7 else { return false }
        return [UInt8](d.prefix(6)) == [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]
    }

    /// 암호가 걸린 RAR인지: 헤더 암호, 또는 이미지 엔트리 중 하나라도 암호. 헤더만 훑는다(데이터는 안 푼다).
    /// 모르면(열기 실패 등) false — 그대로 libarchive가 열고 오류를 알린다.
    static func isEncryptedRAR(_ parts: [URL]) -> Bool {
        guard let first = parts.first, isRAR(first) else { return false }
        var code: Int32 = 0
        guard let h = open(parts, password: nil, extract: false, code: &code) else {
            return code == JV_RAR_MISSING_PASSWORD || code == JV_RAR_BAD_PASSWORD
        }
        defer { jv_rar_close(h.handle) }
        if h.flags & UInt32(JV_RAR_ARC_ENCHEADERS) != 0 { return true }
        var e = jv_rar_entry()
        while jv_rar_read_header(h.handle, &e) == JV_RAR_OK {
            if e.flags & UInt32(JV_RAR_ENTRY_ENCRYPTED) != 0, e.flags & UInt32(JV_RAR_ENTRY_DIRECTORY) == 0,
               let name = e.name {
                let s = String(decoding: Data(bytes: name, count: e.nameLength), as: UTF8.self)
                if ImageFiles.isImage(s) { return true }
            }
            if jv_rar_skip(h.handle) != JV_RAR_OK { break }
        }
        return false
    }

    // MARK: - 열기

    /// - Parameters:
    ///   - parts: 분할이면 조각들(첫 조각부터). unrar가 다음 조각을 스스로 찾지만 이 목록에 있는 파일만 읽게 한다.
    ///   - password: 틀리면 `wrongPassword`. 확인을 위해 암호 엔트리 하나를 끝까지 풀어 본다(RAR4는 암호 확인값이 없어 CRC로 안다).
    ///   - solidBudget: solid 순차 해제가 메모리에 쌓는 상한(테스트에서 줄여 본다).
    init(url: URL, parts: [URL]? = nil, password: String, solidBudget: Int = UnrarReader.solidBudget) throws {
        let volumes = parts ?? [url]
        let headersEncrypted = MultipartArchive.rarInfo(head: Self.head(volumes[0]))?.headersEncrypted ?? false
        var code: Int32 = 0
        guard let h = Self.open(volumes, password: password, extract: false, code: &code) else {
            throw Self.mapOpenError(code, headersEncrypted: headersEncrypted)
        }
        defer { jv_rar_close(h.handle) }
        self.url = url
        self.parts = volumes
        self.password = password
        budget = solidBudget
        cursors = ForwardCursors(open: {
            var code: Int32 = 0
            guard let h = Self.open(volumes, password: password, extract: true, code: &code) else { throw Self.error(for: code) }
            return h.handle
        }, close: { jv_rar_close($0) })
        isSolid = h.flags & UInt32(JV_RAR_ARC_SOLID) != 0
        var e = jv_rar_entry()
        var i = 0
        while true {
            let r = jv_rar_read_header(h.handle, &e)
            if r == JV_RAR_END_ARCHIVE { break }
            guard r == JV_RAR_OK else {
                if entries.isEmpty || r == JV_RAR_BAD_PASSWORD || r == JV_RAR_MISSING_VOLUME {
                    throw Self.mapOpenError(r, headersEncrypted: headersEncrypted)
                }
                break   // 손상: 읽힌 데까지만 쓴다
            }
            let flags = e.flags
            if flags & UInt32(JV_RAR_ENTRY_SPLITBEFORE) == 0 {
                if flags & UInt32(JV_RAR_ENTRY_DIRECTORY) == 0, let p = e.name {
                    let bytes = Data(bytes: p, count: e.nameLength)
                    let unicode = e.nameIsRaw != 0 ? nil : String(decoding: bytes, as: UTF8.self)
                    entries.append(Entry(index: i, rawName: Self.libarchiveStyleName(raw: bytes, unicode: unicode),
                                         utf8Name: unicode, size: Int64(clamping: e.size),
                                         isEncrypted: flags & UInt32(JV_RAR_ENTRY_ENCRYPTED) != 0))
                }
                i += 1
            }
            let s = jv_rar_skip(h.handle)
            if s == JV_RAR_MISSING_VOLUME { throw ReaderError.missingVolume }
            if s != JV_RAR_OK { break }
        }

        // 암호 확인: solid는 앞에서 첫 암호 엔트리(앞을 푸는 비용이 적다), 아니면 가장 작은 암호 엔트리.
        // 크기 0인 엔트리는 데이터가 없어 CRC가 늘 맞는다(RAR4는 암호 확인 값이 없어 틀린 암호가 통과했다).
        let encrypted = entries.filter { $0.isEncrypted && $0.size > 0 }
        let images = encrypted.filter { ImageFiles.isImage($0.utf8Name ?? String(decoding: $0.rawName, as: UTF8.self)) }
        let pool = images.isEmpty ? encrypted : images
        if let probe = isSolid ? pool.first : pool.min(by: { $0.size < $1.size }) {
            do { _ = try Self.readEntry(self.parts, password: password, index: probe.index) }
            catch ReaderError.open(let c) where c == JV_RAR_BAD_DATA || c == JV_RAR_BAD_PASSWORD { throw ReaderError.wrongPassword }
        }
    }

    deinit { cancel() }

    /// 해제를 멈춘다. 기다리던 쪽 요청은 오류로 끝난다. 메모리에 든 쪽도 놓는다.
    func cancel() {
        cursors.closeAll()
        state.condition.lock()
        state.cancelled = true
        state.store = [:]; state.order = []; state.storedBytes = 0
        state.condition.broadcast()
        state.condition.unlock()
    }

    /// libarchive(macOS)가 같은 이름에 돌려주는 바이트: 유니코드 이름은 파일 시스템 표현(분해형 UTF-8),
    /// 코드페이지 이름은 원본 바이트 그대로. 암호 없는 RAR를 libarchive로 열 때와 쪽 ID가 같아진다.
    static func libarchiveStyleName(raw: Data, unicode: String?) -> Data {
        guard let unicode else { return raw }
        if raw.allSatisfy({ $0 < 0x80 }) { return raw }
        let fs = (unicode as NSString).fileSystemRepresentation
        return Data(bytes: fs, count: strlen(fs))
    }

    private static func head(_ url: URL) -> Data {
        guard let h = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? h.close() }
        return (try? h.read(upToCount: 256)) ?? Data()
    }

    private static func mapOpenError(_ code: Int32, headersEncrypted: Bool) -> Error {
        switch code {
        case JV_RAR_BAD_PASSWORD: return ReaderError.wrongPassword
        case JV_RAR_MISSING_PASSWORD: return ReaderError.passwordRequired
        case JV_RAR_MISSING_VOLUME: return ReaderError.missingVolume
        // RAR4 헤더 암호는 확인값이 없다. 틀린 암호로 푼 헤더는 깨진 데이터로 보인다.
        case JV_RAR_BAD_DATA, JV_RAR_BAD_ARCHIVE, JV_RAR_EREAD, JV_RAR_UNKNOWN:
            return headersEncrypted ? ReaderError.wrongPassword : ReaderError.open(code)
        default: return ReaderError.open(code)
        }
    }

    private struct Handle { let handle: OpaquePointer; let flags: UInt32 }

    private static func open(_ parts: [URL], password: String?, extract: Bool, code: inout Int32) -> Handle? {
        let paths = parts.map { strdup($0.path) }
        defer { paths.forEach { free($0) } }
        var list: [UnsafePointer<CChar>?] = paths.map { UnsafePointer($0) }
        var flags: UInt32 = 0
        let h = list.withUnsafeMutableBufferPointer { buf in
            if let password {
                return password.withCString { jv_rar_open(buf.baseAddress, buf.count, $0, extract ? 1 : 0, &code, &flags) }
            }
            return jv_rar_open(buf.baseAddress, buf.count, nil, extract ? 1 : 0, &code, &flags)
        }
        return h.map { Handle(handle: $0, flags: flags) }
    }

    // MARK: - 데이터

    /// 열어 둔 핸들로 엔트리 하나를 푼다. 핸들이 요청한 엔트리보다 앞에 있으면 건너뛰며 이어 읽고, 아니면 다시 연다.
    private func readWithCursor(_ index: Int) throws -> Data {
        do {
            return try cursors.read(index) { h, next, target in
                var e = jv_rar_entry()
                while true {
                    let r = jv_rar_read_header(h, &e)
                    if r == JV_RAR_END_ARCHIVE { throw ReaderError.missing }
                    guard r == JV_RAR_OK else { throw Self.error(for: r) }
                    let continuation = e.flags & UInt32(JV_RAR_ENTRY_SPLITBEFORE) != 0
                    if continuation || next < target {
                        let sk = jv_rar_skip(h)
                        guard sk == JV_RAR_OK else { throw Self.error(for: sk) }
                        if !continuation { next += 1 }
                        continue
                    }
                    let data = try Self.extractCurrent(h)
                    next += 1
                    return (data, e.dictKB <= Self.keepOpenDictKB)
                }
            }
        } catch is CancellationError {
            throw ReaderError.missing
        }
    }

    /// 엔트리 하나를 메모리로 푼다. 호출마다 따로 연다(여러 스레드에서 불러도 된다).
    private static func readEntry(_ parts: [URL], password: String, index: Int) throws -> Data {
        var code: Int32 = 0
        guard let h = open(parts, password: password, extract: true, code: &code) else {
            throw code == JV_RAR_MISSING_VOLUME ? ReaderError.missingVolume : ReaderError.open(code)
        }
        defer { jv_rar_close(h.handle) }
        var e = jv_rar_entry()
        var i = 0
        while true {
            let r = jv_rar_read_header(h.handle, &e)
            if r == JV_RAR_END_ARCHIVE { throw ReaderError.missing }
            guard r == JV_RAR_OK else { throw error(for: r) }
            let continuation = e.flags & UInt32(JV_RAR_ENTRY_SPLITBEFORE) != 0
            if continuation || i < index {
                let s = jv_rar_skip(h.handle)
                guard s == JV_RAR_OK else { throw error(for: s) }
                if !continuation { i += 1 }
                continue
            }
            return try extractCurrent(h.handle)
        }
    }

    private static func extractCurrent(_ h: OpaquePointer) throws -> Data {
        var ptr: UnsafeMutablePointer<UInt8>?
        var length = 0
        let r = jv_rar_extract(h, UInt64(ZipArchive.maxEntryBytes), &ptr, &length)
        guard r == JV_RAR_OK, let ptr else { throw error(for: r) }
        return Data(bytesNoCopy: ptr, count: length, deallocator: .custom { p, _ in jv_rar_free(p) })
    }

    private static func error(for code: Int32) -> Error {
        code == JV_RAR_MISSING_VOLUME ? ReaderError.missingVolume : ReaderError.open(code)
    }

    /// solid RAR의 백그라운드 순차 해제를 시작한다. `indices`는 실제로 필요한 엔트리(이미지)만. 일반 RAR는 할 일이 없다.
    func startExtraction(indices: Set<Int>) {
        guard isSolid, !started else { return }
        started = true
        let state = self.state, parts = self.parts, password = self.password, budget = self.budget
        let thread = Thread { Self.runSolid(parts: parts, password: password, wanted: indices, state: state, budget: budget) }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private static func runSolid(parts: [URL], password: String, wanted: Set<Int>, state: State, budget: Int) {
        func finish(_ error: Error?) {
            state.condition.lock(); state.finished = true; state.failure = error; state.condition.broadcast(); state.condition.unlock()
        }
        var code: Int32 = 0
        guard let h = open(parts, password: password, extract: true, code: &code) else { finish(error(for: code)); return }
        defer { jv_rar_close(h.handle) }
        var e = jv_rar_entry()
        var i = 0
        var done = 0
        while done < wanted.count {
            state.condition.lock(); let stop = state.cancelled; state.condition.unlock()
            if stop { finish(nil); return }
            let r = jv_rar_read_header(h.handle, &e)
            if r == JV_RAR_END_ARCHIVE { break }
            guard r == JV_RAR_OK else { finish(error(for: r)); return }
            if e.flags & UInt32(JV_RAR_ENTRY_SPLITBEFORE) != 0 {
                guard jv_rar_skip(h.handle) == JV_RAR_OK else { finish(ReaderError.missingVolume); return }
                continue
            }
            defer { i += 1 }
            guard wanted.contains(i) else {
                let s = jv_rar_skip(h.handle)
                guard s == JV_RAR_OK else { finish(error(for: s)); return }
                continue
            }
            done += 1
            // 한 쪽이 깨져도(CRC) 다음 쪽은 계속 푼다. 그 쪽은 요청 때 다시 풀다가 오류로 끝난다.
            guard let data = try? extractCurrent(h.handle) else { continue }
            state.condition.lock()
            if state.storedBytes + data.count <= budget, !state.cancelled {
                state.store[i] = data
                state.storedBytes += data.count
            }
            state.condition.broadcast()
            state.condition.unlock()
        }
        finish(nil)
    }

    func isReady(_ index: Int) -> Bool {
        state.condition.lock(); defer { state.condition.unlock() }
        return state.store[index] != nil
    }

    /// 쪽 데이터. solid면 순차 해제가 그 쪽에 닿을 때까지 기다린다. 메인 스레드에서 부르면 안 된다.
    func data(at index: Int) throws -> Data {
        state.condition.lock()
        if isSolid && started {
            while state.store[index] == nil && !state.finished && !state.cancelled { state.condition.wait() }
        }
        let cached = state.store[index]
        let cancelled = state.cancelled
        state.condition.unlock()
        if let cached { return cached }
        if cancelled { throw ReaderError.missing }
        // 일반 RAR, 또는 solid에서 메모리 상한을 넘겨 버린 쪽: 열어 둔 핸들로 이어 읽는다.
        let data = try readWithCursor(index)
        if !isSolid { remember(data, at: index) }
        return data
    }

    /// 크기 재기용 앞부분. 일반 RAR는 이어 읽기가 싸서(쪽당 ~0.5ms) 풀어서 기억해 두고 앞 64KB를 준다.
    /// solid는 순차 해제가 닿은 쪽만(안 닿았으면 nil — 기다리지 않는다).
    func headerData(at index: Int) -> Data? {
        if isSolid { return isReady(index) ? (try? data(at: index))?.prefix(65_536) : nil }
        return (try? data(at: index))?.prefix(65_536)
    }

    private func remember(_ data: Data, at index: Int) {
        state.condition.lock(); defer { state.condition.unlock() }
        guard !state.cancelled, state.store[index] == nil, data.count <= Self.recentBudget else { return }
        state.store[index] = data
        state.order.append(index)
        state.storedBytes += data.count
        while state.storedBytes > Self.recentBudget, let old = state.order.first {
            state.order.removeFirst()
            state.storedBytes -= state.store.removeValue(forKey: old)?.count ?? 0
        }
    }
}
