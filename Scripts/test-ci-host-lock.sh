#!/bin/bash
# `ci-host-lock.sh` 의 자기 시험.
#
# 실제 호스트 잠금 대신 사설 잠금 디렉터리를 쓰고, 참가자마다 다른 상태 디렉터리를 준다. 모든 참가자는
# 실제 `Runner.Worker` 대신 가짜 Worker(exec 된 자식 하나를 가진 사설 perl 프로세스)를 쓴다 — 시험 전용
# 덮어쓰기는 잠금 디렉터리가 기본값이 아닐 때만 읽히므로 이 시험이 남의 잡을 겨누지 않는다.
#
# 단언은 순서와 생존만 본다. 시간에는 정체 한도(30초 이상)만 걸고, 참가자 k+1 은 참가자 k 의 큐 항목이
# 보인 뒤에 출발시킨다 — 부하가 걸린 러너에서 시각으로 순서를 단언하면 시험이 시험 대상보다 먼저 흔들린다.
#
# 종료 코드: 0=전 항목 통과 / 1=실패한 항목이 있음.
# 작은따옴표 안의 `$` 는 perl 한 줄짜리의 변수다.
# shellcheck disable=SC2016
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
LOCKSH="$HERE/ci-host-lock.sh"

# 해제 스텝은 이 잡의 `RUNNER_TRACKING_ID` 를 가진 프로세스를 끝낸다. 시험 참가자와 가짜 Worker 도
# 그 값을 물려받으므로, 시험 안의 해제가 시험 자신을 끝내지 않게 지운다.
unset RUNNER_TRACKING_ID
export LC_ALL=C

if [ -x /opt/homebrew/bin/perl ]; then
    PERL=/opt/homebrew/bin/perl
else
    PERL=/usr/bin/perl
    echo "::warning::test-ci-host-lock /opt/homebrew/bin/perl 없음 — 플랫폼 perl 로 계속한다"
fi

T="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ci-host-lock-test.XXXXXX")" || exit 1
LOCK="$T/lock"
export CC_LANE_HOST_LOCK_DIR="$LOCK"
mkdir -p "$T/w"

# 혼잡은 실제로 만들지 않고 표본 실행체로 흉내 낸다. 실행체는 틱마다 인자 없이 한 번 불리고, 첫 줄
# 「<부하> <코어 수>」 뒤에 실제 `ps` 줄을 내되, 식별 문자열이 든 줄의 state·time 만 방식대로 바꾼다.
# time 은 호출 횟수로 늘린다 — 잠든 자식(sleep)은 `S` 에 고정 값, `U` 는 `U` 에 고정 값, 굶는
# 자식(starve)은 `R` 에 호출마다 0.01초, 일하는 자식(work)은 `R` 에 호출마다 틱 길이다. limit 방식은
# `limit` 줄을 `R` 로 내고, 그 `limit` 을 부모로 하는 `R` 상태의 `/bin/ps` 줄을 하나 더 낸다.
# 처음 IDLE 번과 AFTER 번 뒤의 호출은 부하 0 으로 낸다. 상한에서 끝낼 자손은 보유자가 실제 `ps` 로 고른다.
# make_sampler <이름> <부하> <코어 수> <방식> [식별 문자열] [IDLE] [AFTER] — 실행체 경로를 찍는다.
make_sampler() {
    local f="$T/sampler-$1"
    {
        echo '#!/bin/bash'
        printf 'LOAD=%q CORES=%q MODE=%q ID=%q CNT=%q IDLE=%q AFTER=%q\n' \
            "$2" "$3" "$4" "${5:-}" "$f.count" "${6:-0}" "${7:-}"
        cat <<'SAMPLER'
n=$(( $(cat "$CNT" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$CNT"
case "$MODE" in
    fail) exit 1 ;;
    hang) exec /bin/sleep 600 ;;
    idle) echo "0 $CORES"; exit 0 ;;
esac
load="$LOAD"
if [ "$n" -le "$IDLE" ] || { [ -n "$AFTER" ] && [ "$n" -gt "$AFTER" ]; }; then
    load=0
fi
echo "$load $CORES"
/bin/ps -A -o pid=,ppid=,state=,time=,command= | /usr/bin/awk -v id="$ID" -v mode="$MODE" -v n="$n" '
function fmt(s) { return sprintf("%d:%05.2f", int(s / 60), s - int(s / 60) * 60) }
{
    cmd = $0
    sub(/^ *[0-9]+ +[0-9]+ +[^ ]+ +[^ ]+ /, "", cmd)
    if (cmd ~ /^\/usr\/bin\/awk /) { print; next }
    if (mode == "limit" && cmd ~ / -x [^ ]*ci-host-lock\.sh limit /) {
        $3 = "R"
        print
        printf "%d %d R 0:00.00 /bin/ps -A -o pid=,ppid=,state=,time=,command=\n", 99999990, $1
        next
    }
    if (id != "" && index(cmd, id)) {
        if (mode == "sleep" || mode == "limit") { $3 = "S"; $4 = "0:01.00" }
        else if (mode == "U") { $3 = "U"; $4 = "0:01.00" }
        else if (mode == "starve") { $3 = "R"; $4 = fmt(n * 0.01) }
        else if (mode == "work") { $3 = "R"; $4 = fmt(n) }
    }
    print
}'
SAMPLER
    } >"$f"
    chmod 755 "$f"
    echo "$f"
}

# 기존 항목은 한가한 기기와 1초 틱을 받는다. 작업 상한(S5 의 3초, S12 의 10초)보다 틱이 짧아야 한다.
CC_LANE_HOST_LOCK_SAMPLER="$(make_sampler idle 0 18 idle)"
export CC_LANE_HOST_LOCK_SAMPLER
export CC_LANE_HOST_LOCK_TICK_SECONDS=1

FAILS=0
CHILD_FILES=""

cleanup() {
    local f p
    if [ -n "${SHARED_WPID:-}" ]; then
        kill -KILL "$SHARED_WPID" 2>/dev/null
        wait "$SHARED_WPID" 2>/dev/null
    fi
    # 보유자·가짜 Worker·그 자식은 모두 argv 에 시험 디렉터리 경로를 가진다.
    pkill -TERM -f "$T" 2>/dev/null
    for f in $CHILD_FILES; do
        p="$(cat "$f" 2>/dev/null)"
        [ -n "$p" ] && kill -TERM "$p" 2>/dev/null
    done
    sleep 0.5
    pkill -KILL -f "$T" 2>/dev/null
    # S4 의 모의 보유자는 PPID 1 의 자식을 남긴다 — 위 경로 일치로 함께 거둔다.
    for f in $CHILD_FILES; do
        p="$(cat "$f" 2>/dev/null)"
        [ -n "$p" ] && kill -KILL "$p" 2>/dev/null
    done
    wait 2>/dev/null
    rm -rf "$T"
}
trap cleanup EXIT

