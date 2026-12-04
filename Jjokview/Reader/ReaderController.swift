import AppKit
import Combine

/// 창 하나의 읽기 상태. 화면(ReaderView)과 사이드바·툴바(SwiftUI)가 모두 이 객체를 본다.
final class ReaderController: ObservableObject {
    @Published private(set) var book: Book?
    @Published private(set) var shelf: Shelf?
    @Published private(set) var settings = LibraryStore.shared.defaults
    @Published private(set) var layout = SpreadLayout(pageCount: 0, isWide: { _ in false }, options: .init())
    @Published private(set) var viewIndex = 0
    @Published private(set) var loading = false
    @Published var toast: String?
    @Published private(set) var shiftOn = false
    /// 자동 넘기기 중인지. 실제 타이머·스크롤은 ReaderViewController가 돌린다.
    @Published private(set) var autoPlaying = false
    private var noSleep: NSObjectProtocol?
    /// 마지막 쪽에서 한 번 더 넘기면 다음 권으로 간다. 그 대기 상태.
    @Published private(set) var pendingVolume: VolumeRef?
    private var pendingSince = Date.distantPast
    /// 키를 누르고 있는 동안(자동 반복)에는 권 경계를 넘지 않는다. ReaderWindow가 채운다.
    var isKeyRepeat = false
    /// 세로 스크롤에서 현재 쪽과 쪽 안의 위치.
    private(set) var verticalAnchor: (page: Int, offset: Double) = (0, 0)
    /// 세로 스크롤이 문서 맨 아래에 닿았는지. 마지막 조각이 창보다 짧으면 맨 위 쪽은 끝에서 두 번째라 쪽 번호만으로는 끝을 모른다.
    private(set) var verticalAtEnd = false
    /// 저장된 반쪽 위치(두 쪽 스캔의 뒤 반쪽). 쪽 크기를 알기 전에는 그 쪽이 나뉘지 않아 반쪽 정보가 사라지므로,
    /// 크기를 알고 실제로 그 반쪽이 생길 때까지(또는 사용자가 움직일 때까지) 붙잡아 둔다.
    private var pendingAnchor: PageAnchor?

    let pipeline = ImagePipeline()
    /// 대사 검색용 글자 인식(지금 권).
    let pageText = PageTextIndexer()
    /// 검색 칸에 포커스를 달라는 요청(⌘F). 검색 칸이 포커스를 잡으면 끈다.
    /// 요청 없이는 잡지 않는다 — 검색 탭이 열린 채 책을 열 때 칸이 키보드를 가져가면 방향키·스페이스로 못 넘긴다.
    @Published var wantsSearchFocus = false
    /// 사이드바 대사 검색어. 권을 넘겨도 유지한다(같은 말을 다음 권에서도 찾게).
    @Published var searchQuery = ""
    /// 검색 결과로 간 쪽에서 잠깐 강조할 줄(몇 초 뒤 nil).
    @Published private(set) var searchHighlight: SearchHighlight?
    private var highlightWork: DispatchWorkItem?
    private static var highlightCounter = 0
    /// 이번 실행에서 "같은 파일" 안내를 이미 띄운 권(열 때마다 뜨지 않게).
    private static var sameFileNoticeShown: Set<String> = []
    let cache = ArchiveCache()
    let store = LibraryStore.shared
    weak var window: NSWindow?
    /// 화면 갱신 요청(위치가 크게 바뀔 때). 세로 모드에서는 스크롤 위치를 옮긴다.
    var onDisplayChange: (() -> Void)?
    /// 사이드바에서 북마크로 이동한 뒤 키보드 포커스를 읽기 화면으로 돌려준다.
    var focusReader: (() -> Void)?
    /// 마우스 클릭 넘김. 키보드와 같은 경로(ReaderViewController.perform)를 타서 자동 넘기기 간격 재시작·권 끝 안내가 같다.
    var clickTurn: ((_ forward: Bool) -> Void)?
    /// 오른쪽 클릭 메뉴(창 컨트롤러가 만든다).
    var contextMenu: (() -> NSMenu)?
    private var toastWork: DispatchWorkItem?
    private var sizeGeneration = 0
    private var accessedURL: URL?
    /// 열기 요청 번호. 빠르게 연달아 열 때 먼저 요청한 결과가 늦게 도착해 화면을 덮지 않게 한다.
    private var requestID = 0

    private var relayoutWork: DispatchWorkItem?

