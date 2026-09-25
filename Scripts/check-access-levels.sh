#!/bin/bash
# 엔진 모듈의 공개 표면을 0으로 고정한다.
#
# `CCLaneKit` 는 이 저장소 안에서만 소비된다 — 밖으로 나가는 API 가 없으므로 `public` 은
# 표면을 넓히기만 하고 아무도 쓰지 않는다. 넓은 표면은 리뷰 대상이 되고, 되돌리려면
# 소비자를 다 찾아야 하므로 되돌리기 어려워진다. 그래서 "쓰지 않으니 좁힌다"가 아니라
# "좁은 것이 기본이고 넓히려면 이 검사를 고쳐야 한다"로 방향을 뒤집는다.
#
# 허용되는 예외는 **버전 심벌 파일 하나**뿐이다. 그 심벌은 패키지를 링크하는 쪽이
# 빌드된 판본을 확인하는 용도라 모듈 밖에서 읽혀야 한다.
#
# 모듈 안에서 모듈을 부르는 것은 확대 사유가 아니다 — `internal` 이 이미 모듈 전체 범위다.
# 테스트 타깃은 별개 모듈이고 이 저장소는 `@testable import` 를 쓰지 않으므로, 테스트가
# 직접 부르는 심벌의 하한은 `internal` 이 아니라 `package` 다. `package` 는 `public` 보다
# 좁으므로 이 검사에 걸리지 않는다.
#
# 종료 코드: 0=공개 표면 없음 / 1=위반 발견 또는 배선 실패.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/.."
SRC="$ROOT/Sources/CCLaneKit"

# 스캔한 `.swift` 파일 수의 바닥.
#
# `[ -d "$SRC" ]` 는 **빈 디렉터리도 통과시킨다.** 경로가 바뀌거나 소스가 옮겨지면 `find` 가
# 아무것도 내지 않고 위반 0 으로 「PASS」가 인쇄된다 — 배선 실패가 초록으로 보고되는 것이며,
# 이 부류에서 가장 조용한 실패다. 같은 저장소의 `SourceInvariantTests` 가 이미 같은 이유로
# `files.count >= 10` 바닥을 두고 「아무것도 읽지 않은 통과」라고 이름 붙여 두었다.
#
# 값은 이 모듈의 실제 파일 수보다 넉넉히 낮게 잡는다 — 이 검사가 재려는 것은 「파일이 몇 개인가」가
# 아니라 「스캔이 대상에 닿았는가」이므로, 파일을 정당하게 지우는 커밋을 막아선 안 된다.
MIN_SCANNED=10

# 버전 심벌 파일 — 이 목록에 파일을 더하는 것은 공개 표면을 넓히는 결정이므로
# 리뷰에서 눈에 띄도록 여기 한 곳에만 적는다.
VERSION_SYMBOL_FILE="$SRC/CCLaneKit.swift"

if [ ! -d "$SRC" ]; then
    echo "check-access-levels: $SRC 가 없습니다 — 배선 실패" >&2
    exit 1
fi

# 선언 자리의 `public`·`open` 을 본다. `grep -E`·`sed -E` 만 쓴다.
#
# **술어는 줄 머리 고정이 아니라 토큰 경계 + 선언 키워드다.** 앞선 판본은 줄 첫머리에서
# 수식어를 열거한 뒤 `public` 을 요구했고, 그 형태는 두 부류를 통째로 통과시켰다.
#   · 줄 안쪽의 선언 — `enum R { public static let s = R() }` 처럼 한 줄 타입 본문 안의 `public`.
#     버전 심벌 파일 자신이 이 형태라 이 저장소에서 관용이다.
#   · 목록에 없거나 괄호가 붙은 수식어·속성 — `nonisolated(unsafe) public let …`·
#     `required public init()`·`unowned(unsafe) public var …`·그리고 인자 안에 `)` 가 있는
#     `@available(*, message: "use load()") public func …`. 열거는 늘 한 칸 모자란다.
# 줄 머리 고정이 주던 것은 「산문 속 public 을 세지 않음」이었고, 그 역할은 이제 뒤따르는
# **선언 키워드 요구**와 아래 주석·문자열 제거가 맡는다. `public` 과 키워드 사이에는 수식어·
# 속성이 몇 개든 올 수 있다(`public static func`·`public nonisolated(unsafe) var`).
DECL_RE='(^|[^A-Za-z0-9_])(public|open)(\([a-z]+\))?[[:space:]]+((@[A-Za-z_][A-Za-z0-9_]*(\([^)]*\))?|[a-z]+(\([a-z]+\))?)[[:space:]]+)*(func|var|let|class|struct|enum|protocol|init|subscript|typealias|actor|extension|case|macro|associatedtype|operator|precedencegroup|import|static|final|override|required|convenience|nonisolated|mutating|indirect|dynamic|lazy|weak|unowned)([^A-Za-z0-9_]|$)'

