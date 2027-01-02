import AppKit
import CCLaneKit
import SwiftUI

// 메뉴바 씬의 내용. 이 파일의 뷰는 **관찰만** 한다 — `EngineState` 와 동작 위임을 받은 그대로
// 읽고 부를 뿐 어떤 상태도 선언하지 않는다. 씬의 내용은 메뉴가 열릴 때만 만들어지므로, 여기
// 선언한 상태가 엔진·타이머를 붙들면 그 수명이 메뉴 표시에 묶인다.
//
// 상단바 라벨은 링과 글자를 함께 그린 비템플릿 이미지 한 장이다 — 메뉴바에서 SwiftUI 의 글자 색과 일반
// 심볼은 색을 잃고 비템플릿 이미지만 색을 지킨다. 이미지는 `drawingHandler` 로 만들어 그리는 순간의
// 외관(라이트·다크)에 맞춰 `labelColor` 같은 동적 색이 풀리므로, 글자를 이미지에 싣고도 모드에 적응한다.

// MARK: - 상단바 라벨

/// 상단바 라벨. 폭 판정과 「색 없이 구분」 설정은 AppKit 쪽에서 읽어 제목 모델에 넘긴다.
struct MenuBarLabel: View {
    let state: EngineState

    var body: some View {
        let title = state.menuBarTitle(
            now: Date(),
            differentiateWithoutColor: NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor,
            fits: MenuBarMetrics.fits)
        Image(nsImage: MenuBarArtwork.title(title))
            .accessibilityLabel(title.accessibilityLabel)
    }
}

/// 제목의 치수. 내용 폭 상한은 링 16 + 간격 4 + 글자 폭에 건다 — 버튼의 안쪽 여백은 시스템의 것이라
/// 상한에 넣지 않는다.
@MainActor
enum MenuBarMetrics {
    static let contentWidthLimit: CGFloat = 184
    static let ringSize: CGFloat = 16
    static let ringSpacing: CGFloat = 4
    static let height: CGFloat = 18

    /// 라벨 글자 — 네이티브 메뉴바 글자와 같은 크기의 일반 가중치 고정폭 숫자 글꼴. 30초 틱마다 숫자가
    /// 바뀌어도 폭이 흔들리지 않는다.
    static var font: NSFont {
        .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
    }

    /// 상한 안에 드는가. 제목 모델은 리셋 요일을 떼기 전에 폭을 묻는다.
    static func fits(_ text: String) -> Bool {
        ringSize + ringSpacing + width(of: text) <= contentWidthLimit
    }

    static func width(of text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }
}

/// 단계 색. 라이트에서는 흰 바탕 위 대비 4.5:1 이상인 짙은 변형(초록 약 5.1:1, 주황 약 4.8:1, 빨강 약
/// 4.9:1), 다크에서는 밝은 시스템 색이다. 어느 외관으로 풀릴지는 그리는 순간의 외관이 정하므로 메뉴바
/// 버튼과 드롭다운이 각자 자기 외관으로 같은 값을 쓴다.
@MainActor
enum TierPalette {
    static let normal = dynamic(light: 0x1A7F37, dark: 0x30D158)
    static let elevated = dynamic(light: 0xB85604, dark: 0xFF9F0A)
    static let critical = dynamic(light: 0xD9261E, dark: 0xFF453A)

    static func color(_ tier: UsageTier) -> NSColor {
        switch tier {
        case .normal: return normal
        case .elevated: return elevated
        case .critical: return critical
        }
    }

    /// 막대와 링 같은 채움·선의 단계 색. 글자가 아니라 대비 문턱이 없으므로 밝은 시스템 색을 그대로 쓴다
    /// — 짙은 글자 변형을 칠하면 반투명 메뉴 바탕 위에서 패널 전체가 탁해진다.
    static func fill(_ tier: UsageTier) -> NSColor {
        switch tier {
        case .normal: return .systemGreen
        case .elevated: return .systemOrange
        case .critical: return .systemRed
        }
    }

    private static func dynamic(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return rgb(isDark ? dark : light)
        }
    }

    private static func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// 라벨 이미지를 그린다. 제목이 바뀔 때만 다시 만들고 마지막 이미지를 지닌다 — 30초 틱마다 다시 그리지
/// 않고, 외관이 바뀌면 같은 이미지의 그리기 핸들러가 새 외관으로 다시 불린다.
@MainActor
enum MenuBarArtwork {
    private static var last: (title: MenuBarTitle, image: NSImage)?

    /// 높이 18 의 비템플릿 이미지. 왼쪽에 12 pt 링, 오른쪽에 세 토막의 글자 — 표지는 기본 글자색, 값은
    /// 단계 색, 공백 두 칸 뒤의 리셋은 기본 글자색 불투명도 0.72 다. 글자 조립과 색 해소는 핸들러 안에서 한다 —
    /// 핸들러는 그리는 외관이 현재 외관인 채로 불리므로 거기서 만든 동적 색은 그 외관으로 풀린다.
    static func title(_ title: MenuBarTitle) -> NSImage {
        if let last, last.title == title { return last.image }
        let textSize = attributedText(title).size()
        let size = NSSize(width: MenuBarMetrics.ringSize + MenuBarMetrics.ringSpacing + ceil(textSize.width),
                          height: MenuBarMetrics.height)
        let image = NSImage(size: size, flipped: false) { rect in
            drawRing(title.ring, tone: title.tone,
                     center: NSPoint(x: MenuBarMetrics.ringSize / 2, y: rect.midY))
            attributedText(title).draw(at: NSPoint(x: MenuBarMetrics.ringSize + MenuBarMetrics.ringSpacing,
                                                   y: (rect.height - textSize.height) / 2))
            return true
        }
        image.isTemplate = false
        last = (title, image)
        return image
    }