pass() { echo "PASS $1"; }
fail() {
    echo "FAIL $1 — $2"
    FAILS=$((FAILS + 1))
}

# wait_for <0.1초 단위 한도> <명령…> — 명령이 성공할 때까지 기다린다.
wait_for() {
    local n="$1" i=0
    shift
    while ! "$@"; do
        [ "$i" -ge "$n" ] && return 1
        sleep 0.1
        i=$((i + 1))
    done
    return 0
}

now_ms() { "$PERL" -MTime::HiRes=time -e 'printf "%.0f\n", time * 1000'; }

status_of() { sed -n 's/^status=//p' "$T/st-$1/state" 2>/dev/null | tail -n 1; }
field_of() { sed -n "s/^$2=//p" "$T/st-$1/state" 2>/dev/null | tail -n 1; }
is_status() { [ "$(status_of "$1")" = "$2" ]; }
in_queue() {
    case "$(status_of "$1")" in
        waiting*|held*) return 0 ;;
    esac
    return 1
}
holder_of() { cat "$T/st-$1/holder.pid" 2>/dev/null; }
alive() { [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null; }
dead() { ! alive "$1"; }
queue_empty() { [ -z "$(ls -A "$LOCK/queue" 2>/dev/null)" ]; }
lock_free() {
    "$PERL" -e 'use Fcntl qw(:flock); open my $f, ">>", $ARGV[0] or exit 2; exit(flock($f, LOCK_EX | LOCK_NB) ? 0 : 1)' "$LOCK/main.lock"
}

# 가짜 Worker: 자식이 끝나면 곧바로 거두는 perl 프로세스와, 그것이 exec 한 자식 하나.
# own_worker [명령…] 는 자기 단언용 Worker 를 띄워 WPID 와 WSPEC(「<pid> <시작 시각>」)을 정하고,
# shared_worker 는 나머지 항목이 함께 쓰는 Worker 를 고른다. end_worker 는 자기 단언용만 끝낸다.
# 자식 명령을 주지 않으면 600초 자는 perl 이다. 명령의 인자에는 시험 디렉터리 경로를 넣어 정리에서
# 함께 거두게 한다.
own_worker() {
    [ $# -gt 0 ] || set -- "$PERL" -e 'sleep 600' "$T"
    "$PERL" -e '$SIG{CHLD} = "IGNORE"; my $p = fork; if (defined $p && !$p) { exec { $ARGV[0] } @ARGV; } sleep 1 while 1;' "$@" &
    WPID=$!
    wait_for 300 worker_child_up "$WPID" || fail worker "가짜 Worker 의 자식이 뜨지 않았다"
    WSPEC="$WPID $(ps -o lstart= -p "$WPID")"
}
worker_child_up() { [ -n "$(pgrep -P "$1")" ]; }
shared_worker() {
    WPID=""
    WSPEC="$SHARED_SPEC"
}
end_worker() {
    [ -n "$WPID" ] || return 0
    kill -KILL "$WPID" 2>/dev/null
    wait "$WPID" 2>/dev/null
}

# acquire_bg <참가자> <sh|ex> — 백그라운드로 잡고, 큐 항목이 보일 때까지 기다린다.
acquire_bg() {
    CC_LANE_HOST_LOCK_STATE_DIR="$T/st-$1" CC_LANE_HOST_LOCK_WORKER_PID="$WSPEC" \
        "$LOCKSH" acquire "$2" "t-$1" 30 >>"$T/out-$1" 2>&1 &
    if ! wait_for 300 in_queue "$1"; then
        fail "$1" "큐 항목이 30초 안에 보이지 않았다: $(cat "$T/out-$1" 2>/dev/null)"
        return 1
    fi
    return 0
}

release() {
    CC_LANE_HOST_LOCK_STATE_DIR="$T/st-$1" "$T/st-$1/ci-host-lock.sh" release >>"$T/out-$1" 2>&1
}

# ── S1: SH, SH, EX, SH, EX 가 도착 순서대로 들어간다. 대기자 앞에서 다른 참가자는 각자 한 번만 쥔다 ──
s1() {
    local ok=1
    shared_worker
    acquire_bg s1a sh && acquire_bg s1b sh && acquire_bg s1c ex && acquire_bg s1d sh && acquire_bg s1e ex || return
    wait_for 300 is_status s1b "held sh" || { fail S1 "둘째 SH 가 첫 SH 와 함께 들어가지 못했다"; ok=0; }
    if ! { is_status s1c "waiting ex" && is_status s1d "waiting sh" && is_status s1e "waiting ex"; }; then
        fail S1 "EX 앞의 SH 둘이 쥔 동안 뒤 참가자가 대기하지 않았다"
        ok=0
    fi
    release s1a
    sleep 0.5
    if ! { is_status s1c "waiting ex" && is_status s1d "waiting sh"; }; then
        fail S1 "SH 하나가 남았는데 EX 나 그 뒤 SH 가 들어갔다"
        ok=0
    fi
    release s1b
    wait_for 300 is_status s1c "held ex" || { fail S1 "EX 가 앞선 SH 들이 놓은 뒤 들어가지 못했다"; ok=0; }
    if ! { is_status s1d "waiting sh" && is_status s1e "waiting ex"; }; then
        fail S1 "EX 가 쥔 동안 뒤 참가자가 들어갔다"
        ok=0
    fi
    release s1c
    wait_for 300 is_status s1d "held sh" || { fail S1 "넷째 SH 가 들어가지 못했다"; ok=0; }
    is_status s1e "waiting ex" || { fail S1 "SH 가 쥔 동안 다섯째 EX 가 들어갔다"; ok=0; }
    release s1d
    wait_for 300 is_status s1e "held ex" || { fail S1 "다섯째 EX 가 들어가지 못했다"; ok=0; }
    release s1e
    wait_for 300 queue_empty || { fail S1 "큐가 비지 않았다"; ok=0; }
    end_worker
    [ "$ok" = 1 ] && pass S1
}

# ── S2: 증인 파일로 SH 와 EX 가 겹치지 않음을 본다(죽은 pid 의 증인은 무시) ──
s2_participant() {
    local id="$1" mode="$2" r me f other
    for r in 1 2 3; do
        if ! CC_LANE_HOST_LOCK_STATE_DIR="$T/st-$id" CC_LANE_HOST_LOCK_WORKER_PID="$WSPEC" \
            "$LOCKSH" acquire "$mode" "t-$id" 30 >>"$T/out-$id" 2>&1; then
            echo "$id 회차 $r 획득 실패" >>"$T/s2.fail"
            break
        fi
        me="$T/w/$mode-$id"
        holder_of "$id" >"$me"
        for _ in 1 2; do
            for f in "$T"/w/*; do
                [ -e "$f" ] && [ "$f" != "$me" ] || continue
                other="$(cat "$f" 2>/dev/null)"
                alive "$other" || continue
                case "$mode/${f##*/}" in
                    sh/sh-*) ;;
                    *) echo "${me##*/} 와 ${f##*/} 가 겹쳤다" >>"$T/s2.fail" ;;
                esac
            done
            sleep 0.2
        done
        rm -f "$me"
        release "$id"
    done
    touch "$T/s2.done-$id"
}
s2_all_done() {
    local id
    for id in s2a s2b s2c s2d s2e; do
        [ -e "$T/s2.done-$id" ] || return 1
    done
}
s2() {
    shared_worker
    s2_participant s2a ex &
    s2_participant s2b sh &
    s2_participant s2c sh &
    s2_participant s2d ex &
    s2_participant s2e sh &
    if ! wait_for 1200 s2_all_done; then
        fail S2 "참가자가 120초 안에 끝나지 않았다"
    elif [ -s "$T/s2.fail" ]; then
        fail S2 "$(tr '\n' ';' <"$T/s2.fail")"
    else
        pass S2
    fi
    end_worker
}

