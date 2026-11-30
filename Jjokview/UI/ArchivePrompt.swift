import AppKit

/// 열기 실패 중 사용자가 풀 수 있는 것: 암호 ZIP의 암호 입력, 분할 압축 조각을 읽기 위한 폴더 권한.
/// 처리했으면 true를 돌려주고, 사용자가 응하면 `retry`로 같은 열기를 다시 한다.
enum ArchivePrompt {
    static func handle(_ error: Error, window: NSWindow?, retry: @escaping () -> Void) -> Bool {
        switch error {
        case ArchivePasswordError.required(let file, let key):
            askPassword(file: file, key: key, wrong: false, window: window, retry: retry)
            return true
        case ArchivePasswordError.incorrect(let file, let key):
            askPassword(file: file, key: key, wrong: true, window: window, retry: retry)
            return true
        case MultipartError.needsFolderAccess(let folder, _):
            let message = String(localized: "Allow access to this folder to read all parts of the split archive.")
            AccessBroker.shared.requestFolderAccess(folder, window: window, message: message) { granted in
                if granted != nil { retry() }
            }
            return true
        default:
            return false
        }
    }

    /// 암호 입력 창. 암호는 메모리(`ArchivePasswords`)에만 두고 디스크에 남기지 않는다.
    private static func askPassword(file: String, key: String, wrong: Bool, window: NSWindow?, retry: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = wrong ? String(localized: "Incorrect password. Try again.")
                                  : String(localized: "“\(file)” is password-protected.")
        alert.informativeText = String(localized: "Enter the password for “\(file)”. It is kept only until Jjokview quits.")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = String(localized: "Password")
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Open"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            ArchivePasswords.shared.setEntered(field.stringValue, for: key)
            retry()
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: finish)
            alert.window.makeFirstResponder(field)
        } else {
            finish(alert.runModal())
        }
    }
}
