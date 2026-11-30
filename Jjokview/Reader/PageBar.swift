import SwiftUI

/// 쪽 막대 표시 상태. 마우스가 읽기 화면 아래쪽에 오면 보이고, 잠시 가만히 있으면 숨는다.
final class PageBarModel: ObservableObject {
    @Published var visible = false
    @Published var dragging = false
    var hovering = false   // 마우스가 막대 위에 있으면 숨기지 않는다(숨은 자리 클릭이 쪽 넘김이 되지 않게)
    private var hideWork: DispatchWorkItem?

    func show() {
        if !visible { visible = true }
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.dragging, !self.hovering else { return }
            self.visible = false
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: w)
    }

    func hideSoon() { show() }   // 끌기를 마친 뒤 같은 시간만큼 두고 숨는다
}

/// 읽기 화면 아래 쪽 막대: 끌면 그 쪽의 썸네일을 미리 보여주고, 놓으면 이동한다.
/// 오른쪽→왼쪽 책은 막대도 오른쪽이 1쪽이다.
struct PageBar: View {
    @ObservedObject var controller: ReaderController
    @ObservedObject var model: PageBarModel
    @State private var value: Double = 0
    private var target: Int { min(max(Int(value.rounded()), 0), max(controller.pageCount - 1, 0)) }

    var body: some View {
        let count = controller.pageCount
        let rtl = controller.settings.direction == .rightToLeft && controller.settings.layout != .vertical
        let shown = controller.hasBook && count > 1 && (model.visible || model.dragging)
        VStack(spacing: 6) {
            Spacer(minLength: 0)
            if model.dragging, controller.book != nil {
                VStack(spacing: 4) {
                    BookmarkThumbnail(controller: controller, page: target)
                        .frame(width: 96, height: 134)
                    Text(verbatim: "\(target + 1)").font(.caption.monospacedDigit().bold())
                }
                .padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
            HStack(spacing: 10) {
                Text(controller.pageLabel).font(.caption.monospacedDigit()).frame(minWidth: 64, alignment: .leading)
                // step을 주면 쪽마다 눈금 점이 찍혀 긴 책에서 빽빽해진다. 값은 반올림해서 쓴다.
                Slider(value: $value, in: 0...Double(max(count - 1, 1))) { editing in
                    model.dragging = editing
                    if editing {
                        model.show()
                    } else {
                        // 클릭만 하고 놓으면 그대로 둔다(쪽 나누기 뒷 반쪽·세로 위치가 쪽 맨 앞으로 튀지 않게).
                        if target != controller.currentPage { controller.goToPage(target) }
                        controller.focusReader?()
                        model.hideSoon()
                    }
                }
                .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
                .overlay(alignment: .topLeading) { bookmarkTicks(count: count, rtl: rtl) }
                .help(Text("Drag to jump to a page"))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .onHover { inside in
                model.hovering = inside
                if !inside, shown { model.hideSoon() }   // 벗어나면 그때부터 다시 잰다
            }
        }
        .frame(maxWidth: 560)
        .padding(.bottom, 14)
        .opacity(shown ? 1 : 0)
        .animation(.easeInOut(duration: 0.15), value: shown)
        .onAppear { value = Double(controller.currentPage) }
        .onChange(of: controller.currentPage) { _, p in if !model.dragging { value = Double(p) } }
        .onChange(of: controller.book?.fingerprint) { _, _ in value = Double(controller.currentPage) }
    }

    /// 북마크가 있는 쪽 위치에 작은 눈금. 슬라이더 손잡이 반지름만큼 양끝을 비운다(대략 맞춤).
    private func bookmarkTicks(count: Int, rtl: Bool) -> some View {
        GeometryReader { geo in
            let inset: CGFloat = 10
            let span = max(geo.size.width - inset * 2, 1)
            let pages = Set(controller.bookmarks.map(\.anchor.pageIndex)).filter { $0 < count }
            ForEach(Array(pages), id: \.self) { p in
                let frac = count > 1 ? CGFloat(p) / CGFloat(count - 1) : 0
                let x = inset + (rtl ? 1 - frac : frac) * span
                Capsule().fill(Color.accentColor)
                    .frame(width: 3, height: 7)
                    .position(x: x, y: 1)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