# ── S3: 대기 중인 참가자를 kill -9 해도 다음 대기자가 막히지 않고 큐가 빈다 ──
s3() {
    local ok=1 hp
    shared_worker
    acquire_bg s3a ex || return
    wait_for 300 is_status s3a "held ex" || { fail S3 "첫 EX 가 들어가지 못했다"; return; }
    acquire_bg s3b ex && acquire_bg s3c ex || return
    hp="$(holder_of s3b)"
    kill -KILL "$hp" 2>/dev/null
    wait_for 300 dead "$hp" || { fail S3 "대기 보유자가 죽지 않았다"; ok=0; }
    release s3a
    wait_for 300 is_status s3c "held ex" || { fail S3 "죽은 대기자 뒤의 EX 가 들어가지 못했다"; ok=0; }
    release s3c
    wait_for 300 queue_empty || { fail S3 "큐가 비지 않았다: $(ls -A "$LOCK/queue")"; ok=0; }
    end_worker
    [ "$ok" = 1 ] && pass S3
}

# ── S4: exec 된 자식이 살아 있는 보유자를 kill -9 하면 잠금이 풀린다 ──
s4() {
    local mp
    CHILD_FILES="$CHILD_FILES $T/s4.child"
    mkdir -p "$LOCK"
    "$PERL" -e 'use Fcntl qw(:flock); open my $f, ">>", "$ARGV[0]/lock/main.lock" or die; flock($f, LOCK_EX) or die; my $p = fork; if (defined $p && !$p) { exec $^X, "-e", "sleep 600", $ARGV[0]; } open my $o, ">", "$ARGV[0]/s4.child" or die; print {$o} "$p\n"; close $o; sleep 1 while 1;' "$T" &
    mp=$!
    wait_for 300 test -s "$T/s4.child" || { fail S4 "모의 보유자가 자식을 띄우지 못했다"; return; }
    lock_free && { fail S4 "모의 보유자가 잠금을 쥐지 못했다"; return; }
    kill -KILL "$mp"
    wait "$mp" 2>/dev/null
    alive "$(cat "$T/s4.child")" || { fail S4 "exec 된 자식이 함께 죽어 시험이 성립하지 않는다"; return; }
    shared_worker
    acquire_bg s4a ex || return
    if wait_for 300 is_status s4a "held ex"; then
        pass S4
    else
        fail S4 "exec 된 자식이 남은 채로 잠금이 풀리지 않았다"
    fi
    release s4a
    kill -KILL "$(cat "$T/s4.child")" 2>/dev/null
    end_worker
}

# ── S5: 작업 상한에서 자손을 끝내고, 잠금을 놓고, 상태가 capped 이고, release 가 ::error:: 로 끝난다 ──
s5() {
    local ok=1 child out rc
    own_worker
    child="$(pgrep -P "$WPID")"
    CC_LANE_HOST_LOCK_STATE_DIR="$T/st-s5a" CC_LANE_HOST_LOCK_WORKER_PID="$WSPEC" CC_LANE_HOST_LOCK_BUDGET_SECONDS=3 \
        "$LOCKSH" acquire ex t-s5a 1 >>"$T/out-s5a" 2>&1 \
        || { fail S5 "획득 실패: $(cat "$T/out-s5a")"; return; }
    wait_for 600 field_set s5a capped || { fail S5 "60초 안에 capped 가 기록되지 않았다"; ok=0; }
    wait_for 300 dead "$child" || { fail S5 "가짜 Worker 의 자손이 끝나지 않았다"; ok=0; }
    wait_for 300 lock_free || { fail S5 "상한 뒤 잠금이 풀리지 않았다"; ok=0; }
    alive "$WPID" || { fail S5 "가짜 Worker 자신이 끝났다"; ok=0; }
    out="$(release s5a; echo "rc=$?")"
    rc="${out##*rc=}"
    [ "$rc" != 0 ] || { fail S5 "release 가 0 으로 끝났다"; ok=0; }
    grep -q '::error::host-lock 작업 상한 1분 도달' "$T/out-s5a" \
        || { fail S5 "release 가 작업 상한 오류를 내지 않았다: $(tail -n 2 "$T/out-s5a")"; ok=0; }
    end_worker
    [ "$ok" = 1 ] && pass S5
}
field_set() { [ -n "$(field_of "$1" "$2")" ]; }

