#!/bin/bash
# 앱 소스의 소유 불변식을 소스 수준에서 단언한다.
#
# 메뉴바 씬의 내용은 메뉴가 열릴 때만 만들어지고 닫힐 때 헐린다. 그 안에서 만들거나 상태로
# 붙든 엔진·타이머는 수명이 메뉴 표시에 묶여, 메뉴가 닫힌 동안 틱이 돌지 않는다. 이 결함은
# 「메뉴를 열어 본다」는 실험으로 잡히지 않는다 — 확인하려고 메뉴를 여는 행위가 곧 그 뷰를
# 만든다. 결함이 구조적이므로 구조로 잡는다.
#
# 가드 플러그인으로 만들지 않는 이유: 앱 타깃에 플러그인을 붙이는 것은 동결된 매니페스트를
# 바꾸는 일이고, 앱 타깃이 무가드인 이유(표현 경로의 진짜 홈 디렉터리 API)를 되돌린다.
#
# 단언:
#   1. 엔진·스케줄러·타이머 타입의 생성이 앱 소스에서 델리게이트 파일 안에만 있다.
#      델리게이트 파일은 그 생성을 실제로 담아야 한다(아무것도 만들지 않는 통과를 막는다).
#   2. SwiftUI 상태 선언(`@State`·`@StateObject`·`@ObservedObject`)이 그 타입을 붙들지 않는다.
#      메뉴 콘텐츠만이 아니라 앱 소스 전체에 건다 — 콘텐츠가 어느 파일의 뷰를 부르든 빠지지 않는다.
#   3. 델리게이트 자신은 `@NSApplicationDelegateAdaptor` 만 만든다. 델리게이트 파일을 포함한 앱
#      소스 어디에도 직접 생성이 없다. 기동 단언은 「init 에서 등록한 유일한 인스턴스」를 애플리케이션
#      델리게이트로 판정하므로, 직접 생성이 생기면 그 판정의 전제가 무너진다.
#
# 사용법: check-app-ownership.sh [저장소 루트]   (생략하면 이 스크립트의 상위 디렉터리)
# 종료 코드: 0=위반 없음 / 1=위반 발견 또는 배선 실패.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${1:-$HERE/..}"
APP="$ROOT/Sources/CCLaneApp"
DELEGATE_FILE="$APP/AppDelegate.swift"

# 스캔한 `.swift` 파일 수의 바닥. 재려는 것은 「스캔이 대상에 닿았는가」다 — 경로가 바뀌어
# `find` 가 아무것도 내지 않으면 위반 0 으로 PASS 가 인쇄되는 것이 이 부류에서 가장 조용한 실패다.
MIN_SCANNED=3

# 델리게이트만 만들 수 있는 타입. 이 목록에 더하는 것은 소유 경계를 넓히는 결정이므로 여기
# 한 곳에만 적는다.
OWNED_TYPES='StateStore|AuditLog|MutationCoordinator|BorrowController|LaneLock|DaemonLock|EngineState|NotificationGate|ConfigDirectoryWatcher|TickWork|DispatchSourceTimer|Timer|NSTimer|InteractiveLaneRuntime|InteractiveLaneCore|InteractiveNoticeQueue|AccountRegistrationFlow'

B='(^|[^A-Za-z0-9_])'
E='([^A-Za-z0-9_]|$)'

