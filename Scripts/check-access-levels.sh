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
# 종료 코드: 0=공개 표면 없음 / 1=위반 발견.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/.."
SRC="$ROOT/Sources/CCLaneKit"

# 버전 심벌 파일 — 이 목록에 파일을 더하는 것은 공개 표면을 넓히는 결정이므로
# 리뷰에서 눈에 띄도록 여기 한 곳에만 적는다.
VERSION_SYMBOL_FILE="$SRC/CCLaneKit.swift"

if [ ! -d "$SRC" ]; then
    echo "check-access-levels: $SRC 가 없습니다 — 배선 실패" >&2
    exit 1
fi

# 선언 자리의 `public` 만 본다. 줄 첫머리(들여쓰기 허용)에서 시작하는 것만 세므로
# 문자열이나 주석 안쪽에 우연히 들어간 `public` 은 잡히지 않는다. `grep -E` 만 쓴다.
VIOLATIONS=0
while IFS= read -r f; do
    [ "$f" = "$VERSION_SYMBOL_FILE" ] && continue
    hits="$(grep -nE '^ *public ' "$f")" || continue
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

if [ "$VIOLATIONS" -ne 0 ]; then
    echo "check-access-levels: 공개 선언 $VIOLATIONS 건 — 버전 심벌 파일 밖의 public 은 허용되지 않습니다" >&2
    echo "  모듈 안에서만 쓰면 internal, 테스트 타깃이 부르면 package 로 내리십시오." >&2
    exit 1
fi

echo "check-access-levels: PASS (버전 심벌 파일 밖 public 0건)"