    init() {
        // AI 모델을 다 받으면, 그동안 글씨 선명으로 대신 보여준 쪽을 다시 그린다.
        NotificationCenter.default.addObserver(forName: AIUpscaler.didChange, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.settings.sharpen == .ai else { return }
            self.pipeline.clearImages()
            self.onDisplayChange?()
            if AIUpscaler.shared.isReady { self.showToast(String(localized: "AI upscale is ready")) }
        }
        // 설정 창이나 다른 창에서 나누기를 바꾸면 이 창도 다시 배치한다.
        NotificationCenter.default.addObserver(forName: AppPreferences.didChange, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.book != nil else { return }
            self.relayout(keeping: self.currentAnchor())
            self.onDisplayChange?()
            self.objectWillChange.send()
        }
        // 설정에서 대사 검색 글자 인식을 켜고 끄면 지금 권부터 따른다.
        NotificationCenter.default.addObserver(forName: PageTextPreferences.didChange, object: nil, queue: .main) { [weak self] _ in
            guard let self, let book = self.book else { return }
            // 저장분 지우기는 설정 창이 한다(책을 연 창이 없어도 지워야 하므로).
            if PageTextPreferences.enabled { self.pageText.start(book, from: self.currentPage) } else { self.pageText.stop() }
        }
        // RAR/7z는 풀어야 크기를 알 수 있다. 새로 알게 되면 (몰아서) 다시 배치한다.
        pipeline.onSizeLearned = { [weak self] key in
            guard let self, self.book?.cacheKey == key else { return }
            self.relayoutWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.relayout(keeping: self.currentAnchor())
                self.onDisplayChange?()
            }
            self.relayoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
    }

    deinit {
        if let u = accessedURL { AccessBroker.shared.end(u) }
        if let noSleep { ProcessInfo.processInfo.endActivity(noSleep) }
        pageText.cancel()   // deinit은 백그라운드일 수 있다(@Published는 건드리지 않는다)
    }

    var hasBook: Bool { book != nil }
    /// 지금 보이는 쪽들. 세로 모드는 화면 맨 위의 쪽 하나로 본다(북마크·쪽 번호 판정용).
    var currentView: [PagePart] {
        if settings.layout == .vertical, pageCount > 0 {
            return [PagePart(page: min(verticalAnchor.page, pageCount - 1), half: .full)]
        }
        return layout.views.indices.contains(viewIndex) ? layout.views[viewIndex] : []
    }
    var currentPage: Int { currentView.first?.page ?? 0 }
    var pageCount: Int { book?.pages.count ?? 0 }
    var record: BookRecord? { book.map { store.record(for: $0) } }
    var bookmarks: [PageBookmark] { record?.bookmarks ?? [] }

    /// 지금 화면(펼침)에 들어 있는 북마크. 한쪽 보기에서 5쪽에 건 북마크도 4–5 펼침에서 보인다.
    var bookmarksInView: [PageBookmark] {
        guard let book else { return [] }
        let ids = Set(currentView.map { book.pages[$0.page].id })
        return bookmarks.filter { ids.contains($0.anchor.pageID) }
    }

    var isCurrentBookmarked: Bool { !bookmarksInView.isEmpty }

    var pageLabel: String {
        guard let book else { return "" }
        if settings.layout == .vertical {
            return "\(verticalAtEnd ? book.pages.count : verticalAnchor.page + 1) / \(book.pages.count)"
        }
        let pages = currentView.map { $0.page + 1 }
        let shown = Array(Set(pages)).sorted().map(String.init).joined(separator: "–")
        return "\(shown) / \(book.pages.count)"
    }

    // MARK: - 열기

