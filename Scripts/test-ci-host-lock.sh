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
# own_worker 는 자기 단언용 Worker(S5·S6)를 띄워 WPID 와 WSPEC(「<pid> <시작 시각>」)을 정하고,
# shared_worker 는 나머지 항목이 함께 쓰는 Worker 를 고른다. end_worker 는 자기 단언용만 끝낸다.
own_worker() {
    "$PERL" -e '$SIG{CHLD} = "IGNORE"; my $p = fork; if (defined $p && !$p) { exec $^X, "-e", "sleep 600", $ARGV[0]; } sleep 1 while 1;' "$T" &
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
s10_run() {
    local out
    out="$(CC_LANE_HOST_LOCK_STATE_DIR="$T/st-s10" CC_LANE_HOST_LOCK_WORKER_PID="$WSPEC" "$LOCKSH" acquire sh t 5)"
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

# ── S12: 작업 상한은 첫 획득부터 잰다. Worker 가 작업 상한보다 오래전에 떴어도(러너의 작업 시작 훅이
#        호스트 큐에서 기다린 경우) 첫 획득 직후에는 상한에 걸리지 않고, release 가 0 으로 끝난다 ──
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

if [ "$FAILS" -ne 0 ]; then
    echo "test-ci-host-lock: 실패 $FAILS 건"
    exit 1
fi
echo "test-ci-host-lock: PASS"
