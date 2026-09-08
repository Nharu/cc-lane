import Testing
import Foundation
@testable import CCLaneKit

/// `BytePosition` 접속자 계약.
///
/// 이 두 접속자가 존재하는 이유는 `firstDivergenceOffset`이 인덱스가 아니라 `0...count`의
/// **위치**라서, 호출자가 경계 확인 없이 첨자 접근하면 끝점에서 트랩하기 때문이다. 접속자는
/// 생산자의 계약을 신뢰하지 않고 스스로 경계를 확인한다.
struct CanonJSONBytePositionTests {
    private static let buffer = Data("0123456789".utf8)

    /// T6 — 끝점에서만 `nil`이다.
    ///
    /// 끝점 비대칭은 의도다 — 잘린 자격증명 파일에서 유용한 것은 잘린 자리의 바이트(존재하지
    /// 않는다)가 아니라 잘리기 직전의 문맥이고, 그쪽은 `divergenceContext`가 준다.
    @Test func divergenceByteIsNilAtEndpointOnly() {
        let spaced = Data("ab cd".utf8)
        #expect(BytePosition(2).divergenceByte(in: spaced) == 0x20)
        #expect(BytePosition(0).divergenceByte(in: spaced) == 0x61)
        #expect(BytePosition(4).divergenceByte(in: spaced) == 0x64)
        // 끝점 — 마지막 바이트 **뒤**의 위치라 읽을 바이트가 없다.
        #expect(BytePosition(spaced.count).divergenceByte(in: spaced) == nil)
        // 계약이 깨진 오프셋에도 트랩하지 않는다.
        #expect(BytePosition(spaced.count + 5).divergenceByte(in: spaced) == nil)
        #expect(BytePosition(-1).divergenceByte(in: spaced) == nil)
        #expect(BytePosition(0).divergenceByte(in: Data()) == nil)
    }

    /// T7 — 양 끝 클램프와 **각 경우의 `offsetInWindow`**.
    ///
    /// `offsetInWindow`를 함께 단언하는 것이 load-bearing이다. 창만 보면 그 값을 클램프 여부와
    /// 무관하게 `radius`로 하드코딩한 구현이 통과하는데, 그러면 왼쪽이 잘린 창에서 운영자가
    /// 엉뚱한 바이트를 가리키게 된다.
    @Test func divergenceContextClampsAtBothEnds() {
        // radius가 버퍼보다 크다 — 전체 창, 오프셋은 그대로.
        let wide = BytePosition(4).divergenceContext(in: Self.buffer, radius: 100)
        #expect(wide.window == Self.buffer)
        #expect(wide.offsetInWindow == 4)

        // 좁은 창 — 양쪽 1바이트.
        let narrow = BytePosition(4).divergenceContext(in: Self.buffer, radius: 1)
        #expect(narrow.window == Data("345".utf8))
        #expect(narrow.offsetInWindow == 1)

        // radius 0 — 그 바이트 하나.
        let point = BytePosition(4).divergenceContext(in: Self.buffer, radius: 0)
        #expect(point.window == Data("4".utf8))
        #expect(point.offsetInWindow == 0)

        // 왼쪽 클램프 — `offsetInWindow`가 radius가 아니라 실제 잘린 폭을 반영한다.
        let left = BytePosition(0).divergenceContext(in: Self.buffer, radius: 3)
        #expect(left.window == Data("0123".utf8))
        #expect(left.offsetInWindow == 0)

        // 끝점 — 창은 왼쪽 문맥만 담고 `offsetInWindow`가 창 끝을 가리킨다.
        let endpoint = BytePosition(Self.buffer.count).divergenceContext(in: Self.buffer, radius: 3)
        #expect(endpoint.window == Data("789".utf8))
        #expect(endpoint.offsetInWindow == 3)
        #expect(endpoint.offsetInWindow == endpoint.window.count)

        // 빈 버퍼와 계약 밖 오프셋에서도 트랩하지 않는다.
        let empty = BytePosition(0).divergenceContext(in: Data(), radius: 4)
        #expect(empty.window.isEmpty)
        #expect(empty.offsetInWindow == 0)
        // 계약 밖 오프셋은 `0...count`로 클램프되므로 끝점과 같은 창이 나온다.
        let outOfRange = BytePosition(99).divergenceContext(in: Self.buffer, radius: 2)
        #expect(outOfRange.window == Data("89".utf8))
        #expect(outOfRange.offsetInWindow == 2)
    }

    /// T14 — `startIndex ≠ 0`인 `Data` 슬라이스에서 접속자가 **올바른** 바이트를 낸다.
    ///
    /// 이 테스트가 필요한 이유는 파괴 변이가 **무음**이기 때문이다. 접속자 본문에서
    /// `buffer.startIndex +` 항을 빼면 `offset >= startIndex`인 자리에서 트랩 없이 틀린 바이트가
    /// 조용히 반환된다(트랩은 `offset < startIndex`에서만 난다). 다른 픽스처가 전부 0-기반인 한
    /// 그 변이는 나머지 테스트를 모두 초록으로 통과한다.
    ///
    /// 그래서 오프셋을 `startIndex`보다 **크게** 고른다 — 작게 고르면 트랩 모드만 시험하게 되고,
    /// 정작 잡아야 할 무음 모드가 시험되지 않는다.
    @Test func divergenceAccessorsSurviveNonZeroStartIndex() {
        let full = Data("PAD.abcdefghij".utf8)
        let slice = full.dropFirst(4)

        // 공허 방지 가드 — 슬라이스가 실제로 재기반되지 않았고 오프셋이 `startIndex`보다 커야
        // 무음 모드를 시험한다.
        #expect(slice.startIndex == 4)
        #expect(slice.count == 10)

        // 정답은 슬라이스의 5번째 바이트 `f`다. `startIndex`를 빼먹은 구현은 `full[5]` = `b`를
        // 조용히 반환한다.
        #expect(BytePosition(5).divergenceByte(in: slice) == UInt8(ascii: "f"))
        #expect(BytePosition(0).divergenceByte(in: slice) == UInt8(ascii: "a"))
        #expect(BytePosition(slice.count).divergenceByte(in: slice) == nil)

        let context = BytePosition(5).divergenceContext(in: slice, radius: 2)
        #expect(context.window == Data("defgh".utf8))
        #expect(context.offsetInWindow == 2)
    }

    /// 리포트가 싣는 위치로 접속자를 실제로 부르는 end-to-end 한 줄. 접속자가 리포트와 무관하게
    /// 혼자 옳은 것으로는 부족하다 — 생산자가 싣는 값이 그 버퍼의 위치여야 한다.
    @Test func reportOffsetFeedsTheAccessors() {
        let original = Data(#"{ "a": 1 }"#.utf8)
        let report = CanonJSON.roundTripCheck(original, .compact)

        // 공허 방지 가드 — 발산이 실제로 나야 오프셋이 실린다.
        #expect(!report.identical)
        guard let position = report.firstDivergenceOffset else {
            Issue.record("발산 리포트에 오프셋이 없다")
            return
        }
        // 첫 불일치는 인덱스 1의 공백이다(compact 재방출에는 그 공백이 없다).
        #expect(position.byteOffset == 1)
        #expect(position.divergenceByte(in: original) == 0x20)
        let context = position.divergenceContext(in: original, radius: 1)
        #expect(context.window == Data("{ \"".utf8))
        #expect(context.offsetInWindow == 1)
    }
}