    /// - Parameters:
    ///   - accessURL: 보안 범위 북마크로 접근을 시작한 URL. 다른 책을 열거나 창을 닫을 때 접근을 끝낸다.
    ///   - volumePath: 바깥 zip 안의 특정 권을 열 때(이어보기 목록에서 고른 권).
    func open(_ url: URL, bookmarkData: Data? = nil, accessURL: URL? = nil, volumePath: String? = nil) {
        loading = true
        requestID += 1
        let request = requestID
        let cache = self.cache
        // 저장소는 메인 스레드에서만 만진다. 백그라운드에는 복사본을 넘긴다.
        let recent = store.recent
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let shelf = try BookLoader.shelf(for: url, cache: cache) { volumes in
                    Self.startIndex(in: volumes, recent: recent, volumePath: volumePath)
                }
                let volume = shelf.current
                let book = try BookLoader.load(volume, cache: cache, encoding: Self.savedEncoding(for: volume, recent: recent))
                self.warmLeadingSizes(book)
                let sameFile = BookLoader.sameFileVolumes(as: volume, in: shelf, cache: cache).map(\.title)
                DispatchQueue.main.async {
                    // 늦게 온 결과는 버리되, 이 요청이 시작한 보안 범위 접근은 끝낸다(안 하면 커널 자원이 샌다).
                    guard request == self.requestID else {
                        if let accessURL { AccessBroker.shared.end(accessURL) }
                        return
                    }
                    self.adoptAccess(accessURL)
                    self.present(book, shelf: shelf, rootURL: url, bookmarkData: bookmarkData, anchor: nil, sameFile: sameFile)
                }
            } catch {
                DispatchQueue.main.async {
                    if let accessURL { AccessBroker.shared.end(accessURL) }
                    guard request == self.requestID else { return }
                    self.loading = false
                    // 암호 입력·폴더 권한으로 풀 수 있으면 같은 열기를 다시 한다.
                    self.showError(error) { [weak self] in
                        if let accessURL { AccessBroker.shared.begin(accessURL) }
                        self?.open(url, bookmarkData: bookmarkData, accessURL: accessURL, volumePath: volumePath)
                    }
                }
            }
        }
    }

    private func adoptAccess(_ url: URL?) {
        guard let url else { return }
        // 같은 파일을 다시 열면 접근 횟수가 하나 더 늘었다. 이미 잡고 있으니 새로 늘어난 몫은 바로 돌려준다.
        guard url != accessedURL else { AccessBroker.shared.end(url); return }
        if let old = accessedURL { AccessBroker.shared.end(old) }
        accessedURL = url
    }

    /// 시리즈를 열 때 시작할 권: 고른 권 → 가장 최근에 읽은 권(다 읽었으면 그다음 권) → 첫 권.
    static func startIndex(in volumes: [VolumeRef], recent: [BookRecord], volumePath: String?) -> Int? {
        if let volumePath, let i = volumes.firstIndex(where: { Self.volumePath($0) == volumePath }) { return i }
        // recent는 최근 순이다. 이 시리즈에 속한 기록 중 첫 번째가 마지막으로 읽은 권.
        for r in recent {
            guard let i = volumes.firstIndex(where: {
                r.lastPath?.precomposedStringWithCanonicalMapping == $0.fileURL.comparablePath && r.volumePath == Self.volumePath($0)
            }) else { continue }
            return r.finished && i + 1 < volumes.count ? i + 1 : i
        }
        return nil
    }

    static func volumePath(_ v: VolumeRef) -> String? {
        switch v {
        case .nested(_, let p), .archiveFolder(_, let p): return p
        default: return nil
        }
    }

    private static func savedEncoding(for volume: VolumeRef, recent: [BookRecord]) -> NameEncoding {
        recent.first {
            $0.lastPath?.precomposedStringWithCanonicalMapping == volume.fileURL.comparablePath && $0.volumePath == volumePath(volume)
        }?.encoding ?? .automatic
    }

    func openVolume(_ volume: VolumeRef, anchor: PageAnchor? = nil, fromStart: Bool = false) {
        guard let shelf else { return }
        loading = true
        pendingVolume = nil
        requestID += 1
        let request = requestID
        let cache = self.cache
        let recent = store.recent
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let book = try BookLoader.load(volume, cache: cache, encoding: Self.savedEncoding(for: volume, recent: recent))
                self.warmLeadingSizes(book)
                var s = shelf
                s.index = s.volumes.firstIndex(of: volume) ?? s.index
                let sameFile = BookLoader.sameFileVolumes(as: volume, in: s, cache: cache).map(\.title)
                DispatchQueue.main.async {
                    guard request == self.requestID else { return }
                    self.present(book, shelf: s, rootURL: nil, bookmarkData: nil,
                                 anchor: fromStart ? PageAnchor(pageID: "", pageIndex: 0) : anchor, sameFile: sameFile)
                }
            } catch {
                DispatchQueue.main.async {
                    guard request == self.requestID else { return }
                    self.loading = false
                    // 자동 넘기기가 다음 권을 못 열면 멈춘다. 안 그러면 매 틱마다 다시 열어 오류 창이 쌓인다.
                    self.setAutoPlay(false)
                    self.showError(error) { [weak self] in self?.openVolume(volume, anchor: anchor, fromStart: fromStart) }
                }
            }
        }
    }

    /// - Parameter sameFile: 시리즈에서 이 권과 같은 파일인 다른 권 이름(`BookLoader.sameFileVolumes`).
    private func present(_ book: Book, shelf: Shelf, rootURL: URL?, bookmarkData: Data?, anchor: PageAnchor?, sameFile: [String] = []) {
        savePosition()
        // 다른 파일로 바뀌면 이전 파일의 열린 아카이브(fd, 해제 스레드)를 놓는다.
        cache.keepOnly(book.volume.fileURL)
        pipeline.clearFailures(for: book)
        self.book = book
        self.shelf = shelf
        loading = false
        shiftOn = false
        pendingVolume = nil
        verticalAtEnd = false
        let wasAI = settings.sharpen == .ai
        settings = store.settings(forSeries: book.seriesKey)
        if !store.hasSettings(forSeries: book.seriesKey), settings.layout != .vertical, looksLikeWebtoon(book) {
            // 처음 여는 시리즈인데 세로로 긴 이미지(웹툰 조각)면 세로 스크롤로 연다.
            settings.layout = .vertical
            store.setSettings(settings, forSeries: book.seriesKey)
        }
        if wasAI, settings.sharpen != .ai { Self.releaseAIIfUnused() }
        let location = bookmarkData ?? AccessBroker.shared.bookmark(for: book.volume.fileURL)
        store.touch(book: book, location: location)
        window?.title = book.title
        window?.representedURL = book.volume.fileURL
        if let rootURL, LibraryStore.debugScratchURL == nil { NSDocumentController.shared.noteNewRecentDocumentURL(rootURL) }

        let rec = store.record(for: book)
        var start = anchor ?? rec.position
        var resumed = false
        if anchor == nil, rec.finished { start = nil }   // 다 읽은 책은 처음부터
        if anchor == nil, let p = start, p.pageIndex > 0 { resumed = true }
        pendingAnchor = start.flatMap { $0.half != .full ? $0 : nil }
        relayout(keeping: start)
        // 이전 권의 세로 위치가 새 권으로 새지 않게 항상 새로 정한다.
        if let p = start { verticalAnchor = (p.resolve(in: book).index, p.offset) } else { verticalAnchor = (0, 0) }
        onDisplayChange?()
        // 손상 안내가 이어보기 안내에 가려지지 않게 함께 보인다(손상 안내가 먼저).
        var notes: [String] = []
        if book.recovered { notes.append(String(localized: "This archive was damaged. Recovered pages are shown.")) }
        // 같은 권을 두 번 받은 파일(17권 = 18권). 진짜 그 권은 빠져 있고, 읽던 위치·북마크도 둘이 함께 쓴다.
        if !sameFile.isEmpty, Self.sameFileNoticeShown.insert(book.fingerprint).inserted {
            let names = sameFile.map { "“\($0)”" }.joined(separator: ", ")
            notes.append(String(localized: "This file is identical to \(names). The same volume may have been downloaded twice."))
        }
        if resumed {
            notes.append(String(localized: "Resuming from page \(currentPage + 1) · ⌘↑ to start over"))
        } else if shelf.needsFolderAccess != nil, shelf.volumes.count == 1 {
            notes.append(String(localized: "To use [ and ] for other volumes in this folder, press ] to allow folder access"))
        }
        let long = notes.contains { $0.count > 60 }
        if !notes.isEmpty { showToast(notes.joined(separator: "\n"), seconds: long ? 6.5 : notes.count > 1 ? 4.5 : 2.5) }
        measureSizes(book)
        pageText.start(book, from: currentPage)   // 같은 책을 다시 열어도 새로(지난번에 실패한 쪽을 다시 읽는다, 저장분은 바로 불러온다)
    }

    /// 앞쪽 몇 장의 세로/가로 비율 중앙값으로 웹툰인지 본다. 첫 장은 가로로 긴 제목 띠인 경우가 있어
    /// 한 장만 보면 틀린다.
    /// 앞 몇 쪽의 크기를 백그라운드(열기 스레드)에서 미리 잰다. 웹툰 판정(`looksLikeWebtoon`)은 메인 스레드라 여기서 잰 값만 본다.
    /// 메인에서 재면 암호 RAR은 쪽을 풀어야 해서(키 계산 포함) 화면이 멈출 수 있었다.
    private func warmLeadingSizes(_ book: Book) {
        for i in 0..<min(6, book.pages.count) { _ = pipeline.pixelSize(book: book, page: i) }
    }

    private func looksLikeWebtoon(_ book: Book) -> Bool {
        let ratios = (0..<min(6, book.pages.count)).compactMap { i -> CGFloat? in
            guard let s = pipeline.knownSize(book: book, page: i), s.width > 0 else { return nil }
            return s.height / s.width
        }.sorted()
        guard !ratios.isEmpty else { return false }
        return ratios[ratios.count / 2] >= 2
    }

    /// 모든 쪽의 크기를 헤더만 읽어 구한다. 넓은 쪽(두 쪽 스캔)과 세로 스크롤 배치에 필요하다.
    private func measureSizes(_ book: Book) {
        sizeGeneration += 1
        let gen = sizeGeneration
        let pipeline = self.pipeline
        DispatchQueue.global(qos: .userInitiated).async {
            var changed = false
            for i in book.pages.indices {
                if pipeline.knownSize(book: book, page: i) == nil, pipeline.pixelSize(book: book, page: i) != nil { changed = true }
                if i % 40 == 39 || i == book.pages.count - 1 {
                    let c = changed
                    changed = false
                    DispatchQueue.main.async {
                        guard gen == self.sizeGeneration, self.book === book, c else { return }
                        self.relayout(keeping: self.currentAnchor())
                        self.onDisplayChange?()
                    }
                }
            }
        }
    }

    func isWide(_ page: Int) -> Bool {
        guard let book, let s = pipeline.knownSize(book: book, page: page) else { return false }
        return ImageGeometry.isWide(s)
    }

    private func relayout(keeping anchor: PageAnchor?) {
        guard let book else { return }
        var opts = SpreadLayout.Options()
        opts.layout = settings.layout
        opts.direction = settings.direction
        opts.splitWide = AppPreferences.splitSpreads
        opts.coverAlone = settings.coverAlone
        opts.shift = shiftOn
        layout = SpreadLayout(pageCount: book.pages.count, isWide: isWide, options: opts)
        if let anchor {
            let (index, _) = anchor.resolve(in: book)
            let part = PagePart(page: index, half: anchor.half)
            viewIndex = layout.parts.contains(part) ? layout.viewIndex(containing: part) : layout.viewIndex(containingPage: index)
            if layout.parts.contains(part) { pendingAnchor = nil }
        } else {
            viewIndex = 0
        }
        viewIndex = min(viewIndex, max(layout.views.count - 1, 0))
    }

    func currentAnchor() -> PageAnchor? {
        guard let book else { return nil }
        if let pendingAnchor, settings.layout != .vertical { return pendingAnchor }
        if settings.layout == .vertical {
            let p = min(verticalAnchor.page, book.pages.count - 1)
            return PageAnchor(pageID: book.pages[p].id, pageIndex: p, half: .full, offset: verticalAnchor.offset)
        }
        guard let part = currentView.first else { return nil }
        return PageAnchor(pageID: book.pages[part.page].id, pageIndex: part.page, half: part.half)
    }

    func savePosition() {
        guard let book, let anchor = currentAnchor() else { return }
        let last = settings.layout == .vertical ? verticalAtEnd || anchor.pageIndex >= book.pages.count - 1
            : viewIndex >= layout.views.count - 1
        store.update(book.fingerprint) { r in
            r.position = anchor
            // 끝을 한 번 본 뒤 앞으로 돌아와 읽으면 다시 "읽는 중"이다.
            r.finished = last
        }
    }

    // MARK: - 이동

    func go(toView v: Int) {
        guard !layout.views.isEmpty else { return }
        pendingVolume = nil
        pendingAnchor = nil
        viewIndex = min(max(v, 0), layout.views.count - 1)
        savePosition()
        onDisplayChange?()
    }

    /// 강조할 줄이 화면에 보이게 스크롤한다(읽기 화면이 단다). 확대했거나 세로 보기에서 줄이 화면 밖일 때.
    var revealSearchHighlight: ((SearchHighlight) -> Void)?

    /// ⌘C: 지금 보이는 쪽의 글자(대사)를 복사한다. 두 쪽이면 읽는 순서대로, 반쪽이면 그 반의 줄만.
    /// 아직 안 읽은 쪽(또는 대사 검색을 꺼 둔 경우)은 누를 때 그 쪽만 바로 읽는다. 글자가 없으면 그림으로 대신하지 않고 알린다.
    func copyText() {
        guard let book, !copyingText else { return }   // 읽는 중에 또 누르면 인식이 겹쳐 돌았다
        let parts = settings.layout == .vertical ? [PagePart(page: currentPage, half: .full)] : currentView
        guard !parts.isEmpty else { return }
        let known = pageText.pages
        let rightToLeft = settings.direction == .rightToLeft
        // 펼침면(가로로 넓은 한 장)을 통째로 보는 중이면 쪽마다 나눠 읽는다. 기준은 화면 배치와 같은 `isWide`.
        let spreads: [Int: Bool] = Dictionary(parts.map { part in
            (part.page, part.half == .full && (pipeline.knownSize(book: book, page: part.page).map(ImageGeometry.isWide) ?? false))
        }, uniquingKeysWith: { $0 || $1 })
        // 아직 안 읽었거나 읽기에 실패해 빈 쪽은 지금 읽는다(그동안 아무 반응이 없으면 연타하게 된다).
        let needsReading = parts.contains { p in !(known.indices.contains(p.page) && !(known[p.page]?.isEmpty ?? true)) }
        if needsReading { showToast(String(localized: "Pages are still being read")) }
        copyingText = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var blocks: [String] = []
            var pagesWithText: [Int] = []
            for part in parts {
                guard book.pages.indices.contains(part.page) else { continue }
                var lines = known.indices.contains(part.page) ? known[part.page] : nil
                if lines?.isEmpty ?? true { lines = PageText.lines(of: book.pages[part.page]) }
                let mine = (lines ?? []).filter { part.half == .full || SearchHighlightLayer.visible($0.box, in: part.half) != nil }
                let text = PageText.dialogue(mine, rightToLeft: rightToLeft, spread: spreads[part.page] ?? false)
                if !text.isEmpty {
                    blocks.append(text)
                    if !pagesWithText.contains(part.page) { pagesWithText.append(part.page) }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.copyingText = false
                guard self.book === book else { return }
                guard !blocks.isEmpty else {
                    NSSound.beep()
                    self.showToast(String(localized: "No text found on this page · ⇧⌘C copies the page image"))
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(blocks.joined(separator: "\n\n"), forType: .string)
                let label = pagesWithText.sorted().map { String($0 + 1) }.joined(separator: "–")
                // 0.2.3까지는 ⌘C가 그림 복사였다. 처음 한 번은 그림 복사 키를 함께 알린다.
                let hintKey = "copyText.hintShown"
                if UserDefaults.standard.bool(forKey: hintKey) {
                    self.showToast(String(localized: "Copied the text on page \(label)"))
                } else {
                    UserDefaults.standard.set(true, forKey: hintKey)
                    self.showToast(String(localized: "Copied the text on page \(label) · ⇧⌘C copies the image"), seconds: 4)
                }
            }
        }
    }
    private var copyingText = false

    /// 대사 검색 결과로 간다. 찾은 줄을 잠깐 강조하고, 세로 보기의 긴 조각이면 그 줄이 보이게 내려간다.
    func showSearchHit(_ hit: PageText.Hit) {
        guard let book, book.pages.indices.contains(hit.page) else { return }
        Self.highlightCounter += 1
        searchHighlight = hit.boxes.isEmpty ? nil
            : SearchHighlight(id: Self.highlightCounter, bookKey: book.cacheKey, page: hit.page, boxes: hit.boxes)
        // 두 쪽 스캔을 반씩 보는 중이면 찾은 줄이 있는 반으로 간다(앞 반으로만 가면 뒤 반의 줄은 안 보였다).
        if settings.layout != .vertical, let box = hit.boxes.first,
           let v = layout.views.firstIndex(where: { view in
               view.contains { $0.page == hit.page && SearchHighlightLayer.visible(box, in: $0.half) != nil }
           }) {
            go(toView: v)
        } else {
            goToPage(hit.page)
        }
        // 쪽을 바꾼 화면이 자리를 잡은 뒤, 줄이 화면 밖이면 그 줄까지 스크롤한다.
        if let h = searchHighlight { DispatchQueue.main.async { [weak self] in self?.revealSearchHighlight?(h) } }
        highlightWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.searchHighlight = nil }
        highlightWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + SearchHighlight.duration + 0.3, execute: work)
    }

    func goToPage(_ page: Int) {
        guard let book else { return }
        let p = min(max(page, 0), book.pages.count - 1)
        if settings.layout == .vertical {
            verticalAnchor = (p, 0)
            verticalAtEnd = false
            pendingAnchor = nil
            savePosition()
            onDisplayChange?()
        } else {
            go(toView: layout.viewIndex(containingPage: p))
        }
    }

    func next() {
        guard book != nil else { return }
        if settings.layout == .vertical { return }   // 세로 모드는 화면이 직접 스크롤한다
        if viewIndex < layout.views.count - 1 { go(toView: viewIndex + 1); return }
        reachedEnd()
    }

    func previous() {
        guard book != nil else { return }
        if settings.layout == .vertical { return }
        if viewIndex > 0 { go(toView: viewIndex - 1); return }
        previousVolumeHint()
    }

    /// 마지막 쪽(세로 모드에서는 맨 아래)에서 앞으로 가려 할 때.
    func reachedEnd() {
        savePosition()
        guard !isKeyRepeat else { return }
        if let nextVol = shelf?.next {
            if confirmPending(nextVol) { openVolume(nextVol, fromStart: true); return }
            showToast(String(localized: "Last page · Press again for “\(nextVol.title)”"))
        } else if let folder = shelf?.needsFolderAccess {
            if confirmPending(.folder(folder)) { askFolderAccess(folder, then: .next); return }
            showToast(String(localized: "Last page · Press again to allow folder access and open the next volume"))
        } else {
            showToast(String(localized: "This is the last page."))
        }
    }

    /// 같은 대상에 대해 두 번째 누름인지. 첫 누름이면 대기 상태로 만든다.
    /// 대기는 안내가 떠 있는 동안(2.5초)만 유효하고, 너무 빠른 연타(0.35초 이내)는 무시한다.
    private func confirmPending(_ target: VolumeRef) -> Bool {
        let elapsed = Date().timeIntervalSince(pendingSince)
        if pendingVolume == target && elapsed < 2.5 {
            if elapsed < 0.35 { return false }
            pendingVolume = nil
            return true
        }
        pendingVolume = target
        pendingSince = Date()
        return false
    }

    func reachedStartVertical() { previousVolumeHint() }

    private func previousVolumeHint() {
        guard !isKeyRepeat else { return }
        if let prev = shelf?.previous {
            if confirmPending(prev) { openVolume(prev, anchor: PageAnchor(pageID: "", pageIndex: Int.max)); return }
            showToast(String(localized: "First page · Press again for “\(prev.title)”"))
        } else if let folder = shelf?.needsFolderAccess {
            if confirmPending(.folder(folder)) { askFolderAccess(folder, then: .previous); return }
            showToast(String(localized: "First page · Press again to allow folder access and open the previous volume"))
        } else {
            showToast(String(localized: "This is the first page."))
        }
    }

    func first() { settings.layout == .vertical ? goToPage(0) : go(toView: 0) }
    func last() { settings.layout == .vertical ? goToPage(pageCount - 1) : go(toView: layout.views.count - 1) }
    func jump(_ delta: Int) { settings.layout == .vertical ? goToPage(verticalAnchor.page + delta) : go(toView: viewIndex + delta) }

    enum FollowUp { case none, next, previous }

    func nextVolume() {
        guard !isKeyRepeat else { return }
        if let v = shelf?.next { openVolume(v, fromStart: false) }
        else if let folder = shelf?.needsFolderAccess { askFolderAccess(folder, then: .next) }
        else { showToast(String(localized: "There is no next volume.")) }
    }

    func previousVolume() {
        guard !isKeyRepeat else { return }
        if let v = shelf?.previous { openVolume(v) }
        else if let folder = shelf?.needsFolderAccess { askFolderAccess(folder, then: .previous) }
        else { showToast(String(localized: "There is no previous volume.")) }
    }

    func askFolderAccess(_ folder: URL, then followUp: FollowUp = .none) {
        AccessBroker.shared.requestFolderAccess(folder, window: window) { [weak self] granted in
            guard let self, granted != nil, let book = self.book else { return }
            // 권한을 받았으니 형제 권 목록을 다시 만들고, 하려던 이동을 이어서 한다.
            guard var s = try? BookLoader.shelf(for: book.volume.fileURL, cache: self.cache) else { return }
            if let i = s.volumes.firstIndex(of: book.volume) { s.index = i }
            self.shelf = s
            switch followUp {
            case .next: if let v = s.next { self.openVolume(v, fromStart: true); return }
            case .previous: if let v = s.previous { self.openVolume(v); return }
            case .none: break
            }
            self.showToast(String(localized: "Folder access allowed. Use [ and ] to change volumes."))
        }
    }

    func updateVertical(page: Int, offset: Double, atEnd: Bool = false) {
        if page != verticalAnchor.page { pendingVolume = nil }
        verticalAnchor = (page, offset)
        verticalAtEnd = atEnd
        pendingAnchor = nil
        savePosition()
        objectWillChange.send()
    }

    // MARK: - 보기 설정

    private func change(_ edit: (inout ReaderSettings) -> Void) {
        let anchor = currentAnchor()
        let wasVertical = settings.layout == .vertical
        edit(&settings)
        if let book { store.setSettings(settings, forSeries: book.seriesKey) }
        relayout(keeping: anchor)
        if settings.layout == .vertical, !wasVertical, let a = anchor, let book {
            verticalAnchor = (a.resolve(in: book).index, 0)
            verticalAtEnd = false
            pendingAnchor = nil   // 세로에서 움직인 뒤 돌아왔을 때 예전 반쪽 위치로 튀지 않게
        }
        onDisplayChange?()
    }

    func setLayout(_ l: PageLayout) { change { $0.layout = l } }
    func setDirection(_ d: ReadingDirection) { change { $0.direction = d } }
    func toggleDirection() {
        change { $0.direction = $0.direction == .rightToLeft ? .leftToRight : .rightToLeft }
        showToast(settings.direction == .rightToLeft ? String(localized: "Reading right to left") : String(localized: "Reading left to right"))
    }
    func setDouble(_ d: ReadingDirection) { change { $0.layout = .double; $0.direction = d } }
    func toggleSplit() {
        guard settings.layout == .single else {
            showToast(String(localized: "Splitting works in single-page view (⌘1)"))
            return
        }
        AppPreferences.splitSpreads.toggle()   // 모든 창이 알림을 받아 다시 배치한다
        showToast(AppPreferences.splitSpreads ? String(localized: "Two-page scans are split into single pages")
                                     : String(localized: "Two-page scans are shown whole"))
    }
    func toggleCover() { change { $0.coverAlone.toggle() } }
    func setFit(_ f: FitMode) { change { $0.fit = f } }
    func setSharpen(_ s: SharpenLevel) {
        if s == .ai, !AIUpscaler.shared.isReady {
            // 처음 한 번 시스템 AI 모델을 받는다. 받는 동안은 글씨 선명으로 보여준다.
            AIUpscaler.shared.prepare()
            showToast(String(localized: "Downloading the AI upscale model… Sharp Text is used until it’s ready."))
        }
        let wasAI = settings.sharpen == .ai
        change { $0.sharpen = s }
        if wasAI, s != .ai { Self.releaseAIIfUnused() }
    }

    /// AI 세션(한 개에 1.5GB 넘음)을 어느 창도 AI를 안 쓰면 닫는다. AI 끄기·창 닫기·AI 아닌 시리즈로 바뀔 때.
    static func releaseAIIfUnused() {
        guard !ReaderWindowController.all.contains(where: { $0.controller.settings.sharpen == .ai }) else { return }
        AIUpscaler.shared.releaseSessions()
    }
    func cycleSharpen() {
        let next = settings.sharpen.next
        let downloading = next == .ai && !AIUpscaler.shared.isReady
        setSharpen(next)
        // AI 모델을 받기 시작했으면 그 안내(setSharpen이 띄움)를 덮지 않는다.
        if !downloading { showToast(String(localized: "Sharpen: \(settings.sharpen.title)")) }
    }
    func cycleLayout() {
        let all = PageLayout.allCases
        setLayout(all[(all.firstIndex(of: settings.layout)! + 1) % all.count])
    }

    func toggleShift() {
        guard settings.layout == .double else { return }
        let anchor = currentAnchor()
        shiftOn.toggle()
        relayout(keeping: anchor)
        onDisplayChange?()
    }

    func setEncoding(_ e: NameEncoding) {
        guard let book, let shelf else { return }
        // 이름이 바뀌면 정렬이 달라질 수 있다. 위치는 원본 바이트 id라 그대로 찾아간다.
        let anchor = currentAnchor()
        let cache = self.cache
        requestID += 1
        let request = requestID
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try BookLoader.load(book.volume, cache: cache, encoding: e) }
            DispatchQueue.main.async {
                guard request == self.requestID else { return }
                switch result {
                case .success(let reloaded):
                    // 불러오기에 성공했을 때만 저장한다(실패한 인코딩이 남아 다음부터 못 여는 일 방지).
                    self.store.update(book.fingerprint) { $0.encoding = e }
                    self.present(reloaded, shelf: shelf, rootURL: nil, bookmarkData: nil, anchor: anchor)
                case .failure(let error):
                    self.loading = false
                    self.showError(error) { [weak self] in self?.setEncoding(e) }
                }
            }
        }
    }

    // MARK: - 북마크

    func toggleBookmark() {
        guard let book, let anchor = currentAnchor() else { return }
        if settings.layout != .vertical, !bookmarksInView.isEmpty {
            for b in bookmarksInView { store.removeBookmark(b.id, in: book.fingerprint) }
            objectWillChange.send()
            showToast(String(localized: "Removed bookmark on page \(pageRangeLabel)"))
            return
        }
        let added = store.toggleBookmark(book, at: anchor)
        objectWillChange.send()
        let label = settings.layout == .vertical ? String(anchor.pageIndex + 1) : pageRangeLabel
        showToast(added ? String(localized: "Bookmarked page \(label)") : String(localized: "Removed bookmark on page \(label)"))
    }

    /// "4–5"처럼 지금 화면의 쪽 번호.
    var pageRangeLabel: String {
        let pages = Array(Set(currentView.map { $0.page + 1 })).sorted()
        return pages.map(String.init).joined(separator: "–")
    }

    func go(to bookmark: PageBookmark) {
        guard let book else { return }
        let (index, exact) = bookmark.anchor.resolve(in: book)
        if settings.layout == .vertical {
            verticalAnchor = (index, bookmark.anchor.offset)
            verticalAtEnd = false   // 맨 아래에서 북마크로 올라가도 "다 읽음"이 남아 저장되던 문제
            pendingAnchor = nil
            onDisplayChange?()
        } else {
            let part = PagePart(page: index, half: bookmark.anchor.half)
            go(toView: layout.parts.contains(part) ? layout.viewIndex(containing: part) : layout.viewIndex(containingPage: index))
        }
        if !exact { showToast(String(localized: "The page may have moved. Opened the nearest page.")) }
    }

    func stepBookmark(_ forward: Bool) {
        guard let book, !bookmarks.isEmpty else { return }
        let sorted = bookmarks.sorted { $0.anchor.resolve(in: book).index < $1.anchor.resolve(in: book).index }
        let cur = currentPage
        let target = forward ? sorted.first { $0.anchor.resolve(in: book).index > cur } ?? sorted.first
                             : sorted.last { $0.anchor.resolve(in: book).index < cur } ?? sorted.last
        if let target { go(to: target) }
    }

    func removeBookmark(_ b: PageBookmark) {
        guard let book else { return }
        store.removeBookmark(b.id, in: book.fingerprint)
        objectWillChange.send()
    }

    func removeAllBookmarks() {
        guard let book else { return }
        store.removeAllBookmarks(in: book.fingerprint)
        objectWillChange.send()
    }

    // MARK: - 자동 넘기기

    func setAutoPlay(_ on: Bool) {
        guard on != autoPlaying else { return }
        guard !on || book != nil else { return }
        autoPlaying = on
        if on {
            // 자동 넘기기 중에는 화면이 꺼지지 않게 한다.
            noSleep = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated],
                                                            reason: "Auto advance")
            showToast(settings.layout == .vertical
                      ? String(localized: "Auto scroll · \(Int(AutoPlayPreferences.speed)) pt/s · , slower . faster · Space stop")
                      : String(localized: "Auto advance · every \(Self.seconds(AutoPlayPreferences.interval)) · , slower . faster · Space stop"))
        } else {
            if let noSleep { ProcessInfo.processInfo.endActivity(noSleep) }
            noSleep = nil
            showToast(String(localized: "Auto advance stopped"))
        }
    }

    /// 쪽 넘김 간격이나 세로 속도를 바꾼다. faster면 빨라진다.
    func adjustAutoSpeed(faster: Bool) {
        if settings.layout == .vertical {
            AutoPlayPreferences.speed *= faster ? 1.25 : 0.8
            showToast(String(localized: "Auto scroll speed: \(Int(AutoPlayPreferences.speed)) pt/s"))
        } else {
            let steps: [Double] = [1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 30, 45, 60]
            let cur = AutoPlayPreferences.interval
            let next = faster ? steps.last { $0 < cur } ?? steps.first! : steps.first { $0 > cur } ?? steps.last!
            AutoPlayPreferences.interval = next
            showToast(String(localized: "Auto advance: every \(Self.seconds(next))"))
        }
    }

    static func seconds(_ s: Double) -> String {
        String(localized: "\(Int(s)) s")
    }

    /// 자동 넘기기 한 걸음(쪽 모드). 마지막 쪽이면 확인 없이 다음 권으로 이어서 가거나 멈춘다.
    func autoStep() {
        guard book != nil, !loading else { return }
        #if DEBUG
        ImagePipeline.debugLog(String(format: "%.3f autoStep", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)))
        #endif
        if viewIndex < layout.views.count - 1 { go(toView: viewIndex + 1); return }
        autoAdvanceVolume()
    }

    /// 권 끝에 닿았을 때(쪽 모드·세로 모드 공통).
    func autoAdvanceVolume() {
        savePosition()
        if AutoPlayPreferences.continueToNextVolume, let v = shelf?.next {
            openVolume(v, fromStart: true)
        } else {
            setAutoPlay(false)
            showToast(String(localized: "Auto advance reached the end"))
        }
    }

    // MARK: - 알림

    func showToast(_ text: String, seconds: Double = 2.5) {
        toast = text
        // 토스트가 유일한 안내(권 끝, 북마크, 방향 바뀜)인 경우가 많다. VoiceOver에도 읽어 준다.
        if let window {
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        toastWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// - Parameter retry: 암호 입력·폴더 권한(`ArchivePrompt`)으로 풀 수 있는 오류면, 사용자가 응한 뒤 부른다.
    func showError(_ error: Error, retry: (() -> Void)? = nil) {
        if let retry, ArchivePrompt.handle(error, window: window, retry: retry) { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Could not open")
        alert.informativeText = error.localizedDescription
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }
}
