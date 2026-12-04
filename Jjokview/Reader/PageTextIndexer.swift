import Foundation
import os

/// 지금 권의 쪽 글자를 백그라운드에서 차례로 읽는다(대사 검색용). 창마다 하나, 권을 바꾸면 새로.
/// 화면에 쓰는 값(`pages`, `done`)은 메인 스레드에서만 바뀐다.
final class PageTextIndexer: ObservableObject {
    /// 쪽마다 글자 줄. 아직 안 읽은 쪽은 nil.
    @Published private(set) var pages: [[PageText.Line]?] = []
    @Published private(set) var done = 0
    @Published private(set) var isRunning = false

    private let queue = DispatchQueue(label: "dev.papig.jjokview.pagetext", qos: .utility)
    private let lock = NSLock()
    private var generation = 0
    /// 읽는 동안 App Nap을 막는다. 쪽뷰가 뒤에 있으면 .utility 작업이 크게 늦춰져(83쪽이 27초 동안 0쪽 — 실측)
    /// 진행 표시가 멈춘 것처럼 보였다. 다 읽거나 멈추면 놓는다.
    private var activity: NSObjectProtocol?
    private var memo: (query: String, version: Int, hits: [PageText.Hit])?
    private var version = 0

    /// 설정 값(테스트는 사용자 설정과 상관없이 켠 채로 돌린다 — 테스트 앱이 실제 앱과 설정을 함께 쓴다).
    private let isEnabled: () -> Bool

    init(isEnabled: @escaping () -> Bool = { PageTextPreferences.enabled }) {
        self.isEnabled = isEnabled
    }

    var total: Int { pages.count }

    #if DEBUG
    private static let log = Logger(subsystem: "dev.papig.jjokview", category: "pagetext")
    private func trace(_ s: String) { Self.log.notice("JVTEXT \(s, privacy: .public)") }
    #else
    private func trace(_ s: String) {}
    #endif
    /// 다 읽었는데 어느 쪽에서도 글자를 못 찾았다(그림만 있는 책, 세로쓰기, 인식 언어가 아닌 책).
    var foundNoText: Bool { !isRunning && total > 0 && done == total && pages.allSatisfy { $0?.isEmpty ?? true } }

    /// 검색. 쪽을 넘기는 등 화면이 바뀔 때마다 다시 그려지므로, 검색어와 읽은 결과가 같으면 지난 결과를 쓴다.
    func search(_ query: String) -> [PageText.Hit] {
        if let m = memo, m.query == query, m.version == version { return m.hits }
        let hits = PageText.search(query, in: pages)
        memo = (query, version, hits)
        return hits
    }

    /// 권을 열 때. 빠르게 권을 넘기는 중에는 읽지 않도록 잠깐 기다렸다 시작한다.
    /// 지금 보는 쪽부터 끝까지 읽고 처음으로 돌아온다(긴 웹툰 중간에서 이어 볼 때 근처부터 찾히게).
    func start(_ book: Book, from current: Int = 0) {
        let gen = bump()
        trace("start gen=\(gen) pages=\(book.pages.count) from=\(current) enabled=\(isEnabled())")
        let count = book.pages.count
        setPages(Array(repeating: nil, count: count), done: 0)
        guard isEnabled(), count > 0 else { isRunning = false; setActivity(false); return }
        isRunning = true
        setActivity(true)
        let key = book.fingerprint
        let persist = !book.isEncrypted
        let languages = PageText.languages
        let first = min(max(current, 0), count - 1)
        let order = Array(first..<count) + Array(0..<first)
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            self.trace("run gen=\(gen)")
            let cached = persist ? PageTextCache.load(key, languages: languages) : [:]
            var result: [[PageText.Line]?] = book.pages.map { cached[$0.id] }
            var saved = cached
            self.publish(result, gen, finished: false)
            var fresh = 0
            var failed = 0
            // 끝까지 읽었든 도중에 멈췄든(권 바꿈) 읽은 만큼은 남긴다. 설정을 끈 뒤에는 쓰지 않는다(`save`가 잠금 안에서 확인).
            let save = { if persist, fresh > 0 { PageTextCache.save(key, languages: languages, pages: saved, if: self.isEnabled) } }
            for i in order where result[i] == nil {
                guard self.isCurrent(gen) else { self.trace("cancelled gen=\(gen) before page \(i)"); save(); return }
                let lines = autoreleasepool {
                    PageText.lines(of: book.pages[i], languages: languages) { !self.isCurrent(gen) }
                }
                guard self.isCurrent(gen) else { self.trace("cancelled gen=\(gen) in page \(i)"); save(); return }   // 띠 도중에 멈춘 쪽은 덜 읽었으니 버린다
                result[i] = lines ?? []          // 못 읽은 쪽은 이번에는 빈 쪽으로 두고, 저장하지 않아 다음에 다시 읽는다
                if let lines { saved[book.pages[i].id] = lines } else { failed += 1 }
                fresh += 1
                if fresh % 4 == 0 { self.publish(result, gen, finished: false) }
                if fresh % 20 == 0 { save() }
            }
            save()   // 다 읽었다고 알리기 전에 저장을 끝낸다
            self.trace("finished gen=\(gen) fresh=\(fresh) failed=\(failed)")
            self.publish(result, gen, finished: true)
        }
    }

    /// 창을 닫거나 설정에서 끌 때(메인 스레드).
    func stop() {
        trace("stop")
        cancel()
        isRunning = false
        setActivity(false)
    }

    /// 진행 중인 읽기만 멈춘다. 화면 값은 건드리지 않아 어느 스레드에서도 부를 수 있다(deinit).
    func cancel() { trace("cancel"); bump(); setActivity(false) }

    private func setActivity(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        if on, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Reading page text for dialogue search")
        } else if !on, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    @discardableResult private func bump() -> Int {
        lock.lock(); defer { lock.unlock() }
        generation += 1
        return generation
    }

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gen == generation
    }

    private func setPages(_ p: [[PageText.Line]?], done n: Int) {
        pages = p
        done = n
        version += 1
    }

    private func publish(_ result: [[PageText.Line]?], _ gen: Int, finished: Bool) {
        let n = result.reduce(0) { $0 + ($1 == nil ? 0 : 1) }
        DispatchQueue.main.async {
            guard self.isCurrent(gen) else { return }
            self.setPages(result, done: n)
            if finished { self.isRunning = false; self.setActivity(false) }
        }
    }
}
