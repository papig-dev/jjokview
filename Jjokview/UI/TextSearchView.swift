import SwiftUI

/// 사이드바 "검색" 탭: 말풍선 대사로 쪽을 찾는다. 결과를 누르면 그 쪽으로 간다.
struct TextSearchView: View {
    @ObservedObject var controller: ReaderController
    @ObservedObject var index: PageTextIndexer
    let book: Book
    @FocusState private var fieldFocused: Bool
    @AppStorage(PageTextPreferences.key) private var enabled = true

    var body: some View {
        let query = controller.searchQuery
        let hits = index.search(query)
        VStack(spacing: 0) {
            field(hits)
            status
            Divider()
            if !enabled {
                placeholder(symbol: "text.magnifyingglass", title: Text("Dialogue search is off"),
                            detail: Text("Turn it on in Settings → Dialogue Search."))
            } else if index.foundNoText {
                placeholder(symbol: "text.magnifyingglass", title: Text("No text was found in this book"),
                            detail: Text("Pages with only pictures, vertical text, or text in another language can’t be searched."))
            } else if query.trimmingCharacters(in: .whitespaces).isEmpty {
                placeholder(symbol: "text.magnifyingglass", title: Text("Search the dialogue in this book"),
                            detail: Text("Speech bubbles are read on this Mac. Large sound effects and vertical text may be missed."))
            } else if hits.isEmpty {
                placeholder(symbol: "magnifyingglass", title: Text(index.isRunning ? "No matches yet" : "No matches"),
                            detail: index.isRunning ? Text("Pages are still being read") : nil)
            } else {
                results(hits)
            }
        }
        .id(book.cacheKey)   // 권이 바뀌면 결과 스크롤을 처음으로(검색어는 컨트롤러에 남는다)
        .onAppear { if controller.wantsSearchFocus { DispatchQueue.main.async(execute: takeFocus) } }
        .onChange(of: controller.wantsSearchFocus) { _, wants in if wants { takeFocus() } }
    }

    private func field(_ hits: [PageText.Hit]) -> some View {
        let query = controller.searchQuery
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search dialogue", text: $controller.searchQuery)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .disabled(!enabled)
                .onSubmit { if let first = hits.first { open(first) } }
                .onExitCommand { query.isEmpty ? controller.focusReader?() : (controller.searchQuery = "") }
            if !query.isEmpty {
                Button { controller.searchQuery = ""; fieldFocused = true } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help(Text("Clear"))
                    .accessibilityLabel(Text("Clear"))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    @ViewBuilder private var status: some View {
        if enabled, index.isRunning {
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: Double(index.done), total: Double(max(index.total, 1))).controlSize(.small)
                    .accessibilityLabel(Text("Reading text"))
                Text("Reading text… \(index.done) / \(index.total) pages")
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.horizontal, 12).padding(.bottom, 6)
        }
    }

    private func placeholder(symbol: String, title: Text, detail: Text?) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.tertiary)
            title.foregroundStyle(.secondary)
            if let detail { detail.font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func results(_ hits: [PageText.Hit]) -> some View {
        let current = Set(controller.currentView.map(\.page))
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                Text("Pages found: \(hits.count)").font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 4)
                ForEach(hits) { hit in
                    Button { open(hit) } label: { row(hit, isCurrent: current.contains(hit.page)) }
                        .buttonStyle(.plain)
                        .help(Text("Go to page \(hit.page + 1)"))
                        .accessibilityAddTraits(current.contains(hit.page) ? .isSelected : [])
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func row(_ hit: PageText.Hit, isCurrent: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            BookmarkThumbnail(controller: controller, page: hit.page)
                .frame(width: 36, height: 50)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("p. \(hit.page + 1)").font(.body.monospacedDigit())
                        .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    if hit.approximate {
                        Text("similar").font(.caption2).foregroundStyle(.secondary)
                            .help(Text("Found with one letter different. Text recognition may have misread a letter."))
                    }
                }
                Text(highlighted(hit)).font(.caption).lineLimit(3)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(isCurrent ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
    }

    private func highlighted(_ hit: PageText.Hit) -> AttributedString {
        var a = AttributedString(hit.snippet)
        let count = a.characters.count
        guard hit.highlight.lowerBound >= 0, hit.highlight.upperBound <= count, !hit.highlight.isEmpty else { return a }
        let s = a.characters.index(a.startIndex, offsetBy: hit.highlight.lowerBound)
        let e = a.characters.index(a.startIndex, offsetBy: hit.highlight.upperBound)
        a[s..<e].font = .caption.bold()
        a[s..<e].foregroundColor = .accentColor
        return a
    }

    private func takeFocus() {
        fieldFocused = true
        controller.wantsSearchFocus = false
    }

    private func open(_ hit: PageText.Hit) {
        controller.showSearchHit(hit)
        controller.focusReader?()
    }
}
