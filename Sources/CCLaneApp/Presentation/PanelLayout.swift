import Foundation

/// 드롭다운 패널의 높이 산술과 창 맞춤 계산.
///
/// `PanelStack` 이 자식의 이상 높이를 재면, 칸마다 받을 높이와 쌓기 전체 높이는 여기서 정한다. 드롭다운
/// 창이 패널 루트보다 크면 루트가 창 가운데에 놓여 위아래에 바탕이 덮지 않는 띠가 남으므로, 창을 루트
/// 높이로 줄일 사각형도 여기서 구한다. 뷰와 창을 모르는 순수 계산이라 시험이 그대로 부른다.
enum PanelLayout {
    /// 남는 높이가 이 값 이하이면 창을 맞추지 않는다 — 반올림 차이로 창을 건드리지 않게.
    static let fitTolerance: CGFloat = 0.5

    /// 칸마다 받을 높이. 유연 칸이 없으면 이상 높이를 그대로 돌려준다. 있으면 그 칸만 나머지 칸과 간격을
    /// 뺀 남는 높이까지 받되 `minimumFlexibleHeight` 보다 낮아지지 않고, 이상 높이를 넘지 않는다.
    static func sectionHeights(ideal: [CGFloat], flexibleIndex: Int?, spacing: CGFloat, maxHeight: CGFloat,
                               minimumFlexibleHeight: CGFloat) -> [CGFloat] {
        guard let flexible = flexibleIndex, ideal.indices.contains(flexible) else { return ideal }
        var heights = ideal
        let others = ideal.enumerated().filter { $0.offset != flexible }.reduce(0) { $0 + $1.element }
        let room = maxHeight - others - gaps(count: ideal.count, spacing: spacing)
        heights[flexible] = min(ideal[flexible], max(minimumFlexibleHeight, room))
        return heights
    }

    /// 쌓기 전체 높이 — 칸 높이 합에 칸 사이 간격을 더한다.
    static func stackHeight(_ heights: [CGFloat], spacing: CGFloat) -> CGFloat {
        heights.reduce(0, +) + gaps(count: heights.count, spacing: spacing)
    }

    /// 창을 패널 루트 높이로 줄인 사각형. `window` 는 AppKit 창 좌표(아래가 원점)의 창 프레임,
    /// `layoutHeight` 는 창의 안쪽 높이, `contentHeight` 는 패널 루트 높이다. 남는 높이가
    /// `fitTolerance` 이하이면(루트가 창보다 크거나 같을 때 포함) `nil` 이다 — 창을 키우지 않는다. 남으면
    /// 위 끝(`maxY`)과 `x`·`width` 를 그대로 두고 아래 끝을 남는 높이만큼 올린다. CoreGraphics 의 기하
    /// 헬퍼 없이 `origin`·`size` 필드만 쓴다 — 이 디렉터리는 `Foundation` 만 import 한다.
    static func fittedWindowFrame(window: CGRect, layoutHeight: CGFloat, contentHeight: CGFloat) -> CGRect? {
        let excess = layoutHeight - contentHeight
        guard excess > fitTolerance else { return nil }
        return CGRect(origin: CGPoint(x: window.origin.x, y: window.origin.y + excess),
                      size: CGSize(width: window.size.width, height: window.size.height - excess))
    }

    private static func gaps(count: Int, spacing: CGFloat) -> CGFloat {
        spacing * CGFloat(max(count - 1, 0))
    }
}