# ── S6: 가짜 Worker 를 끝내면 보유자가 놓고 끝난다. 다음 EX 획득까지의 시간을 함께 잰다 ──
s6() {
    local ok=1 hp old t0 t1
    own_worker
    old="$WPID"
    acquire_bg s6a ex || return
    wait_for 300 is_status s6a "held ex" || { fail S6 "EX 가 들어가지 못했다"; return; }
    hp="$(holder_of s6a)"
    shared_worker
    t0="$(now_ms)"
    kill -KILL "$old"
    # 거두지 않으면 좀비가 남아 보유자의 `kill 0` 확인이 Worker 를 살아 있는 것으로 본다.
    wait "$old" 2>/dev/null
    acquire_bg s6b ex || return
    if wait_for 300 is_status s6b "held ex"; then
        t1="$(now_ms)"
        echo "R8: Worker 소실 뒤 다음 EX 획득까지 $((t1 - t0))ms"
    else
        fail S6 "Worker 가 사라진 뒤 다음 EX 가 30초 안에 들어가지 못했다"
        ok=0
    fi
    wait_for 300 dead "$hp" || { fail S6 "보유자가 끝나지 않았다"; ok=0; }
    release s6a
    release s6b
    end_worker
    [ "$ok" = 1 ] && pass S6
}

# ── S7: 보유 중에 main.lock 을 바꿔치면 release 가 경고하고 0 으로 끝난다 ──
s7() {
    local rc
    shared_worker
    acquire_bg s7a ex || return
    wait_for 300 is_status s7a "held ex" || { fail S7 "EX 가 들어가지 못했다"; return; }
    mv "$LOCK/main.lock" "$LOCK/main.lock.old"
    : >"$LOCK/main.lock"
    wait_for 300 field_set s7a lost || { fail S7 "보유자가 바뀐 inode 를 알아채지 못했다"; return; }
    release s7a
    rc=$?
    rm -f "$LOCK/main.lock.old"
    if [ "$rc" = 0 ] && grep -q '::warning::host-lock 보유자 소실' "$T/out-s7a"; then
        pass S7
    else
        fail S7 "rc=$rc, 출력: $(tail -n 2 "$T/out-s7a")"
    fi
    end_worker
}

# ── S8: 보유자를 kill -9 하면 release 가 경고하고 0 으로 끝난다 ──
s8() {
    local rc hp
    shared_worker
    acquire_bg s8a ex || return
    wait_for 300 is_status s8a "held ex" || { fail S8 "EX 가 들어가지 못했다"; return; }
    hp="$(holder_of s8a)"
    kill -KILL "$hp"
    wait_for 300 dead "$hp" || { fail S8 "보유자가 죽지 않았다"; return; }
    release s8a
    rc=$?
    if [ "$rc" = 0 ] && grep -q '::warning::host-lock 보유자 소실' "$T/out-s8a"; then
        pass S8
    else
        fail S8 "rc=$rc, 출력: $(tail -n 2 "$T/out-s8a")"
    fi
    end_worker
}

# ── S9·S10·S11: 명령 치환으로 잡아도 돌아오고, 보유자의 argv 와 자식이 깨끗하다 ──
# 첫 표본은 첫 틱에 뜨므로, 틱을 길게 주어 보유자에게 표본용 자식이 없는 동안을 본다.
s10_run() {
    local out
    out="$(CC_LANE_HOST_LOCK_STATE_DIR="$T/st-s10" CC_LANE_HOST_LOCK_WORKER_PID="$WSPEC" \
        CC_LANE_HOST_LOCK_TICK_SECONDS=600 "$LOCKSH" acquire sh t 5)"
    printf '%s\n' "$out" >"$T/s10.out"
}
s9_s10_s11() {
    local p hp cmd
    shared_worker
    s10_run &
    p=$!
    if wait_for 600 dead "$p"; then
        pass S10
    else
        fail S10 "명령 치환 안의 acquire 가 60초 안에 돌아오지 않았다"
        kill -KILL "$p" 2>/dev/null
    fi
    hp="$(holder_of s10)"
    cmd="$(ps -o command= -p "$hp" 2>/dev/null)"
    if [ -z "$cmd" ]; then
        fail S9 "보유자를 찾지 못했다"
    elif printf '%s\n' "$cmd" | grep -Eq 'grandchild\.pid|sleep 30'; then
        fail S9 "보유자 argv 가 금지 문면을 담았다: $cmd"
    else
        pass S9
    fi
    sleep 0.5
    if [ -n "$hp" ] && alive "$hp" && [ -z "$(pgrep -P "$hp")" ]; then
        pass S11
    else
        fail S11 "보유자가 없거나 자식을 가졌다: $(pgrep -P "$hp" | tr '\n' ' ')"
    fi
    CC_LANE_HOST_LOCK_STATE_DIR="$T/st-s10" "$T/st-s10/ci-host-lock.sh" release >>"$T/out-s10" 2>&1
    end_worker
}

# ── S12: 작업 상한은 잠금을 쥔 시간만 잰다. Worker 가 작업 상한보다 오래전에 떴어도(러너의 작업 시작
#        훅이 호스트 큐에서 기다린 경우) 첫 획득 직후에는 상한에 걸리지 않고, release 가 0 으로 끝난다 ──
s12() {
    local ok=1 age child out rc
    WPID="$OLD_WPID"
    WSPEC="$OLD_SPEC"
    age=$(($(date +%s) - OLD_T0))
    [ "$age" -ge 12 ] || sleep $((12 - age))
    child="$(pgrep -P "$WPID")"
    CC_LANE_HOST_LOCK_STATE_DIR="$T/st-s12" CC_LANE_HOST_LOCK_WORKER_PID="$WSPEC" CC_LANE_HOST_LOCK_BUDGET_SECONDS=10 \
        "$LOCKSH" acquire ex t-s12 1 >>"$T/out-s12" 2>&1 \
        || { fail S12 "획득 실패: $(cat "$T/out-s12")"; end_worker; return; }
    sleep 1
    if field_set s12 capped; then
        fail S12 "Worker 가 뜬 시각부터 상한을 쟀다 — 첫 획득 1초 뒤에 capped 가 기록됐다"
        ok=0
    fi
    alive "$child" || { fail S12 "가짜 Worker 의 자손이 끝났다"; ok=0; }
    out="$(release s12; echo "rc=$?")"
    rc="${out##*rc=}"
    [ "$rc" = 0 ] || { fail S12 "release 가 $rc 로 끝났다: $(tail -n 2 "$T/out-s12")"; ok=0; }
    end_worker
    [ "$ok" = 1 ] && pass S12
}