    /// 세 토막의 글자. 폭을 잴 때와 그릴 때 같은 조립을 쓴다.
    private static func attributedText(_ title: MenuBarTitle) -> NSAttributedString {
        let font = MenuBarMetrics.font
        let text = NSMutableAttributedString()
        if let prefix = title.prefix {
            text.append(NSAttributedString(string: "\(prefix) ",
                                           attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        }
        let valueColor = title.tone.map(TierPalette.color) ?? NSColor.labelColor
        text.append(NSAttributedString(string: title.value, attributes: [.font: font, .foregroundColor: valueColor]))
        if let reset = title.reset {
            text.append(NSAttributedString(
                string: "  \(reset)",
                attributes: [.font: font, .foregroundColor: NSColor.labelColor.withAlphaComponent(0.72)]))
        }
        return text
    }

    /// 12 pt 링. 바탕 고리는 기본 글자색 불투명도 0.25 의 선 1.75, 사용률 호는 단계 색의 선 2.0 으로
    /// 12시 방향에서 시계 방향, 최소 8°. 모름은 보조 글자색의 점선 고리, 리셋 경과·반환 중은 바탕 고리만이고
    /// 그때 단계 색이 있으면(반환 발행 지연) 바탕 고리를 그 색으로 그린다.
    private static func drawRing(_ ring: MenuBarTitle.Ring, tone: UsageTier?, center: NSPoint) {
        let radius: CGFloat = 6
        let base = NSBezierPath()
        base.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        base.lineWidth = 1.75
        switch ring {
        case .unknown:
            base.setLineDash([2, 1.5], count: 2, phase: 0)
            NSColor.secondaryLabelColor.setStroke()
            base.stroke()
        case .baseline:
            (tone.map(TierPalette.fill) ?? NSColor.labelColor.withAlphaComponent(0.25)).setStroke()
            base.stroke()
        case .utilization(let utilization):
            NSColor.labelColor.withAlphaComponent(0.25).setStroke()
            base.stroke()
            let clamped = min(max(utilization, 0), 1)
            guard clamped > 0 else { break }
            let sweep = max(clamped * 360, 8)
            let arc = NSBezierPath()
            // AppKit 의 각도는 반시계가 양이다. 12시(90°)에서 시계 방향으로 sweep 만큼 돈다.
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - sweep, clockwise: true)
            arc.lineWidth = 2.0
            arc.lineCapStyle = .round
            (tone.map(TierPalette.fill) ?? NSColor.labelColor).setStroke()
            arc.stroke()
        }
    }
}

// MARK: - 드롭다운

/// 드롭다운의 치수와 색 토큰.
@MainActor
enum MenuTokens {
    static let width: CGFloat = 320
    static let horizontalInset: CGFloat = 12
    static let topInset: CGFloat = 10
    static let bottomInset: CGFloat = 8
    static let sectionSpacing: CGFloat = 10
    static let cardSpacing: CGFloat = 6
    static let cardRadius: CGFloat = 12
    static let cardPadding: CGFloat = 10
    /// 계정 카드는 여럿이 쌓이므로 위아래를 더 조인다.
    static let accountCardPadding = EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10)
    /// 드롭다운 창이 화면 위아래 끝에 붙지 않게 남기는 여유.
    static let screenMargin: CGFloat = 16
    /// 화면이 아무리 낮아도 계정 목록에 남기는 최소 높이 — 카드 두 장 남짓.
    static let minimumAccountListHeight: CGFloat = 150

    static func barTrack(_ contrast: ColorSchemeContrast) -> Color {
        Color.primary.opacity(contrast == .increased ? 0.22 : 0.10)
    }

    /// 패널 바탕을 받치는 층. 메뉴바 창의 기본 재질은 투명도가 높아 뒤의 어두운 창이 비쳐 패널이 탁한
    /// 회색이 되므로, 창 바탕색을 반쯤 덮어 재질의 흐림은 살리고 밝기를 끌어올린다.
    static func panelLift(_ scheme: ColorScheme) -> Color {
        Color(nsColor: .windowBackgroundColor).opacity(scheme == .dark ? 0.3 : 0.5)
    }

    /// 카드 채움 — 바탕보다 밝게 띄운다. 라이트에서 검정을 깔면 반투명 메뉴 바탕 위에 회색이 한 겹 더
    /// 쌓여 패널 전체가 탁해지므로 흰색을 채우고, 다크에서는 기본 글자색(흰색)을 옅게 깐다.
    static func cardFill(_ scheme: ColorScheme, _ contrast: ColorSchemeContrast) -> Color {
        if scheme == .dark {
            return Color.primary.opacity(contrast == .increased ? 0.11 : 0.07)
        }
        return Color.white.opacity(contrast == .increased ? 0.85 : 0.5)
    }

    /// 카드 테두리 — 0.5 pt 의 옅은 선.
    static func cardStroke(_ scheme: ColorScheme, _ contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased { return Color.primary.opacity(0.28) }
        return Color.primary.opacity(scheme == .dark ? 0.12 : 0.07)
    }

    static func tierColor(_ tier: UsageTier) -> Color {
        Color(nsColor: TierPalette.color(tier))
    }

    static func tierFill(_ tier: UsageTier) -> Color {
        Color(nsColor: TierPalette.fill(tier))
    }

    static var green: Color { tierColor(.normal) }
    static var orange: Color { tierColor(.elevated) }
    static var red: Color { tierColor(.critical) }
    static let gray = Color(nsColor: .systemGray)
}

/// 둥근 카드 — 채움과 0.5 pt 테두리, 반지름 12. `tint` 가 있으면 그 색의 0.10 채움과 0.30 테두리다.
struct CardStyle: ViewModifier {
    var tint: Color?
    var padding = EdgeInsets(top: MenuTokens.cardPadding, leading: MenuTokens.cardPadding,
                             bottom: MenuTokens.cardPadding, trailing: MenuTokens.cardPadding)
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: MenuTokens.cardRadius, style: .continuous)
        content
            .padding(padding)
            .background(tint?.opacity(0.10) ?? MenuTokens.cardFill(scheme, contrast), in: shape)
            .overlay(shape.strokeBorder(tint?.opacity(0.30) ?? MenuTokens.cardStroke(scheme, contrast), lineWidth: 0.5))
    }
}

extension View {
    func card(tint: Color? = nil, padding: CGFloat = MenuTokens.cardPadding) -> some View {
        modifier(CardStyle(tint: tint, padding: EdgeInsets(top: padding, leading: padding,
                                                           bottom: padding, trailing: padding)))
    }