# 생성의 형태: 직접 초기화(제네릭 인자 포함)·`.init(`, 타입 주석 뒤 `.init`, 그리고 정적 생성자.
CONSTRUCT_RE="${B}(${OWNED_TYPES})[[:space:]]*(<[^>]*>)?[[:space:]]*(\\(|\\.[[:space:]]*init[[:space:]]*\\()"
CONSTRUCT_RE="${CONSTRUCT_RE}|:[[:space:]]*(${OWNED_TYPES})${E}[^=]*=[[:space:]]*\\.init[[:space:]]*\\("
# 후행 클로저만으로 만드는 생성. 선언(`final class X {`)과 가르려고 대입 뒤에서만 센다.
CONSTRUCT_RE="${CONSTRUCT_RE}|=[[:space:]]*(try[!?]?[[:space:]]+)?(${OWNED_TYPES})[[:space:]]*\\{"
CONSTRUCT_RE="${CONSTRUCT_RE}|${B}DaemonLock[[:space:]]*\\.[[:space:]]*acquireHeld${E}"
CONSTRUCT_RE="${CONSTRUCT_RE}|${B}makeTimerSource${E}"
CONSTRUCT_RE="${CONSTRUCT_RE}|${B}(NS)?Timer[[:space:]]*\\.[[:space:]]*(scheduledTimer|publish)${E}"
CONSTRUCT_RE="${CONSTRUCT_RE}|${B}KeychainStores[[:space:]]*\\.[[:space:]]*production${E}"
CONSTRUCT_RE="${CONSTRUCT_RE}|${B}(BorrowController|MutationCoordinator|InteractiveLaneCore)[[:space:]]*\\.[[:space:]]*production[[:space:]]*\\("

# 델리게이트의 직접 생성. 어댑터는 타입(`AppDelegate.self`)만 받으므로 여기 걸리지 않는다.
DELEGATE_CONSTRUCT_RE="${B}AppDelegate[[:space:]]*(\\(|\\.[[:space:]]*init[[:space:]]*\\()"
DELEGATE_CONSTRUCT_RE="${DELEGATE_CONSTRUCT_RE}|:[[:space:]]*AppDelegate${E}[^=]*=[[:space:]]*\\.init[[:space:]]*\\("

# 상태 선언이 붙드는 것. 타입 이름과 타이머 생성자 둘 다 센다.
STATE_ATTR_RE='@(State|StateObject|ObservedObject)([^A-Za-z0-9_]|$)'
HOLD_RE="${B}(${OWNED_TYPES}|makeTimerSource|DispatchSource)${E}"

if [ ! -d "$APP" ]; then
    echo "check-app-ownership: $APP 가 없습니다 — 배선 실패" >&2
    exit 1
fi
if [ ! -f "$DELEGATE_FILE" ]; then
    echo "check-app-ownership: 델리게이트 파일 $DELEGATE_FILE 이 없습니다 — 배선 실패" >&2
    exit 1
fi

# 판정 전에 문자열 리터럴의 내용과 주석을 지운다. 줄 수는 바꾸지 않는다.
# (Scripts/check-access-levels.sh 와 같은 제거 규칙이다.)
strip_comments_and_strings() {
    sed -E \
        -e 's/"([^"\\]|\\.)*"/""/g' \
        -e 's#^[[:space:]]*(//|/?\*).*$##' \
        -e 's#/\*.*\*/##g' \
        -e 's#//.*$##'
}

construct_hits() {
    strip_comments_and_strings | grep -nE "$CONSTRUCT_RE"
}

delegate_construct_hits() {
    strip_comments_and_strings | grep -nE "$DELEGATE_CONSTRUCT_RE"
}

# 속성만 있는 줄(`@State` 다음 줄에 선언)을 다음 줄에 붙인다. 붙인 자리는 빈 줄로 남겨 줄 수를
# 보존하므로 보고되는 줄 번호는 선언 본문의 줄이다.
join_attribute_lines() {
    awk '
      /^[[:space:]]*@(State|StateObject|ObservedObject)([[:space:]]*\(.*\))?[[:space:]]*$/ {
        held = held $0 " "; print ""; next
      }
      { print held $0; held = "" }
      END { if (held != "") print held }
    '
}

state_hits() {
    strip_comments_and_strings | join_attribute_lines | grep -nE "$STATE_ATTR_RE" | grep -E "$HOLD_RE"
}