# ── 혼잡 보정 시계 ──
# 시계 항목은 1초 틱에 예산과 보유 한도를 10초 이하로 두고, 상태 값과 생존으로 단언한다.

# num_cmp <a> <연산자> <b> — 상태 파일의 수를 소수로 비교한다.
num_cmp() { awk -v a="${1:-0}" -v op="$2" -v b="${3:-0}" 'BEGIN {
    a += 0; b += 0
    if (op == ">") exit !(a > b); if (op == ">=") exit !(a >= b); if (op == "<") exit !(a < b); exit !(a == b) }'; }
field_cmp() { num_cmp "$(field_of "$1" "$2")" "$3" "$4"; }
# 보유자는 틱마다 상태 파일을 rename 으로 통째로 바꾼다. 두 키를 따로 읽으면 사이에 rename 이 끼어 서로
# 다른 틱의 값을 비교하게 되므로, 아래 둘은 한 번 연 파일에서 두 키를 함께 읽는다.
# field_equal <참가자> <키1> <키2> — 두 값이 비어 있지 않고 같은지 본다.
field_equal() {
    awk -F= -v a="$2" -v b="$3" '$1 == a { x = substr($0, length(a) + 2) } $1 == b { y = substr($0, length(b) + 2) }
        END { exit !(x != "" && x == y) }' "$T/st-$1/state" 2>/dev/null
}
# field_pair <참가자> <키1> <키2> — 두 값을 「<값1> <값2>」 한 줄로 찍는다.
field_pair() {
    awk -F= -v a="$2" -v b="$3" '$1 == a { x = substr($0, length(a) + 2) } $1 == b { y = substr($0, length(b) + 2) }
        END { print x + 0, y + 0 }' "$T/st-$1/state" 2>/dev/null
}
sampled_at_least() { [ "$(cat "$1.count" 2>/dev/null || echo 0)" -ge "$2" ]; }

# clock_hold <참가자> <예산 초> <실행체> [이름=값 …] — 자기 Worker 로 EX 를 잡는다(작업 상한 1분 문면).
clock_hold() {
    local id="$1" budget="$2" sampler="$3"
    shift 3
    env "$@" CC_LANE_HOST_LOCK_STATE_DIR="$T/st-$id" CC_LANE_HOST_LOCK_WORKER_PID="$WSPEC" \
        CC_LANE_HOST_LOCK_BUDGET_SECONDS="$budget" CC_LANE_HOST_LOCK_SAMPLER="$sampler" \
        "$LOCKSH" acquire ex "t-$id" 1 >>"$T/out-$id" 2>&1
}
release_rc() { release "$1"; echo "$?"; }

# 혼잡 + 실행 가능한데 CPU 를 거의 못 받는 자식: 벽시계가 예산의 두 배를 넘어도 끊기지 않는다.
# 첫 혼잡 틱은 앞 틱의 기준이 없어 「틱 + 첫 표본 실행 시간」을 전액 과금하고, 붐빈 기기에서는 그 표본이
# 몇 초 걸린다. 그래서 예산은 10초로 두어 첫 틱 과금이 예산에 닿지 않게 하고, 굶음은 첫 틱 뒤의 값을
# 기준으로 「보유 벽시계가 는 만큼에 비해 과금이 훨씬 덜 늘었는가」로 본다.
c_starve() {
    local ok=1 id="$T/x-c1" child base now
    own_worker "$PERL" -e 'sleep 600' "$id"
    child="$(pgrep -P "$WPID")"
    clock_hold c1 10 "$(make_sampler c1 50 1 starve "$id")" || { fail C1 "획득 실패: $(cat "$T/out-c1")"; end_worker; return; }
    wait_for 300 field_cmp c1 held_wall ">" 0 || { fail C1 "30초 안에 첫 틱이 기록되지 않았다"; ok=0; }
    base="$(field_pair c1 charged held_wall)"
    wait_for 600 field_cmp c1 held_wall ">" 20 || { fail C1 "60초 안에 보유 벽시계가 예산의 두 배를 넘지 않았다"; ok=0; }
    now="$(field_pair c1 charged held_wall)"
    awk -v b="$base" -v n="$now" 'BEGIN { split(b, x, " "); split(n, y, " "); exit !(y[2] > x[2] && (y[1] - x[1]) * 2 < y[2] - x[2]) }' \
        || { fail C1 "첫 틱 뒤 과금이 보유 벽시계만큼 늘었다: 기준 $base, 지금 $now (charged held_wall)"; ok=0; }
    field_set c1 capped && { fail C1 "굶는 자식이 작업 상한에 끊겼다: charged=$(field_of c1 charged)"; ok=0; }
    alive "$child" || { fail C1 "굶는 자식이 끝났다"; ok=0; }
    [ "$(release_rc c1)" = 0 ] || { fail C1 "release 가 0 이 아니다: $(tail -n 2 "$T/out-c1")"; ok=0; }
    grep -q '::notice::host-lock 보유 .*분 · 과금 .*분 · 잠든 시간 .*분 · 최대 부하 ' "$T/out-c1" \
        || { fail C1 "보유·과금 notice 가 없다: $(tail -n 2 "$T/out-c1")"; ok=0; }
    end_worker
    [ "$ok" = 1 ] && pass C1
}

# 혼잡 + 잠든 자식(S) 또는 중단할 수 없는 대기(U) 자식: 예산에서 끊긴다.
c_asleep() {
    local ok=1 name="$1" mode="$2" id="$T/x-$1" child
    own_worker "$PERL" -e 'sleep 600' "$id"
    child="$(pgrep -P "$WPID")"
    clock_hold "$name" 3 "$(make_sampler "$name" 50 1 "$mode" "$id")" \
        || { fail "$name" "획득 실패: $(cat "$T/out-$name")"; end_worker; return; }
    wait_for 300 field_set "$name" capped || { fail "$name" "30초 안에 capped 가 기록되지 않았다"; ok=0; }
    [ "$(field_of "$name" capped_by)" = budget ] || { fail "$name" "capped_by=$(field_of "$name" capped_by)"; ok=0; }
    wait_for 300 dead "$child" || { fail "$name" "자손이 끝나지 않았다"; ok=0; }
    [ "$(release_rc "$name")" = 1 ] || { fail "$name" "release 가 1 이 아니다"; ok=0; }
    grep -q '::error::host-lock 작업 상한 1분 도달 — 스텝 프로세스를 종료했다' "$T/out-$name" \
        || { fail "$name" "작업 상한 문면이 없다: $(tail -n 2 "$T/out-$name")"; ok=0; }
    end_worker
    [ "$ok" = 1 ] && pass "$name"
}