    func card(tint: Color? = nil, padding: EdgeInsets) -> some View {
        modifier(CardStyle(tint: tint, padding: padding))
    }
}

/// `PanelStack` 에서 화면에 남는 높이만 받는 절을 표시한다.
private struct FlexibleSection: LayoutValueKey {
    static let defaultValue = false
}

/// 드롭다운의 세로 쌓기. 표시된 절(계정 목록)을 뺀 나머지는 제 높이를 다 갖고, 표시된 절은 화면에 남는
/// 높이까지만 받는다 — 넘치면 그 안의 스크롤이 나머지를 맡는다. 스크롤을 정하는 것이 계정 개수가 아니라
/// 화면 높이라서, 계정이 적어도 화면이 낮으면 스크롤하고 계정이 많아도 화면이 높으면 다 보인다. 상태를
/// 두지 않고 배치 계산만으로 정한다. 칸 높이와 전체 높이의 산술은 `PanelLayout` 이 한다.
struct PanelStack: Layout {
    var spacing: CGFloat
    /// 이 쌓기 전체가 넘지 말아야 할 높이.
    var maxHeight: CGFloat
    /// 화면이 아무리 낮아도 표시된 절에 남기는 높이.
    var minimumFlexibleHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let heights = heights(subviews, width: proposal.width)
        let width = proposal.width
            ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return CGSize(width: width, height: PanelLayout.stackHeight(heights, spacing: spacing))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (subview, height) in zip(subviews, heights(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height + spacing
        }
    }

    private func heights(_ subviews: Subviews, width: CGFloat?) -> [CGFloat] {
        let ideal = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        return PanelLayout.sectionHeights(ideal: ideal,
                                          flexibleIndex: subviews.firstIndex(where: { $0[FlexibleSection.self] }),
                                          spacing: spacing, maxHeight: maxHeight,
                                          minimumFlexibleHeight: minimumFlexibleHeight)
    }
}

/// 드롭다운 창을 패널 루트 높이로 줄이는 배경 뷰. 패널 루트의 배경으로 붙어 루트와 같은 크기를 받으므로
/// 이 뷰의 높이가 루트 높이다. 창의 안쪽 높이가 그보다 크면 루트가 창 가운데에 놓여 위아래에 바탕이 덮지
/// 않는 띠가 남으므로, 창의 위 끝을 그대로 두고 아래 끝을 올린다. 창을 키우지는 않는다.
private struct PanelWindowFitter: NSViewRepresentable {
    func makeNSView(context: Context) -> FitterView { FitterView() }

    func updateNSView(_ nsView: FitterView, context: Context) {
        nsView.scheduleFit()
    }

    final class FitterView: NSView {
        /// 직전에 맞춘 (창 높이, 루트 높이). 같은 조합은 다시 맞추지 않는다 — 시스템이 창 크기를 되돌릴 때
        /// 서로 고치는 반복을 막는다.
        private var lastFit: (window: CGFloat, root: CGFloat)?
        private var fitScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleFit()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            scheduleFit()
        }

        /// 다음 메인 루프 차례에 맞춘다 — 레이아웃 도중에 창 크기를 바꾸지 않는다.
        func scheduleFit() {
            guard !fitScheduled else { return }
            fitScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fitScheduled = false
                self.fit()
            }
        }

        private func fit() {
            guard let window, let contentView = window.contentView else { return }
            let root = bounds.height
            guard root > 0 else { return }
            let windowHeight = window.frame.height
            if let lastFit, lastFit.window == windowHeight, lastFit.root == root { return }
            lastFit = (windowHeight, root)
            let insets = contentView.safeAreaInsets
            let layoutHeight = contentView.bounds.height - insets.top - insets.bottom
            guard let frame = PanelLayout.fittedWindowFrame(window: window.frame, layoutHeight: layoutHeight,
                                                            contentHeight: root) else { return }
            window.setFrame(frame, display: true)
        }
    }
}