# 술어 자기 점검. 정규식이 바뀌거나 이 셸의 `grep -E` 가 다르게 해석해 아무것도 잡지 못하면
# 「위반 0건」으로 PASS 가 인쇄된다. 표본 하나라도 기대와 어긋나면 배선 실패로 끝낸다.
SELFTEST_FAIL=0
expect() {
    # expect <hit|miss> <construct|delegate_construct|state> <표본>
    local want="$1" kind="$2" sample="$3" got=miss
    if printf '%s\n' "$sample" | "${kind}_hits" >/dev/null; then got=hit; fi
    if [ "$got" != "$want" ]; then
        echo "check-app-ownership: 자기 점검 실패 — $kind 술어가 표본에서 $want 이어야 하는데 $got: $sample" >&2
        SELFTEST_FAIL=1
    fi
}
expect hit construct 'let s = EngineState(notifications: g)'
expect hit construct 'let s = StateStore<A, B>(path: p)'
expect hit construct 'let a = CCLaneKit.AuditLog(path: p)'
expect hit construct 'let w: ConfigDirectoryWatcher = .init(file: f, queue: q) {}'
expect hit construct 'let t = DispatchSource.makeTimerSource(queue: q)'
expect hit construct 'let l = try DaemonLock.acquireHeld(vaultDirectory: v)'
expect hit construct 'Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in }'
expect hit construct 'let k = KeychainStores.production(keychainPath: p)'
expect hit construct 'let c = MutationCoordinator.init(vaultDirectory: v)'
expect hit construct 'let b = BorrowController.production()'
expect hit construct 'let c = MutationCoordinator.production()'
expect miss construct 'private var tickTimer: DispatchSourceTimer?'
expect miss construct 'let state: EngineState'
expect miss construct 'final class EngineState {'
expect miss construct 'protocol AuditLogWriting: Sendable {'
expect miss construct '// let s = EngineState(notifications: g)'
expect miss construct 'let s = "EngineState(x)"'
expect miss construct 'Text(NotificationGate.deniedBannerText)'
expect miss construct '// let b = BorrowController.production()'
expect miss construct 'let s = "BorrowController.production()"'
expect miss construct 'let s = BorrowControllerState.production(x)'
expect hit construct 'let r = try InteractiveLaneRuntime(core: c, inventory: i)'
expect hit construct 'let c = try InteractiveLaneCore.production(env: e, usage: u)'
expect hit construct 'let q = InteractiveNoticeQueue { drain() }'
expect hit construct 'let q = InteractiveNoticeQueue(capacity: 8) {}'
expect hit construct 'let l = try LaneLock(vaultDirectory: v)'
expect miss construct 'let l = try openLaneLock(vaultDirectory: v)'
expect miss construct 'private var laneSlot: InteractiveLaneRuntime?'
expect miss construct 'init(capacity: Int = InteractiveNoticeQueue.capacity) {'
expect miss construct 'final class InteractiveNoticeQueue: InteractiveNoticeSink, Sendable {'
expect miss construct 'if x == InteractiveNoticeQueue.capacity {'
expect miss construct '// let r = try InteractiveLaneRuntime(core: c)'
expect miss construct 'let s = "InteractiveLaneCore.production(env: e)"'
expect hit construct 'let f = AccountRegistrationFlow(lifecycle: l, queue: q)'
expect miss construct 'final class AccountRegistrationFlow {'
expect hit delegate_construct 'let d = AppDelegate()'
expect hit delegate_construct 'let d = AppDelegate.init()'
expect hit delegate_construct 'let d: AppDelegate = .init()'
expect miss delegate_construct '@NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate'
expect miss delegate_construct 'final class AppDelegate: NSObject, NSApplicationDelegate {'
expect miss delegate_construct 'ApplicationDelegateRegistry.shared.register(self)'
expect miss delegate_construct '// let d = AppDelegate()'
expect hit state '@State private var state = EngineState(notifications: g)'
expect hit state '@StateObject var holder: TickWork'
expect hit state '@ObservedObject private var s: EngineState'
expect hit state "$(printf '@State\nprivate var timer: DispatchSourceTimer?')"
expect hit state '@State private var t = DispatchSource.makeTimerSource(queue: q)'
expect hit state '@State private var q: InteractiveNoticeQueue'
expect hit state '@StateObject var lane: InteractiveLaneRuntime'
expect hit state '@State private var flow = AccountRegistrationFlow(lifecycle: l)'
expect miss state '@State private var expanded = false'
expect miss state 'let state: EngineState'
expect miss state '@NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate'
expect miss state '// @State private var s: EngineState'
if [ "$SELFTEST_FAIL" -ne 0 ]; then
    echo "check-app-ownership: 술어 자기 점검 실패 — 배선 실패" >&2
    exit 1
