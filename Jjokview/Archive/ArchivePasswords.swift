import Foundation

/// 암호 걸린 ZIP·RAR의 암호. 앱이 켜져 있는 동안 메모리에만 둔다(디스크·키체인에 저장하지 않는다).
/// 시리즈가 같은 암호로 묶여 있는 경우가 많아서, 이번 실행에서 맞았던 암호를 다음 권에 먼저 시도한다.
final class ArchivePasswords {
    static let shared = ArchivePasswords()

    private let lock = NSLock()
    /// 아카이브 키(지문) → 사용자가 입력했거나 맞았던 암호.
    private var byArchive: [String: String] = [:]
    /// 최근에 맞았던 암호(최신 순, 최대 5개).
    private var recent: [String] = []

    /// 시도할 암호 순서: 이 아카이브에 입력한 암호, 그다음 최근에 맞았던 암호들.
    func candidates(for key: String) -> (entered: String?, others: [String]) {
        lock.lock(); defer { lock.unlock() }
        let entered = byArchive[key]
        return (entered, recent.filter { $0 != entered })
    }

    /// 사용자가 입력한 암호(다시 열기 전에 넣는다).
    func setEntered(_ password: String, for key: String) {
        lock.lock(); byArchive[key] = password; lock.unlock()
    }

    func forgetEntered(for key: String) {
        lock.lock(); byArchive[key] = nil; lock.unlock()
    }

    /// ZIP 암호로 시도할 바이트들. ZIP은 암호를 바이트로 쓴다: 맥·7-Zip AES는 UTF-8, 한국어 윈도우에서 만든 ZipCrypto는
    /// CP949(시스템 코드 페이지). 같은 "만화암호"도 바이트가 달라 UTF-8로만 넣으면 맞는 암호가 틀렸다고 나왔다.
    static func zipEncodings(of password: String) -> [Data] {
        let nfc = password.precomposedStringWithCanonicalMapping
        var out = [Data(nfc.utf8)]
        if !nfc.allSatisfy(\.isASCII), let cp949 = nfc.data(using: NameEncoding.cp949.stringEncoding), !out.contains(cp949) {
            out.append(cp949)
        }
        if Data(password.utf8) != out[0] { out.append(Data(password.utf8)) }   // 입력 그대로(드물게 NFD로 만든 암호)
        return out
    }

    /// PDF 암호로 시도할 문자열들. AES-256 PDF는 암호를 SASLprep(NFKC)로 맞춰 쓰는데, CoreGraphics는 받은 그대로 쓴다.
    /// 한글을 자모 분리형(NFD)으로 주면 맞는 암호도 실패했다(실측: NFC만 열림).
    static func pdfVariants(of password: String) -> [String] {
        // 중복은 바이트로 가린다. Swift String ==는 NFC와 NFD를 같다고 봐서 NFC 변형이 빠졌었다.
        var out: [String] = []
        for v in [password, password.precomposedStringWithCanonicalMapping, password.precomposedStringWithCompatibilityMapping]
        where !out.contains(where: { Array($0.utf8) == Array(v.utf8) }) { out.append(v) }
        return out
    }

    /// 모두 잊는다(테스트용).
    func removeAll() {
        lock.lock(); byArchive = [:]; recent = []; lock.unlock()
    }

    /// 실제로 풀린 암호.
    func confirm(_ password: String, for key: String) {
        lock.lock(); defer { lock.unlock() }
        byArchive[key] = password
        recent.removeAll { $0 == password }
        recent.insert(password, at: 0)
        if recent.count > 5 { recent.removeLast(recent.count - 5) }
    }
}

enum ArchivePasswordError: Error, LocalizedError {
    /// 암호가 필요하다(아직 입력 안 함). `key`로 입력한 암호를 저장한다.
    case required(file: String, key: String)
    /// 입력한 암호가 틀렸다.
    case incorrect(file: String, key: String)
    /// 암호 걸린 7z·분할 ZIP(시스템 libarchive 3.7.4가 풀지 못한다). 암호 RAR는 unrar로 연다.
    case unsupported(file: String)
    /// 압축 안에 든 권 zip 자체가 암호(libarchive는 파일로만 연다).
    case nestedUnsupported(file: String)

    var errorDescription: String? {
        switch self {
        case .required(let f, _): return String(localized: "“\(f)” is password-protected.")
        case .incorrect(let f, _): return String(localized: "The password for “\(f)” is incorrect.")
        case .unsupported(let f):
            return String(localized: "“\(f)” is password-protected. This kind of encrypted archive isn’t supported yet (encrypted ZIP, RAR, and PDF files are).")
        case .nestedUnsupported(let f):
            return String(localized: "“\(f)” is a password-protected archive inside another archive. This is not supported yet.")
        }
    }
}