struct MenuContentView: View {
    let state: EngineState
    let actions: any MenuActions
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // 남은 시간과 `n분 전 갱신` 은 드롭다운이 열린 동안 틱 사이에도 1분마다 움직인다.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            PanelStack(spacing: MenuTokens.sectionSpacing, maxHeight: panelHeightLimit,
                       minimumFlexibleHeight: MenuTokens.minimumAccountListHeight) {
                MenuHeaderView(state: state, now: now)
                systemNotices
                if let borrow = state.borrow {
                    BorrowCardView(borrow: borrow, now: now)
                }
                AutoSwapStatusView(state: state, actions: actions)
                if !state.allMenuNotices.isEmpty {
                    RecentNoticesView(notices: state.visibleMenuNotices, overflow: state.hiddenMenuNoticeCount)
                }
                accounts(now: now)
                footer
            }
            .padding(.horizontal, MenuTokens.horizontalInset)
            .padding(.top, MenuTokens.topInset)
            .padding(.bottom, MenuTokens.bottomInset)
            .frame(width: MenuTokens.width)
            .background(PanelWindowFitter())
            .background(MenuTokens.panelLift(scheme).ignoresSafeArea())
        }
    }

    /// 쌓기가 넘지 말아야 할 높이 — 메뉴바 아래 화면 높이에서 창의 위아래 안쪽 여백과 여유를 뺀다.
    private var panelHeightLimit: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 800
        return screen - MenuTokens.topInset - MenuTokens.bottomInset - MenuTokens.screenMargin
    }

    /// 시스템 안내 — 조건과 동작은 그대로이고, 낡은 사용량 안내 하나가 더해졌다.
    @ViewBuilder
    private var systemNotices: some View {
        if state.notifications.showsDeniedBanner {
            NoticeBanner(text: NotificationGate.deniedBannerText, buttonTitle: "시스템 설정 열기") {
                actions.openNotificationSettings()
            }
        }
        if state.notifications.phase == .priming {
            NoticeBanner(text: state.notifications.primingMessage, buttonTitle: "알림 허용") {
                actions.acceptNotificationPriming()
            }
        }
        if state.keychain == .locked {
            NoticeBanner(text: "키체인이 잠겨 있습니다. 잠금이 풀릴 때까지 자격증명 작업을 하지 않습니다.",
                         symbol: "lock.fill")
        }
        if let problem = state.publishAgentProblem {
            NoticeBanner(text: problem)
        }
        if state.showsStaleUsageNotice {
            NoticeBanner(text: EngineState.staleUsageNoticeText)
        }
        if let problem = state.configProblem {
            NoticeBanner(text: problem)
        }
        if let problem = state.stateProblem {
            NoticeBanner(text: problem)
        }
        if let problem = state.laneProblem {
            NoticeBanner(text: problem, symbol: "bolt.slash.fill")
        }
    }

    @ViewBuilder
    private func accounts(now: Date) -> some View {
        if state.rows.isEmpty {
            EmptyAccountsView()
        } else {
            let interactive = state.interactiveRow
            let mode = state.interactiveCardMode
            if interactive != nil || mode != .gauges {
                InteractiveSectionView(interactiveID: state.interactiveAccountID, row: interactive, mode: mode,
                                       donorRow: state.donorRow, now: now, ccCmds: state.ccCmds, actions: actions)
            }
            let ordered = state.orderedAccountRows
            if !ordered.isEmpty {
                VStack(alignment: .leading, spacing: MenuTokens.cardSpacing) {
                    HStack {
                        SectionTitle(AccountPresentation.accountSectionTitle(state.accountSort))
                        Spacer()
                        AccountSortMenu(current: state.accountSort, actions: actions)
                    }
                    ScrollView {
                        accountList(ordered, now: now)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                .layoutValue(key: FlexibleSection.self, value: true)
            }
        }
    }

    private func accountList(_ rows: [AccountRow], now: Date) -> some View {
        VStack(alignment: .leading, spacing: MenuTokens.cardSpacing) {
            ForEach(rows) { row in
                let donorDescription = state.borrow.flatMap {
                    row.id == $0.donorID ? AccountPresentation.donorDescription($0) : nil
                }
                AccountCardView(row: row, now: now, ccCmds: state.ccCmds, donorDescription: donorDescription,
                                accent: donorDescription != nil, actions: actions)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            if state.hiddenAccountCount > 0 {
                SettingsLink {
                    Text("숨긴 계정 \(state.hiddenAccountCount)개")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .focusable(false)
            }
            HStack {
                SettingsLink { Text("설정\u{2026}") }
                    .focusable(false)
                AccountRegistrationButton(title: "계정 추가\u{2026}")
                Spacer()
                Button("종료") { actions.quit() }
                    .focusable(false)
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .buttonStyle(.borderless)
            .padding(.top, 2)
        }
    }
}

/// 절 이름 — 11 pt semibold 보조 색.
struct SectionTitle: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 2)
    }
}

/// 머리말 — 두 줄. 윗줄은 앱 이름, 갱신 표지, 설정 톱니이고 아랫줄은 상태 점과 상태 글자다. 아래에 구분선.
struct MenuHeaderView: View {
    let state: EngineState
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("cc-lane")
                        .font(.system(size: 13, weight: .semibold))
                    HStack(spacing: 6) {
                        Circle()
                            .fill(healthColor)
                            .frame(width: 8, height: 8)
                        Text(healthText)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let mark = AccountPresentation.updateMark(lastTickAt: state.lastTickAt, now: now) {
                    Text(mark.text)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(mark.isStale ? MenuTokens.orange : Color.secondary)
                }
                SettingsLink {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                // 드롭다운의 단추는 포커스를 받지 않는다 — 창이 열리면 첫 단추가 키보드 포커스를 받아 파란
                // 테두리가 그려진다. 부모의 `focusEffectDisabled()` 로는 이 창에서 지워지지 않았다.
                .focusable(false)
                .help("설정")
            }
            .padding(.horizontal, 2)
            Divider()
        }
    }

    private var healthColor: Color {
        switch state.health {
        case .ok: return MenuTokens.green
        case .usageUnknown: return MenuTokens.gray
        case .degraded: return MenuTokens.orange
        }
    }

    private var healthText: String {
        switch state.health {
        case .ok: return "정상"
        case .usageUnknown: return "사용량을 알 수 없음"
        case .degraded: return "저하"
        }
    }
}

/// 시스템 안내 한 장 — 12 pt 심볼, 11 pt 글자, 있으면 작은 단추. 주황 카드다.
struct NoticeBanner: View {
    let text: String
    var symbol = "exclamationmark.triangle.fill"
    var buttonTitle: String?
    var action: () -> Void = {}

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundStyle(MenuTokens.orange)
            Text(text)
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let buttonTitle {
                Button(buttonTitle, action: action)
                    .controlSize(.small)
                    .focusable(false)
            }
        }
        .card(tint: MenuTokens.orange)
    }
}

/// 자동 스왑 상태 줄. 래치가 걸려 있을 때만 해제 단추가 보이고, 단추는 확인 대화상자를 거친다.
struct AutoSwapStatusView: View {
    let state: EngineState
    let actions: any MenuActions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: state.latch != nil ? "pause.circle.fill" : "arrow.left.arrow.right.circle")
                .font(.system(size: 12))
                .foregroundStyle(state.latch != nil ? MenuTokens.red : Color.secondary)
            Text(state.autoSwapStatusText)
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let latch = state.latch {
                Button("정지 해제\u{2026}") { actions.releaseLatch(incident: latch.id) }
                    .controlSize(.small)
                    .focusable(false)
            }
        }
        .padding(.horizontal, 2)
    }
}