fi

VIOLATIONS=0
SCANNED=0
report() {
    # 저장소 상대 경로로 인쇄한다.
    echo "${1#"$ROOT"/}:$2" >&2
    VIOLATIONS=$((VIOLATIONS + 1))
}

while IFS= read -r f; do
    [ -z "$f" ] && continue
    SCANNED=$((SCANNED + 1))
    if [ "$f" != "$DELEGATE_FILE" ]; then
        hits="$(construct_hits <"$f")"
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            report "$f" "$line  [델리게이트 밖의 생성]"
        done <<EOF
$hits
EOF
    fi
    hits="$(delegate_construct_hits <"$f")"
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        report "$f" "$line  [어댑터 밖의 델리게이트 생성]"
    done <<EOF
$hits
EOF
    hits="$(state_hits <"$f")"
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        report "$f" "$line  [상태 선언이 엔진·타이머를 붙듦]"
    done <<EOF
$hits
EOF
done <<EOF
$(find "$APP" -name '*.swift' -type f | sort)
EOF

# 위반 판정보다 먼저 배선을 판정한다.
if [ "$SCANNED" -lt "$MIN_SCANNED" ]; then
    echo "check-app-ownership: 스캔한 .swift 파일이 $SCANNED 개뿐입니다 (바닥 $MIN_SCANNED) — 배선 실패" >&2
    exit 1
fi

# 델리게이트가 실제로 만든다 — 상태와 타이머 둘 다. 이것이 없으면 「아무도 만들지 않는」 트리가
# 단언 1 을 공허하게 통과한다.
delegate_text="$(strip_comments_and_strings <"$DELEGATE_FILE")"
if ! printf '%s\n' "$delegate_text" | grep -qE "${B}EngineState[[:space:]]*\\("; then
    echo "check-app-ownership: 델리게이트 파일이 EngineState 를 만들지 않습니다" >&2
    VIOLATIONS=$((VIOLATIONS + 1))
fi
if ! printf '%s\n' "$delegate_text" | grep -qE "${B}makeTimerSource${E}"; then
    echo "check-app-ownership: 델리게이트 파일이 틱 타이머(makeTimerSource)를 만들지 않습니다" >&2
    VIOLATIONS=$((VIOLATIONS + 1))
fi
# 대화형 레인도 델리게이트가 만든다 — 핵심과 그 위의 런타임 둘 다.
if ! printf '%s\n' "$delegate_text" | grep -qE "${B}InteractiveLaneCore[[:space:]]*\\.[[:space:]]*production[[:space:]]*\\("; then
    echo "check-app-ownership: 델리게이트 파일이 레인 핵심(InteractiveLaneCore.production)을 만들지 않습니다" >&2
    VIOLATIONS=$((VIOLATIONS + 1))
fi
if ! printf '%s\n' "$delegate_text" | grep -qE "${B}InteractiveLaneRuntime[[:space:]]*\\("; then
    echo "check-app-ownership: 델리게이트 파일이 레인 런타임(InteractiveLaneRuntime)을 만들지 않습니다" >&2
    VIOLATIONS=$((VIOLATIONS + 1))
fi
# 메뉴바 씬이 존재한다 — 없으면 단언 2 가 지키는 대상이 없다.
if ! grep -rqE "${B}MenuBarExtra${E}" "$APP" --include='*.swift'; then
    echo "check-app-ownership: MenuBarExtra 씬을 찾지 못했습니다 — 배선 실패" >&2
    VIOLATIONS=$((VIOLATIONS + 1))
fi

if [ "$VIOLATIONS" -ne 0 ]; then
    echo "check-app-ownership: 위반 $VIOLATIONS 건 — 엔진·스케줄러·타이머는 AppDelegate.swift 에서만 만들고, 뷰의 상태 선언으로 붙들지 않으며, 델리게이트는 어댑터만 만듭니다" >&2
    exit 1
fi

echo "check-app-ownership: PASS ($SCANNED 개 파일 스캔 · 델리게이트 밖 생성 0건 · 델리게이트 직접 생성 0건 · 상태 선언 보유 0건)"