# 판정 전에 문자열 리터럴의 내용, 줄 끝 `//` 주석, 줄 전체 주석(`//`·`///`·블록 주석 본문의
# `*`)을 지운다. 토큰 경계 술어는 줄 안쪽을 보므로, 지우지 않으면 주석 속 산문의 `public func`
# 가 위반으로 세어진다. 문자열을 먼저 지우는 이유는 URL 속 `//` 가 주석 제거를 앞당기지 않게
# 하기 위해서다. 줄 수는 바꾸지 않으므로 `grep -n` 의 줄 번호는 원본과 같다.
strip_comments_and_strings() {
    sed -E \
        -e 's/"([^"\\]|\\.)*"/""/g' \
        -e 's#^[[:space:]]*(//|/?\*).*$##' \
        -e 's#/\*.*\*/##g' \
        -e 's#//.*$##'
}

decl_hits() {
    strip_comments_and_strings | grep -nE "$DECL_RE"
}

# 술어 자기 점검. 정규식이 바뀌거나 이 셸의 `grep -E` 가 다르게 해석하면, 위반을 하나도 잡지
# 못하는 술어가 「위반 0건」으로 PASS 를 인쇄한다 — 스캔 바닥과 같은 부류의 조용한 실패다.
# 표본 하나라도 기대와 어긋나면 배선 실패로 끝낸다.
SELFTEST_FAIL=0
must_hit() {
    if ! printf '%s\n' "$1" | decl_hits >/dev/null; then
        echo "check-access-levels: 자기 점검 실패 — 잡아야 할 표본을 놓쳤습니다: $1" >&2
        SELFTEST_FAIL=1
    fi
}
must_miss() {
    if printf '%s\n' "$1" | decl_hits >/dev/null; then
        echo "check-access-levels: 자기 점검 실패 — 잡으면 안 될 표본을 잡았습니다: $1" >&2
        SELFTEST_FAIL=1
    fi
}
must_hit 'public func f() {}'
must_hit 'enum R { public static let s = R() }'
must_hit 'nonisolated(unsafe) public let c = C()'
must_hit 'required public init() {}'
must_hit 'unowned(unsafe) public var p: N'
must_hit '@available(*, deprecated, message: "use load()") public func r() {}'
must_hit '@inlinable public func f() {}'
must_hit 'final public class K {}'
must_hit "$(printf '\tpublic var tabbed = 0')"
must_hit 'open class O {}'
must_hit 'public(set) var v = 0'
must_hit 'public nonisolated(unsafe) var w = 0'
must_miss 'package func f() {}'
must_miss '// public func f() {}'
must_miss '/// public func f() {}'
must_miss ' * public func f() {}'
must_miss 'let publicKey = 1'
must_miss 'let s = "public let x = 1"'
must_miss 'func open(_ url: URL) {}'
must_miss 'let u = "https://h/x" // public func f() 는 쓰지 않는다'
if [ "$SELFTEST_FAIL" -ne 0 ]; then
    echo "check-access-levels: 술어 자기 점검 실패 — 배선 실패" >&2
    exit 1
fi

VIOLATIONS=0
SCANNED=0
while IFS= read -r f; do
    [ -z "$f" ] && continue
    SCANNED=$((SCANNED + 1))
    [ "$f" = "$VERSION_SYMBOL_FILE" ] && continue
    hits="$(decl_hits <"$f")" || continue
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        # 저장소 상대 경로로 인쇄한다 — 러너의 절대 경로는 읽는 쪽에 아무 정보도 주지 않는다.
        echo "${f#"$ROOT"/}:$line" >&2
        VIOLATIONS=$((VIOLATIONS + 1))
    done <<EOF
$hits
EOF
done <<EOF
$(find "$SRC" -name '*.swift' -type f | sort)
EOF

# 위반 판정보다 **먼저** 배선을 판정한다. 순서가 뒤바뀌면 스캔이 0건인 실행이 위반 0건과
# 구별되지 않은 채 아래 PASS 줄에 도달한다.
if [ "$SCANNED" -lt "$MIN_SCANNED" ]; then
    echo "check-access-levels: 스캔한 .swift 파일이 $SCANNED 개뿐입니다 (바닥 $MIN_SCANNED) — 배선 실패" >&2
    echo "  $SRC 아래에서 소스를 찾지 못했습니다. 경로가 바뀌었는지 확인하십시오." >&2
    exit 1
fi

if [ "$VIOLATIONS" -ne 0 ]; then
    echo "check-access-levels: 공개 선언 $VIOLATIONS 건 — 버전 심벌 파일 밖의 public·open 은 허용되지 않습니다" >&2
    echo "  모듈 안에서만 쓰면 internal, 테스트 타깃이 부르면 package 로 내리십시오." >&2
    exit 1
fi

echo "check-access-levels: PASS ($SCANNED 개 파일 스캔 · 버전 심벌 파일 밖 public·open 0건)"