/// 차용 카드. 상태만 보이고 차용을 바꾸는 단추는 두지 않는다 — 차용은 CLI 동사만 한다.
struct BorrowCardView: View {
    let borrow: BorrowDisplay
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(lanePair)
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.14), in: Capsule())
            }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if borrow.stage == .borrowed, borrow.exhausted {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "hourglass")
                            .font(.system(size: 11))
                        Text("더 빌릴 계정이 없어 이 차용을 유지합니다")
                            .font(.system(size: 11))
                    }
                    .foregroundStyle(MenuTokens.orange)
                }
            }
            .padding(.leading, 26)
        }
        .card(tint: tint)
        .accessibilityElement(children: .combine)
    }

    private var lane: String { AccountPresentation.laneLabel }
    private var donor: String { AccountPresentation.abbreviatedDonorID(borrow.donorID) }

    private var lanePair: String {
        switch borrow.stage {
        case .borrowing, .borrowed: return "\(lane) \u{2192} \(donor)"
        case .returning: return "\(lane) \u{2190} \(donor)"
        }
    }

    private var symbol: String {
        switch borrow.stage {
        case .borrowing, .borrowed: return "arrow.triangle.swap"
        case .returning: return borrow.publishOverdue ? "exclamationmark.triangle.fill" : "arrow.uturn.backward.circle.fill"
        }
    }

    private var tint: Color {
        switch borrow.stage {
        case .borrowing: return .accentColor
        case .borrowed: return borrow.exhausted ? MenuTokens.orange : .accentColor
        case .returning: return borrow.publishOverdue ? MenuTokens.orange : .secondary
        }
    }

    private var title: String {
        switch borrow.stage {
        case .borrowing: return "차용 시작 중"
        case .borrowed: return "차용 중"
        case .returning: return borrow.publishOverdue ? "반환이 확인되지 않음" : "반환 중"
        }
    }

    private var lines: [String] {
        switch borrow.stage {
        case .borrowing:
            return ["기증 계정으로 옮기는 중입니다"]
        case .borrowed:
            var lines = [AccountPresentation.homeResetLine(borrow, now: now)]
            if let since = borrow.since {
                lines.append("시작 \(AccountPresentation.absoluteResetText(since, now: now))")
            }
            return lines
        case .returning:
            if borrow.publishOverdue {
                return ["반환 발행이 늦어지고 있습니다.", "사용량 발행기(LaunchAgent)가 도는지 확인하세요."]
            }
            var lines = ["홈 계정으로 되돌리는 중입니다"]
            if let at = borrow.homeResetsAt, at > now {
                lines.append(AccountPresentation.homeResetLine(borrow, now: now))
            }
            return lines
        }
    }
}

/// 최근 알림 — 최신 셋과 `외 n건`. 닫기 단추는 없다.
struct RecentNoticesView: View {
    let notices: [MenuNotice]
    let overflow: Int

    var body: some View {
        VStack(alignment: .leading, spacing: MenuTokens.cardSpacing) {
            HStack {
                SectionTitle("최근 알림")
                Spacer()
                if overflow > 0 {
                    Text("외 \(overflow)건")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 2)
                }
            }
            ForEach(notices) { notice in
                NoticeRow(notice: notice)
                    .card(padding: 8)
            }
        }
    }
}

struct NoticeRow: View {
    let notice: MenuNotice

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol.name)
                .font(.system(size: 12))
                .foregroundStyle(symbol.color)
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title)
                    .font(.system(size: 12, weight: .semibold))
                if let body = notice.body {
                    Text(body)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            Text(notice.postedAt, format: .dateTime.hour().minute())
                .font(.system(size: 10))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        let time = notice.postedAt.formatted(.dateTime.hour().minute())
        if let body = notice.body { return "\(notice.title), \(body), \(time)" }
        return "\(notice.title), \(time)"
    }

    private var symbol: (name: String, color: Color) {
        switch notice.kind {
        case .borrowed, .chained: return ("arrow.triangle.swap", .accentColor)
        case .returned: return ("arrow.uturn.backward.circle.fill", .secondary)
        case .exhausted: return ("hourglass", MenuTokens.orange)
        case .safeIdle: return ("pause.circle.fill", MenuTokens.orange)
        case .refused: return ("hand.raised.fill", .secondary)
        case .slotDisposition, .publishOverdue, .stalled: return ("exclamationmark.triangle.fill", MenuTokens.orange)
        case .recordCorrupt: return ("xmark.octagon.fill", MenuTokens.red)
        case .wiringUnavailable: return ("bolt.slash.fill", .secondary)
        case .swapApplied: return ("arrow.left.arrow.right.circle.fill", .accentColor)
        case .swapProblem, .swapDelayed: return ("exclamationmark.triangle.fill", MenuTokens.orange)
        case .latched: return ("pause.circle.fill", MenuTokens.red)
        case .latchReleased: return ("play.circle.fill", .secondary)
        case .swapHeld, .noticesDropped: return ("info.circle", .secondary)
        case .storeUnwritable: return ("externaldrive.badge.exclamationmark", MenuTokens.orange)
        case .runtimeUnavailable: return ("bolt.slash.fill", MenuTokens.orange)
        case .tickSilent: return ("clock.badge.exclamationmark", MenuTokens.orange)
        case .accountMoveApproval: return ("person.badge.key.fill", MenuTokens.orange)
        }
    }
}

/// 대화형 절 — 카드 위에 절 이름. 차용이 없으면 계정 카드, 차용 중에는 막대 없이 차용 사실만.
struct InteractiveSectionView: View {
    let interactiveID: String
    let row: AccountRow?
    let mode: InteractiveCardMode
    let donorRow: AccountRow?
    let now: Date
    /// cc-cmds 상태 판정. 없는 기기이면 대여 줄과 리셋권 종류 꼬리를 그리지 않는다.
    let ccCmds: CCCmdsPresence
    var actions: (any MenuActions)?

    var body: some View {
        VStack(alignment: .leading, spacing: MenuTokens.cardSpacing) {
            SectionTitle("대화형")
            switch mode {
            case .gauges:
                if let row {
                    AccountCardView(row: row, now: now, ccCmds: ccCmds, accent: true, actions: actions,
                                    suppressesRunnerLine: !lendingLines.isEmpty)
                    if !lendingLines.isEmpty {
                        LendingLinesView(lines: lendingLines)
                            .padding(.horizontal, MenuTokens.accountCardPadding.leading)
                    }
                }
            case .borrowed(let donorID):
                borrowedCard(badge: "차용 중", badgeColor: .accentColor, lines: [
                    "지금 \(donorID) 계정으로 동작합니다",
                    donorRow == nil ? "\(donorID) 사용량을 읽지 못했습니다" : "사용량은 아래 \(donorID) 카드에 있습니다",
                ])
            case .returning:
                borrowedCard(badge: "반환 중", badgeColor: .secondary, lines: [
                    "홈 계정으로 되돌리는 중입니다",
                    "반환이 끝나면 \(interactiveID) 사용량이 다시 보입니다",
                ])
            }
        }
    }