# 혼잡 + `limit` 아래의 잠든 자식: `limit` 과 그 표본용 `ps` 가 `R` 이어도 바깥 보유자는 전액 과금한다.
c_limit_asleep() {
    local ok=1 id="$T/x-c4" lp
    own_worker /usr/bin/env CC_LANE_HOST_LOCK_TICK_SECONDS=600 "$LOCKSH" limit 1000 -- "$PERL" -e 'sleep 600' "$id"
    lp="$(pgrep -P "$WPID")"
    wait_for 300 worker_child_up "$lp" || { fail C4 "limit 의 자식이 뜨지 않았다"; ok=0; }
    clock_hold c4 3 "$(make_sampler c4 50 1 limit "$id")" || { fail C4 "획득 실패: $(cat "$T/out-c4")"; end_worker; return; }
    wait_for 300 field_set c4 capped || { fail C4 "30초 안에 capped 가 기록되지 않았다: charged=$(field_of c4 charged)"; ok=0; }
    wait_for 300 dead "$lp" || { fail C4 "limit 이 끝나지 않았다"; ok=0; }
    [ "$(release_rc c4)" = 1 ] || { fail C4 "release 가 1 이 아니다"; ok=0; }
    end_worker
    [ "$ok" = 1 ] && pass C4
}

# 한가한 틱 뒤의 첫 혼잡 틱은 앞 틱의 기준이 없어 비율이 1 이다(세 번 한가, 넷째만 혼잡).
c_first_busy() {
    local ok=1 id="$T/x-c5" s
    own_worker "$PERL" -e 'sleep 600' "$id"
    s="$(make_sampler c5 50 1 starve "$id" 3 4)"
    clock_hold c5 100 "$s" || { fail C5 "획득 실패: $(cat "$T/out-c5")"; end_worker; return; }
    wait_for 300 sampled_at_least "$s" 6 || { fail C5 "표본이 여섯 번 뜨지 않았다"; ok=0; }
    field_equal c5 charged held_wall || { fail C5 "charged=$(field_of c5 charged) held_wall=$(field_of c5 held_wall)"; ok=0; }
    release c5
    end_worker
    [ "$ok" = 1 ] && pass C5
}

# 부하 ≤ 코어 수이면 일하는 자식도 경과를 그대로 과금한다.
c_idle_work() {
    local ok=1 id="$T/x-c6"
    own_worker "$PERL" -e 'sleep 600' "$id"
    clock_hold c6 100 "$(make_sampler c6 10 18 work "$id")" || { fail C6 "획득 실패: $(cat "$T/out-c6")"; end_worker; return; }
    wait_for 300 field_cmp c6 held_wall ">=" 3 || { fail C6 "보유 벽시계가 3초에 이르지 않았다"; ok=0; }
    field_equal c6 charged held_wall || { fail C6 "charged=$(field_of c6 charged) held_wall=$(field_of c6 held_wall)"; ok=0; }
    release c6
    end_worker
    [ "$ok" = 1 ] && pass C6
}

# SH 에서 EX 로 바꿔도 과금과 보유 벽시계가 이어진다.
c_sh_ex() {
    local ok=1 c0 w0
    own_worker
    clock_hold c7 100 "$CC_LANE_HOST_LOCK_SAMPLER" || { fail C7 "획득 실패: $(cat "$T/out-c7")"; end_worker; return; }
    wait_for 300 field_cmp c7 held_wall ">=" 2 || { fail C7 "보유 벽시계가 2초에 이르지 않았다"; ok=0; }
    c0="$(field_of c7 charged)"
    w0="$(field_of c7 held_wall)"
    CC_LANE_HOST_LOCK_STATE_DIR="$T/st-c7" CC_LANE_HOST_LOCK_WORKER_PID="$WSPEC" \
        "$T/st-c7/ci-host-lock.sh" acquire ex t-c7 1 >>"$T/out-c7" 2>&1 \
        || { fail C7 "EX 재획득 실패: $(tail -n 2 "$T/out-c7")"; ok=0; }
    if ! { field_cmp c7 charged ">=" "$c0" && field_cmp c7 held_wall ">=" "$w0"; }; then
        fail C7 "이어받지 못했다: $c0→$(field_of c7 charged), $w0→$(field_of c7 held_wall)"
        ok=0
    fi
    release c7
    end_worker
    [ "$ok" = 1 ] && pass C7
}

# 보유 한도: 굶는 자식도 잠금을 쥔 벽시계가 한도에 이르면 끝난다.
c_hold_limit() {
    local ok=1 id="$T/x-c8" child
    own_worker "$PERL" -e 'sleep 600' "$id"
    child="$(pgrep -P "$WPID")"
    clock_hold c8 100 "$(make_sampler c8 50 1 starve "$id")" CC_LANE_HOST_LOCK_HOLD_SECONDS=4 \
        || { fail C8 "획득 실패: $(cat "$T/out-c8")"; end_worker; return; }
    wait_for 300 field_set c8 capped || { fail C8 "30초 안에 capped 가 기록되지 않았다"; ok=0; }
    [ "$(field_of c8 capped_by)" = hold ] || { fail C8 "capped_by=$(field_of c8 capped_by)"; ok=0; }
    wait_for 300 dead "$child" || { fail C8 "자손이 끝나지 않았다"; ok=0; }
    [ "$(release_rc c8)" = 1 ] || { fail C8 "release 가 1 이 아니다"; ok=0; }
    grep -q '::error::host-lock 보유 한도 720분 도달 — 스텝 프로세스를 종료했다' "$T/out-c8" \
        || { fail C8 "보유 한도 문면이 없다: $(tail -n 2 "$T/out-c8")"; ok=0; }
    end_worker
    [ "$ok" = 1 ] && pass C8
}

