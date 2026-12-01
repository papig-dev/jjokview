import Foundation

/// 압축 파일을 앞으로만 읽는 열린 핸들 몇 개. 암호 압축(RAR·ZIP)은 쪽마다 새로 열면 그때마다 암호 키를 다시 계산해서
/// 쪽당 7–40ms가 걸렸다(200쪽 남짓 크기 재기에 3–9초). 핸들을 열어 둔 채 이어 읽으면 쪽당 0.5ms 안팎이다(2026-12-01 실측).
///
/// - 요청한 엔트리보다 앞에 있는 핸들 중 가장 가까운 것을 이어 쓴다. 없으면 가장 오래 안 쓴 핸들을 다시 연다(뒤로 갈 때).
/// - 핸들이 둘이라 화면 표시(현재 쪽 근처)와 크기 재기(처음부터 끝까지)가 서로 핸들을 빼앗지 않는다.
/// - 읽기는 한 번에 하나(풀 잠금). unrar는 어차피 전역 잠금으로 직렬화된다.
final class ForwardCursors<Handle> {
    private final class Cursor {
        var handle: Handle?
        var next = 0          // 다음에 읽을 엔트리 번호
        var lastUse = 0
    }

    private let lock = NSLock()
    private let cursors: [Cursor]
    private let openHandle: () throws -> Handle
    private let closeHandle: (Handle) -> Void
    private var tick = 0
    /// 닫으라는 표시. 메인 스레드가 읽기(풀 잠금)를 기다리지 않게 따로 잠근다.
    private let closedLock = NSLock()
    private var closedFlag = false
    private var closed: Bool { closedLock.lock(); defer { closedLock.unlock() }; return closedFlag }

    init(count: Int = 2, open: @escaping () throws -> Handle, close: @escaping (Handle) -> Void) {
        cursors = (0..<count).map { _ in Cursor() }
        openHandle = open
        closeHandle = close
    }

    deinit {
        for c in cursors { if let h = c.handle { closeHandle(h) } }
    }

    /// - Parameter body: 핸들, 그 핸들의 다음 엔트리 번호(앞으로 옮기며 갱신할 것), 요청한 번호. 반환값 `keep`이 false면
    ///   읽은 뒤 핸들을 닫는다(큰 사전처럼 붙잡아 두면 안 되는 경우).
    func read<T>(_ index: Int, _ body: (Handle, inout Int, Int) throws -> (value: T, keep: Bool)) throws -> T {
        lock.lock()
        // 읽는 동안(또는 열다 실패한 뒤라도) 닫으라는 표시가 왔으면 잠금을 놓기 전에 닫는다. 이 스레드는 백그라운드다.
        defer {
            if closed { closeHandles() }
            lock.unlock()
        }
        guard !closed else { throw CancellationError() }
        tick += 1
        let usable = cursors.filter { $0.handle != nil && $0.next <= index }.max { $0.next < $1.next }
        let cursor = usable ?? cursors.min { $0.lastUse < $1.lastUse }!
        cursor.lastUse = tick
        if usable == nil {
            if let h = cursor.handle { closeHandle(h) }
            cursor.handle = nil
            cursor.handle = try openHandle()
            cursor.next = 0
        }
        do {
            let (value, keep) = try body(cursor.handle!, &cursor.next, index)
            if !keep, let h = cursor.handle { closeHandle(h); cursor.handle = nil }
            return value
        } catch {
            // 오류 뒤의 핸들 상태는 믿지 않는다.
            if let h = cursor.handle { closeHandle(h) }
            cursor.handle = nil
            throw error
        }
    }

    /// 권을 넘기거나 창을 닫을 때(메인 스레드). 이후 읽기는 CancellationError.
    /// 기다리지 않는다: 다른 스레드가 읽는 중이면 그 읽기가 끝나며 닫고, 아니면 핸들을 꺼내 백그라운드에서 닫는다
    /// (unrar 닫기는 전역 잠금을 기다려서, 다른 창이 파일을 여는 중이면 메인 스레드가 55ms까지 멈췄다).
    func closeAll() {
        closedLock.lock(); closedFlag = true; closedLock.unlock()
        guard lock.try() else { return }
        let handles = cursors.compactMap(\.handle)
        for c in cursors { c.handle = nil }
        lock.unlock()
        guard !handles.isEmpty else { return }
        let close = closeHandle
        DispatchQueue.global(qos: .utility).async { handles.forEach(close) }
    }

    /// 풀 잠금을 쥔 채로 부른다.
    private func closeHandles() {
        for c in cursors { if let h = c.handle { closeHandle(h) }; c.handle = nil }
    }
}