    /// 대화형 행의 대여 줄. 행이 없거나 cc-cmds 가 없는 기기이면 그리지 않는다.
    private var lendingLines: [LendingLine] {
        AccountPresentation.lendingLines(row: row, ccCmds: ccCmds, now: now)
    }

    private func borrowedCard(badge: String, badgeColor: Color, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                AccountAvatar(id: interactiveID, accent: true)
                Text(interactiveID)
                    .font(.system(size: 13, weight: .semibold))
                Badge(text: badge, color: badgeColor)
                Spacer()
            }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                if !lendingLines.isEmpty {
                    LendingLinesView(lines: lendingLines)
                }
            }
            .padding(.leading, 30)
        }
        .card()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(borrowedAccessibilityText)
    }

    private var borrowedAccessibilityText: String {
        var text = AccountPresentation.interactiveCardAccessibilityLabel(interactiveID: interactiveID, mode: mode) ?? ""
        if !lendingLines.isEmpty { text += ". " + LendingLinesView.accessibilityText(lendingLines) }
        return text
    }
}

/// 대여 상태 줄 — 11 pt 보조 글자, 경고 줄은 주황. 조작 없이 읽기만 한다.
struct LendingLinesView: View {
    let lines: [LendingLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line.text)
                    .font(.system(size: 11))
                    .foregroundStyle(line.isWarning ? MenuTokens.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityText(lines))
    }

    static func accessibilityText(_ lines: [LendingLine]) -> String {
        lines.map { $0.isWarning ? "경고, \($0.text)" : $0.text }.joined(separator: ". ")
    }
}

/// 이름 뒤 배지 — 10 pt semibold 캡슐.
struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }
}

/// 계정 이름 앞의 원 아바타 — 원(기본 22 pt) 안에 id 의 앞 두 글자. 대화형·기증자는 강조 색, 나머지는 보조
/// 색이다.
struct AccountAvatar: View {
    let id: String
    let accent: Bool
    var size: CGFloat = 22

    var body: some View {
        Text(String(id.prefix(2)))
            .font(.system(size: size * 0.41, weight: .bold, design: .rounded))
            .foregroundStyle(accent ? Color.accentColor : Color.secondary)
            .frame(width: size, height: size)
            .background(accent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07), in: Circle())
            .accessibilityHidden(true)
    }
}