# 표본 실패(종료 코드가 0 이 아닌 실행체, 끝나지 않는 실행체)는 전액 과금한다. 끝나지 않는 실행체는
# 표본 기한 10초에 끊기므로 첫 틱이 그만큼 늦다.
c_sample_fail() {
    local ok=1 name="$1" mode="$2" id="$T/x-$1"
    own_worker "$PERL" -e 'sleep 600' "$id"
    clock_hold "$name" 100 "$(make_sampler "$name" 50 1 "$mode" "$id")" \
        || { fail "$name" "획득 실패: $(cat "$T/out-$name")"; end_worker; return; }
    wait_for 300 field_cmp "$name" held_wall ">=" 2 || { fail "$name" "보유 벽시계가 늘지 않았다"; ok=0; }
    field_equal "$name" charged held_wall \
        || { fail "$name" "charged=$(field_of "$name" charged) held_wall=$(field_of "$name" held_wall)"; ok=0; }
    release "$name"
    end_worker
    [ "$ok" = 1 ] && pass "$name"
}

# Worker 를 모르는 보유자는 혼잡에서도 경과를 그대로 과금한다.
c_no_worker() {
    local ok=1
    WSPEC=" "
    clock_hold c10 100 "$(make_sampler c10 50 1 starve "$T/x-c10")" || { fail C10 "획득 실패: $(cat "$T/out-c10")"; return; }
    wait_for 300 field_cmp c10 held_wall ">=" 3 || { fail C10 "보유 벽시계가 3초에 이르지 않았다"; ok=0; }
    field_equal c10 charged held_wall || { fail C10 "charged=$(field_of c10 charged) held_wall=$(field_of c10 held_wall)"; ok=0; }
    release c10
    [ "$ok" = 1 ] && pass C10
}

# 실행체 없이 뜬 보유자는 실제 `sysctl` 로 부하를 읽는다.
c_real_sysctl() {
    local ok=1
    own_worker
    env -u CC_LANE_HOST_LOCK_SAMPLER CC_LANE_HOST_LOCK_STATE_DIR="$T/st-c11" CC_LANE_HOST_LOCK_WORKER_PID="$WSPEC" \
        CC_LANE_HOST_LOCK_BUDGET_SECONDS=100 "$LOCKSH" acquire ex t-c11 1 >>"$T/out-c11" 2>&1 \
        || { fail C11 "획득 실패: $(cat "$T/out-c11")"; end_worker; return; }
    wait_for 300 field_cmp c11 load_max ">" 0 || { fail C11 "load_max=$(field_of c11 load_max)"; ok=0; }
    release c11
    end_worker
    [ "$ok" = 1 ] && pass C11
}

# ── limit ──

# limit_rc <이름> <실행체 또는 빈 값> [이름=값 …] -- <limit 인자…> — limit 의 종료 코드를 찍는다.
limit_rc() {
    local name="$1" sampler="$2" envs=()
    shift 2
    while [ "$1" != "--" ]; do envs+=("$1"); shift; done
    shift
    # 빈 배열은 bash 3.2 의 `set -u` 에서 미정의로 읽히므로 `+` 형태로 편다.
    if [ -n "$sampler" ]; then
        env ${envs[@]+"${envs[@]}"} CC_LANE_HOST_LOCK_SAMPLER="$sampler" "$LOCKSH" limit "$@" >>"$T/out-$name" 2>&1
    else
        env -u CC_LANE_HOST_LOCK_SAMPLER ${envs[@]+"${envs[@]}"} "$LOCKSH" limit "$@" >>"$T/out-$name" 2>&1
    fi
    echo "$?"
}

l_term() {
    local ok=1 id="$T/x-l1" lp child rc
    env -u CC_LANE_HOST_LOCK_SAMPLER CC_LANE_HOST_LOCK_TICK_SECONDS=600 \
        "$LOCKSH" limit 100 -- "$PERL" -e 'sleep 600' "$id" >>"$T/out-l1" 2>&1 &
    lp=$!
    wait_for 300 worker_child_up "$lp" || { fail L1 "limit 의 자식이 뜨지 않았다"; return; }
    child="$(pgrep -P "$lp")"
    kill -TERM "$lp"
    wait "$lp"
    rc=$?
    [ "$rc" = 143 ] || { fail L1 "TERM 을 받은 limit 이 $rc 로 끝났다"; ok=0; }
    wait_for 300 dead "$child" || { fail L1 "자식이 끝나지 않았다"; ok=0; }
    [ "$ok" = 1 ] && pass L1
}

l_wall() {
    local rc id="$T/x-l2"
    rc="$(limit_rc l2 "$(make_sampler l2 50 1 starve "$id")" CC_LANE_HOST_LOCK_HOLD_SECONDS=4 -- \
        100 -- "$PERL" -e 'sleep 600' "$id")"
    if [ "$rc" = 124 ]; then pass L2; else fail L2 "벽시계 한도의 굶는 자식이 $rc 로 끝났다: $(tail -n 2 "$T/out-l2")"; fi
}

l_codes() {
    local ok=1 rc out want id
    rc="$(limit_rc l3 "" -- 30 -- /bin/sh -c 'exit 7')"
    [ "$rc" = 7 ] || { fail L3 "종료 코드 7 이 $rc 로 전달됐다"; ok=0; }
    id="$T/x-l3s"
    rc="$(limit_rc l3s "$(make_sampler l3s 50 1 sleep "$id")" -- 3 -- "$PERL" -e 'sleep 600' "$id")"
    [ "$rc" = 124 ] || { fail L3 "잠든 자식이 $rc 로 끝났다: $(tail -n 2 "$T/out-l3s")"; ok=0; }
    # 굶는 자식은 상한보다 오래 돈다. 첫 혼잡 틱의 전액 과금(틱 + 첫 표본 실행 시간)이 상한에 닿지
    # 않게 상한은 10초로 두고, 비율 1 로 과금했다면 끊겼을 만큼(13초) 자식을 돌린다.
    id="$T/x-l3r"
    rc="$(limit_rc l3r "$(make_sampler l3r 50 1 starve "$id")" -- 10 -- "$PERL" -e 'sleep 13' "$id")"
    [ "$rc" = 0 ] || { fail L3 "굶는 자식이 $rc 로 끝났다: $(tail -n 2 "$T/out-l3r")"; ok=0; }
    # `DYLD_*` 는 SIP 보호를 받는 실행체에서 지워지므로 홈브루 perl 이 있을 때만 본다.
    want="bar /x/fw"
    [ "$PERL" = /opt/homebrew/bin/perl ] || want="bar "
    out="$(env -u CC_LANE_HOST_LOCK_SAMPLER "$LOCKSH" limit 30 -- FOO=bar DYLD_FRAMEWORK_PATH=/x/fw \
        "$PERL" -e 'print "$ENV{FOO} ", $ENV{DYLD_FRAMEWORK_PATH} // ""' 2>&1)"
    [ "$out" = "$want" ] || { fail L3 "이름=값 이 전달되지 않았다: '$out'"; ok=0; }
    [ "$ok" = 1 ] && pass L3
}

