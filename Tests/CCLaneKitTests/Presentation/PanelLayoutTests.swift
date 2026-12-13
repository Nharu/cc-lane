import Testing
import Foundation

// 드롭다운 패널의 높이 산술과 창 맞춤 계산. 패널 높이는 내용 높이를 넘지 않아야 하고, 창 맞춤은 창이 패널
// 루트보다 클 때만 위 끝을 지킨 채 창을 줄인다.
@Suite(.offPool) struct PanelLayoutTests {
    private static let spacing: CGFloat = 10
    private static let minimumFlexible: CGFloat = 150

    private static func heights(_ ideal: [CGFloat], flexible: Int?, maxHeight: CGFloat) -> [CGFloat] {
        PanelLayout.sectionHeights(ideal: ideal, flexibleIndex: flexible, spacing: spacing, maxHeight: maxHeight,
                                   minimumFlexibleHeight: minimumFlexible)
    }

    /// 시험 타깃은 CoreGraphics 의 기하 헬퍼를 import 하지 않으므로 필드로 사각형을 만든다.
    private static func rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(origin: CGPoint(x: x, y: y), size: CGSize(width: width, height: height))
    }

    /// 유연 칸이 없으면 이상 높이 그대로이고, 전체 높이는 합에 칸 사이 간격을 더한 값이다.
    @Test func withoutFlexibleSectionHeightsAreIdeal() {
        let ideal: [CGFloat] = [40, 80, 30]
        #expect(Self.heights(ideal, flexible: nil, maxHeight: 50) == ideal)
        #expect(PanelLayout.stackHeight(ideal, spacing: Self.spacing) == 170)
        #expect(PanelLayout.stackHeight([42], spacing: Self.spacing) == 42)
        #expect(PanelLayout.stackHeight([], spacing: Self.spacing) == 0)
    }

    /// 화면 한도가 넉넉하면 유연 칸은 이상 높이를 받는다 — 짧은 내용에서 패널이 내용보다 커지지 않는다.
    @Test func roomyLimitGivesFlexibleSectionItsIdealHeight() {
        let ideal: [CGFloat] = [40, 82, 30]
        let heights = Self.heights(ideal, flexible: 1, maxHeight: 1000)
        #expect(heights == ideal)
        #expect(PanelLayout.stackHeight(heights, spacing: Self.spacing) == 172)
    }

    /// 화면 한도가 좁으면 유연 칸은 남는 높이까지 줄되 최소 높이 아래로 내려가지 않고, 그 값이 이상 높이보다
    /// 크면 이상 높이를 받는다.
    @Test func tightLimitShrinksFlexibleSectionWithinItsFloor() {
        // 남는 높이 = 600 − (40 + 30) − 20 = 510.
        #expect(Self.heights([40, 900, 30], flexible: 1, maxHeight: 600) == [40, 510, 30])
        // 남는 높이 = 200 − 70 − 20 = 110 이 최소 150 보다 낮다.
        #expect(Self.heights([40, 900, 30], flexible: 1, maxHeight: 200) == [40, 150, 30])
        // 최소 150 이 이상 높이 120 보다 크면 이상 높이.
        #expect(Self.heights([40, 120, 30], flexible: 1, maxHeight: 200) == [40, 120, 30])
    }

    /// 어떤 입력에서도 쌓기 높이는 이상 높이로 쌓은 높이를 넘지 않는다.
    @Test func stackNeverExceedsIdealStack() {
        let ideals: [[CGFloat]] = [[], [60], [40, 82, 30], [40, 900, 30], [0, 0, 0], [120, 16, 300, 44], [10, 20]]
        let limits: [CGFloat] = [0, 50, 150, 200, 600, 1000, 5000]
        for ideal in ideals {
            let idealStack = PanelLayout.stackHeight(ideal, spacing: Self.spacing)
            let flexibles: [Int?] = [nil] + ideal.indices.map { $0 }
            for flexible in flexibles {
                for limit in limits {
                    let heights = Self.heights(ideal, flexible: flexible, maxHeight: limit)
                    #expect(heights.count == ideal.count)
                    #expect(PanelLayout.stackHeight(heights, spacing: Self.spacing) <= idealStack,
                            "ideal=\(ideal) flexible=\(String(describing: flexible)) limit=\(limit)")
                }
            }
        }
    }

    /// 창이 루트보다 크면 위 끝·왼쪽 끝·폭을 지킨 채 남는 높이만큼 줄여, 맞춘 뒤 안쪽 높이가 루트 높이가 된다.
    @Test func fittedFrameKeepsTopEdgeAndRemovesExcess() throws {
        let window = Self.rect(x: 1200, y: 400, width: 320, height: 330)
        // 안쪽 높이 300(제목 띠 30 을 뺀 값), 루트 높이 190 → 남는 높이 110.
        let fitted = try #require(PanelLayout.fittedWindowFrame(window: window, layoutHeight: 300, contentHeight: 190))
        #expect(fitted.origin.y + fitted.size.height == window.origin.y + window.size.height)
        #expect(fitted.origin.x == window.origin.x)
        #expect(fitted.size.width == window.size.width)
        #expect(fitted.size.height == 220)
        #expect(300 - (window.size.height - fitted.size.height) == 190)
    }

    /// 남는 높이가 0.5 이하이거나 루트가 창보다 크면 맞추지 않는다 — 창을 키우지 않는다.
    @Test func fittedFrameIsNilWithoutExcess() {
        let window = Self.rect(x: 0, y: 0, width: 320, height: 300)
        #expect(PanelLayout.fittedWindowFrame(window: window, layoutHeight: 300, contentHeight: 300) == nil)
        #expect(PanelLayout.fittedWindowFrame(window: window, layoutHeight: 300, contentHeight: 299.5) == nil)
        #expect(PanelLayout.fittedWindowFrame(window: window, layoutHeight: 300, contentHeight: 299.6) == nil)
        #expect(PanelLayout.fittedWindowFrame(window: window, layoutHeight: 300, contentHeight: 400) == nil)
        #expect(PanelLayout.fittedWindowFrame(window: window, layoutHeight: 300, contentHeight: 299.4) != nil)
    }
}