/// 계정 카드 — 아바타와 이름 줄, 창 줄 둘, 사용량 조회가 실패했으면 그 사유 줄, 조회가 멈췄으면 그 아래 재개 안내
/// 줄, 키체인 거부로 읽기를 보류했으면 그 아래 보류 줄과 다시 읽기 버튼. 하나의 접근성 요소다. 여럿이 쌓이므로 아바타·간격·여백을 대화형 카드보다 조여 낮게 둔다.
struct AccountCardView: View {
    let row: AccountRow
    let now: Date
    /// cc-cmds 상태 판정. 리셋권 메뉴의 종류 이름에 넘긴다.
    let ccCmds: CCCmdsPresence
    /// 기증자 카드일 때의 설명. 배지 `기증 중` 과 함께 보인다.
    var donorDescription: String?
    /// 아바타를 강조 색으로 — 대화형 계정과 기증자.
    var accent = false
    /// 리셋권 메뉴와 다시 읽기 버튼의 동작. `nil` 이면 둘을 그리지 않는다.
    var actions: (any MenuActions)?
    /// 실행 수 줄을 끈다. 대여 요약 줄이 그 밑에 그려지는 대화형 구역 카드만 켠다 — 같은 라우터 부여를 두 줄이 두 번 센다.
    var suppressesRunnerLine = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 7) {
                AccountAvatar(id: row.id, accent: accent, size: 18)
                Text(row.id)
                    .font(.system(size: 13, weight: .semibold))
                if let exhaustedUntil = row.usage.exhaustedUntilEpoch, exhaustedUntil > now.timeIntervalSince1970 {
                    Badge(text: "소진", color: MenuTokens.red)
                        .help("\(AccountPresentation.absoluteResetText(Date(timeIntervalSince1970: exhaustedUntil), now: now))까지 소진")
                }
                if donorDescription != nil {
                    Badge(text: "기증 중", color: .accentColor)
                }
                ForEach(row.resetPassBadges, id: \.self) { badge in
                    Badge(text: badge.rawValue, color: badge == .pressNow ? MenuTokens.red : MenuTokens.orange)
                }
                Spacer(minLength: 8)
                if let description = AccountPresentation.cardDescription(row: row,
                                                                         donorDescription: donorDescription) {
                    Text(description)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if row.usagePending {
                Text(AccountPresentation.usagePendingText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(AccountPresentation.visibleWindows(row.usage), id: \.self) { span in
                        UsageWindowRow(span: span, reading: AccountPresentation.reading(row.usage, span),
                                       note: AccountPresentation.windowNote(row.usage, span), now: now)
                    }
                }
            }
            if let line = AccountPresentation.collectionFailureLine(row.usage) {
                HStack(spacing: 0) {
                    Text(line.title)
                    Spacer(minLength: 6)
                    if let reason = line.reason { Text(reason) }
                }
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                if let hint = line.hint {
                    Text(hint)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if let line = AccountPresentation.readSuspensionLine(row, now: now) {
                HStack(spacing: 6) {
                    Text(line.text)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    // 버튼이 없을 때도 자리를 남겨 다시 읽는 동안 카드 높이가 그대로다.
                    if line.offersRetry, actions != nil {
                        readRetryButton
                    } else {
                        readRetryButton.hidden()
                    }
                }
                .font(.system(size: 11))
            }
            if let line = AccountPresentation.runnerLine(row: row, suppressed: suppressesRunnerLine) {
                Text(line)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            if row.resetPassLine != nil || actions != nil {
                HStack(spacing: 6) {
                    if let line = row.resetPassLine {
                        Text(line)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    if let actions {
                        ResetPassMenu(row: row, ccCmds: ccCmds, actions: actions)
                    }
                }
            }
        }
        .card(padding: MenuTokens.accountCardPadding)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAction(named: "리셋권 추가") {
            guard let actions, actions.resetPassMenuEnabled else { return }
            actions.addResetPass(account: row.id)
        }
        .accessibilityAction(named: Text(AccountPresentation.readRetryTitle)) {
            guard AccountPresentation.readSuspensionLine(row, now: now)?.offersRetry == true else { return }
            actions?.retryRead(account: row.id)
        }
    }

    private var readRetryButton: some View {
        Button(AccountPresentation.readRetryTitle) { actions?.retryRead(account: row.id) }
            .buttonStyle(.borderless)
            .foregroundStyle(.primary)
            .focusable(false)
            .fixedSize()
    }

    private var accessibilityText: String {
        var text = AccountPresentation.accountCardAccessibilityLabel(row: row, now: now,
                                                                     donorDescription: donorDescription,
                                                                     suppressesRunnerLine: suppressesRunnerLine)
        if let line = row.resetPassLine { text += " \(line)." }
        if !row.resetPassBadges.isEmpty { text += " \(row.resetPassBadges.map(\.rawValue).joined(separator: ", "))." }
        return text
    }
}

/// 계정 카드의 `리셋권` 메뉴 — 추가와, 보유 리셋권마다 사용 표시·종류 지정·삭제. 기록 경로를 풀지 못했으면
/// 꺼진다. 쓴 결과는 다음 틱이 보인다.
struct ResetPassMenu: View {
    let row: AccountRow
    /// cc-cmds 상태 판정. 종류 단추와 보유 항목 제목의 종류 이름에 넘긴다.
    let ccCmds: CCCmdsPresence
    let actions: any MenuActions

    private static let kinds: [ResetPassKind] = [.both, .fiveHour]

    var body: some View {
        Menu("리셋권") {
            Button("추가\u{2026}") { actions.addResetPass(account: row.id) }
            if !row.resetPassesHeld.isEmpty { Divider() }
            ForEach(row.resetPassesHeld, id: \.id) { pass in
                Menu(title(pass)) {
                    Button("사용 표시") { actions.useResetPass(account: row.id, passID: pass.id) }
                    Menu("종류 지정") {
                        ForEach(Self.kinds, id: \.rawValue) { kind in
                            Button(ResetPassPresentation.kindText(kind, ccCmds: ccCmds)) {
                                actions.setResetPassKind(passID: pass.id, kind: kind)
                            }
                            .disabled(kind == pass.kind)
                        }
                    }
                    Button("삭제", role: .destructive) { actions.removeResetPass(passID: pass.id) }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.system(size: 11))
        .disabled(!actions.resetPassMenuEnabled)
        .focusable(false)
    }

    private func title(_ pass: ResetPass) -> String {
        let expiry = ResetPassPresentation.stamp(pass.expiresAtEpoch, calendar: .autoupdatingCurrent)
        return "\(pass.id) \u{00B7} \(ResetPassPresentation.kindText(pass.kind, ccCmds: ccCmds)) \u{00B7} 만료 \(expiry)"
    }
}

/// 계정 절 머리의 `정렬` 메뉴 — 정렬 기준 넷 가운데 하나를 고르고, 지금 기준에 체크가 붙는다.
struct AccountSortMenu: View {
    let current: AccountSortOrder
    let actions: any MenuActions

    var body: some View {
        Menu("정렬") {
            Picker("정렬", selection: Binding(
                get: { current },
                set: { actions.setAccountSort($0) })) {
                ForEach(AccountSortOrder.allCases, id: \.self) { order in
                    Text(order.menuTitle).tag(order)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.system(size: 11))
        .focusable(false)
        .accessibilityLabel("계정 정렬 기준")
        .accessibilityValue(current.menuTitle)
    }
}

/// 창 줄 — 창 이름(32) · 막대(가변) · 퍼센트(40, 단계 색) · 단계 심볼 자리(12) · 남은 시간(76). 막대에는 창 경과
/// 표지가 겹치고, 예상 소진이 리셋보다 이르면 줄 아래 막대 열 왼쪽 끝에 그 시각이 보인다. 문구가 있으면 막대
/// 오른쪽 세 열의 자리에 문구 하나를 보인다.
struct UsageWindowRow: View {
    let span: UsageWindowSpan
    let reading: WindowReading
    let note: WindowNote?
    let now: Date
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    /// 창 이름 열의 폭과 열 사이 간격. 예상 소진 줄이 막대 열의 왼쪽 끝에 맞추는 데 쓴다.
    private static let nameWidth: CGFloat = 32
    private static let columnSpacing: CGFloat = 6
    private static let percentWidth: CGFloat = 40
    private static let symbolWidth: CGFloat = 12
    private static let countdownWidth: CGFloat = 76
    /// 문구 열의 폭 — 막대 오른쪽 세 열과 그 사이 간격을 합친 값이라 문구가 있는 줄의 막대 폭이 다른 줄과 같다.
    private static let noteWidth = percentWidth + columnSpacing + symbolWidth + columnSpacing + countdownWidth

    var body: some View {
        let pace = AccountPresentation.windowPace(reading, span: span, now: now)
        VStack(alignment: .leading, spacing: 1) {
            columns(pace: pace)
            if let paceText = AccountPresentation.paceText(pace, now: now) {
                Text(paceText)
                    .font(.system(size: 11))
                    .foregroundStyle(MenuTokens.orange)
                    .padding(.leading, Self.nameWidth + Self.columnSpacing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func columns(pace: WindowPace) -> some View {
        HStack(spacing: Self.columnSpacing) {
            Text(span.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: Self.nameWidth, alignment: .leading)
            UsageBarView(reading: reading, marker: pace.elapsedFraction)
                .frame(maxWidth: .infinity)
            if let note {
                noteColumn(note)
            } else {
                percentLabel
                    .frame(width: Self.percentWidth, alignment: .trailing)
                tierSymbol
                    .frame(width: Self.symbolWidth)
                Text(AccountPresentation.countdownText(reading, now: now))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: Self.countdownWidth, alignment: .trailing)
                    .help(resetHelp)
            }
        }
    }

    /// 막대 오른쪽의 문구. 숨긴 퍼센트 글자가 줄 높이를 잡아 카드 높이가 다른 카드와 같다.
    private func noteColumn(_ note: WindowNote) -> some View {
        ZStack(alignment: .trailing) {
            percentLabel.hidden()
            Text(note.text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: Self.noteWidth, alignment: .trailing)
        .contentShape(Rectangle())
        .help(note.help)
    }

    private var percentLabel: some View {
        Text(AccountPresentation.percentText(reading))
            .font(.system(size: 13, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(percentColor)
    }

    /// 퍼센트는 창의 단계 색이고, 모름·리셋 경과는 보조 색이다.
    private var percentColor: Color {
        guard let tier = AccountPresentation.tier(reading) else { return .secondary }
        return MenuTokens.tierColor(tier)
    }

    /// 위험은 채운 느낌표, 경고는 「색 없이 구분」이 켜졌을 때만 윤곽 느낌표다.
    @ViewBuilder
    private var tierSymbol: some View {
        switch AccountPresentation.tier(reading) {
        case .critical:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(MenuTokens.red)
        case .elevated where differentiateWithoutColor:
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 10))
                .foregroundStyle(MenuTokens.orange)
        default:
            Color.clear
        }
    }

    private var resetHelp: String {
        guard case .known(_, let resetsAtEpoch) = reading, let resetsAtEpoch else { return "" }
        return "리셋 \(AccountPresentation.absoluteResetText(Date(timeIntervalSince1970: resetsAtEpoch), now: now))"
    }
}

/// 높이 6 의 막대. 모름은 바탕 위 점선 테두리, 리셋 경과는 바탕만이다. `marker` 가 있으면 그 비율 위치에 창 경과
/// 표지(폭 1, 막대보다 위아래로 2 씩 긴 세로 선, 반투명 기본 전경색)를 겹친다.
struct UsageBarView: View {
    let reading: WindowReading
    var marker: Double? = nil
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(MenuTokens.barTrack(contrast))
                if case .unknown = reading {
                    Capsule()
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                        .foregroundStyle(Color.secondary.opacity(0.5))
                }
                if let utilization = reading.knownUtilization {
                    Capsule()
                        .fill(MenuTokens.tierFill(UsageTier(utilization: utilization)))
                        .frame(width: Self.fillWidth(utilization, total: geometry.size.width))
                }
            }
            // 겹침은 막대의 크기를 바꾸지 않아, 표지가 막대 위아래로 튀어나와도 막대 자리는 그대로다.
            .overlay(alignment: .leading) {
                if let marker {
                    Rectangle()
                        .fill(Color.primary.opacity(0.55))
                        .frame(width: Self.markerWidth, height: Self.height + 2 * Self.markerOverhang)
                        .offset(x: Self.markerOffset(marker, total: geometry.size.width))
                }
            }
        }
        .frame(height: Self.height)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: reading)
        .accessibilityHidden(true)
    }

    static let height: CGFloat = 6
    static let markerWidth: CGFloat = 1
    static let markerOverhang: CGFloat = 2

    /// 표지 선의 왼쪽 끝. 선의 가운데가 `폭 × marker` 에 오고, 막대 밖으로 나가지 않는다.
    static func markerOffset(_ marker: Double, total: CGFloat) -> CGFloat {
        let center = CGFloat(min(max(marker, 0), 1)) * total
        return min(max(center - markerWidth / 2, 0), max(total - markerWidth, 0))
    }

    /// 채움 폭. 0 보다 크면 최소 3 pt, 1.0 이상이면 가득 찬다.
    static func fillWidth(_ utilization: Double, total: CGFloat) -> CGFloat {
        let clamped = min(max(utilization, 0), 1)
        if clamped >= 1 { return total }
        if clamped <= 0 { return 0 }
        return max(3, CGFloat(clamped) * total)
    }
}

/// 계정이 하나도 없을 때 대화형 카드와 계정 자리를 대신하는 카드.
struct EmptyAccountsView: View {
    var body: some View {
        VStack(spacing: 8) {
            Circle()
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [3, 2.5]))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
            Text("표시할 계정이 없습니다")
                .font(.system(size: 13, weight: .medium))
            Text("계정을 등록하면 여기에 사용량이 보입니다")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            AccountRegistrationButton(title: "계정 등록\u{2026}")
                .controlSize(.small)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, minHeight: 96)
        .card()
    }
}

// MARK: - 설정 창

/// 설정 창이 여는 프로젝트 주소.
enum ProjectLinks {
    static let repository = URL(string: "https://github.com/Nharu/cc-lane")!
    static let sponsor = URL(string: "https://github.com/sponsors/Nharu")!
}

/// 설정 창 — 계정별 「메뉴에 표시」 토글과 프로젝트 링크. 토글 값은 드롭다운에 그 계정 카드를 보이는지다.
struct SettingsView: View {
    let state: EngineState
    let actions: any MenuActions

    var body: some View {
        Form {
            Section {
                if state.rows.isEmpty {
                    Text("표시할 계정이 없습니다")
                        .foregroundStyle(.secondary)
                }
                ForEach(state.rows) { row in
                    Toggle(row.id, isOn: Binding(
                        get: { row.showsInMenuBar },
                        set: { actions.setShowInMenuBar($0, slug: row.id) }))
                }
            } header: {
                Text("메뉴에 표시")
            } footer: {
                Text("켜진 계정의 카드만 드롭다운에 보입니다. 대화형 계정과 차용 중인 기증 계정은 늘 보입니다.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Link("GitHub 저장소", destination: ProjectLinks.repository)
                Link("프로젝트 후원하기", destination: ProjectLinks.sponsor)
            } header: {
                Text("프로젝트")
            } footer: {
                Text("후원은 선택이며, 후원 여부에 따라 달라지는 기능은 없습니다.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 360)
        .padding()
    }
}