# ── 잡의 러너와 잠금 대조 ──
# 세 워크플로의 모든 잡은 `runs-on` 이 아래 두 값 가운데 하나와 글자 그대로 같아야 한다.
#   변수로 고르는 잡 — 잠금을 요청하지 않고 잡 수준 `timeout-minutes` 도 두지 않는다. GitHub 러너는
#     잡마다 새 VM 이라 나눠 쓸 호스트가 없다.
#   맥에 고정한 잡 — `timeout-minutes` = 훅 대기 여유 + H + W × (그 잡의 잠금 요청 수)이고 7200 을 넘지
#     않는다. H 와 W 는 잠금 스크립트의 두 줄에서 계산한다. 훅 대기 여유는 스크립트가 쓰지 않으므로
#     여기 상수다.
HOOK_WAIT_MINUTES=1440
RUNS_ON_VARIABLE="\${{ fromJSON(vars.CC_LANE_CI_RUNNER == 'mac' && '[\"self-hosted\",\"cc-lane-mac\"]' || '[\"xcode-27\"]') }}"
RUNS_ON_MAC='[self-hosted, cc-lane-mac]'
a_arith() {
    local h r w out
    h="$(sed -n 's/^H_MINUTES=\([0-9][0-9]*\)$/\1/p' "$LOCKSH")"
    r="$(sed -n 's/^RUNNERS=\([0-9][0-9]*\)$/\1/p' "$LOCKSH")"
    if [ -z "$h" ] || [ -z "$r" ]; then
        fail A1 "잠금 스크립트에서 H_MINUTES·RUNNERS 줄을 읽지 못했다"
        return
    fi
    w=$(((r - 1) * h))
    out="$(for f in ci.yml t1-gate.yml api-surface-guard.yml; do
        awk -v q="$HOOK_WAIT_MINUTES" -v h="$h" -v w="$w" -v file="$f" \
            -v variable="$RUNS_ON_VARIABLE" -v mac="$RUNS_ON_MAC" '
            function flush() {
                if (job == "") return
                if (runner == variable) {
                    n++
                    if (acq > 0) printf "%s %s: 변수로 고르는 잡이 잠금을 %d번 요청한다\n", file, job, acq
                    if (tm != "") printf "%s %s: 변수로 고르는 잡에 timeout-minutes %s 가 있다\n", file, job, tm
                } else if (runner == mac) {
                    n++
                    want = q + h + w * acq
                    if (tm != want) printf "%s %s: timeout-minutes %s, 기대 %d\n", file, job, tm, want
                    if (tm + 0 > 7200) printf "%s %s: timeout-minutes %s 가 7200 을 넘는다\n", file, job, tm
                } else if (runner == "") {
                    printf "%s %s: runs-on 이 없다\n", file, job
                } else {
                    printf "%s %s: runs-on 이 정한 두 값이 아니다: %s\n", file, job, runner
                }
            }
            /^jobs:/ { injobs = 1; next }
            !injobs { next }
            /^  [A-Za-z0-9_-]+:[ \t]*$/ { flush(); job = $1; sub(/:$/, "", job); runner = ""; tm = ""; acq = 0; next }
            /^    runs-on: / { runner = substr($0, length("    runs-on: ") + 1) }
            /^    timeout-minutes:/ { tm = $2 }
            !/^[ \t]*#/ && job != "" && $0 ~ ("acquire (sh|ex) " job "( |$)") { acq++ }
            END { flush(); printf "잡 %d\n", n }
        ' "$HERE/../.github/workflows/$f"
    done)"
    if printf '%s\n' "$out" | grep -qv '^잡 '; then
        fail A1 "$(printf '%s\n' "$out" | grep -v '^잡 ' | tr '\n' ';')"
    elif printf '%s\n' "$out" | grep -q '^잡 0$'; then
        fail A1 "잡을 찾지 못한 워크플로가 있다"
    else
        pass A1
    fi
}

# 기기를 전제한 STRICT 카나리 셋과 협력 풀 폭 카나리는 같은 러너 종류에 있어야 증명이 선다.
a_runner_kind() {
    local kinds
    kinds="$(for f in ci.yml t1-gate.yml; do
        awk '
            /^  [A-Za-z0-9_-]+:[ \t]*$/ { job = $1; sub(/:$/, "", job); next }
            /^    runs-on:/ && (job == "strict-pool-gate" || job == "strict-full-canary" \
                || job == "t1-strict-pool-gate" || job == "pool-width-canary") { sub(/^    runs-on:[ \t]*/, ""); print job " " $0 }
        ' "$HERE/../.github/workflows/$f"
    done)"
    if [ "$(printf '%s\n' "$kinds" | grep -c .)" != 4 ]; then
        fail A2 "네 잡의 runs-on 을 모두 찾지 못했다: $(printf '%s' "$kinds" | tr '\n' ';')"
    elif [ "$(printf '%s\n' "$kinds" | cut -d' ' -f2- | sort -u | grep -c .)" != 1 ]; then
        fail A2 "runs-on 이 서로 다르다: $(printf '%s' "$kinds" | tr '\n' ';')"
    else
        pass A2
    fi
}

own_worker
SHARED_WPID="$WPID"
SHARED_SPEC="$WSPEC"
# S12 의 Worker 는 맨 처음 띄워, S12 에 이를 때 작업 상한보다 오래 산 Worker 가 되게 한다.
own_worker
OLD_WPID="$WPID"
OLD_SPEC="$WSPEC"
OLD_T0="$(date +%s)"
WPID=""
s1
s2
s3
s4
s5
s6
s7
s8
s9_s10_s11
s12
a_arith
a_runner_kind
c_starve
c_asleep C2 sleep
c_asleep C3 U
c_limit_asleep
c_first_busy
c_idle_work
c_sh_ex
c_hold_limit
c_sample_fail C9a fail
c_sample_fail C9b hang
c_no_worker
c_real_sysctl
l_term
l_wall
l_codes

if [ "$FAILS" -ne 0 ]; then
    echo "test-ci-host-lock: 실패 $FAILS 건"
    exit 1
fi
echo "test-ci-host-lock: PASS"
