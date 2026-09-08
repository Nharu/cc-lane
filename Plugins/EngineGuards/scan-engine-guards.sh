#!/bin/bash
# EngineGuards source scanner — read-only by construction. Fail-closed everywhere:
# exit 0 ONLY on a clean scan of >=1 file.
set -u
MODE=engine
if [ "${1:-}" = "--tests" ]; then MODE=tests; shift; fi   # 테스트 모드: 패턴 1-3만 (4·5·6 제외)
if [ "$#" -eq 0 ]; then                       # 빈 argv = 배선 실패, 조용한 통과 금지
    echo "error: EngineGuards scanned 0 files — failing closed" >&2
    exit 2
fi
awk -v mode="$MODE" '
  function report(msg) { printf "%s:%d:%d: error: %s\n", FILENAME, FNR, RSTART, msg > "/dev/stderr"; hit=1 }
  # 패턴 1-3 (자격증명 파괴; 엔진·테스트 공통)
  match($0, /NSHomeDirectory|homeDirectoryForCurrentUser|expandingTildeInPath|NSSearchPathForDirectoriesInDomains|getpw(uid|nam)|URL\.(home|applicationSupport|library|documents|desktop|downloads|user)Directory|\.urls?\(for:[ \t]*\.(home|applicationSupport|library|documents|desktop|downloads|user)Directory/) {
    report("home-directory API ignores $HOME and returns the real /Users; inject the root via EngineEnv (prod root = ProcessInfo.environment[\"HOME\"])") }
  match($0, /kSecUseDataProtectionKeychain/) {
    report("kSecUseDataProtectionKeychain targets a store claude never reads (silent corruption); use the default file-based keychain") }
  match($0, /(^|[^A-Za-z0-9_])backups\//) {
    report("backups/ is frozen legacy territory; build the engine vault backups path via vaultRoot.appendingPathComponent(\"backups\")") }
  # 패턴 4·5 (엔진 전용; 테스트 모드에서 제외 — ccSwapGeneration은 테스트 합법, UI-링크는 엔진 헤드리스 불변식)
  mode == "engine" && FILENAME !~ /\/Sources\/CCLaneKit\/Generation\/LegacyGenerationProbe\.swift$/ && match($0, /ccSwapGeneration/) {
    report("ccSwapGeneration is ceded to legacy; the engine writes ccSwapLaneGeneration. The one legal READ belongs only in Generation/LegacyGenerationProbe.swift") }
  mode == "engine" && match($0, /import[ \t]+((class|struct|enum|protocol|func|var|let|typealias)[ \t]+)?(AppKit|SwiftUI|Cocoa)([^A-Za-z0-9_]|$)/) {
    report("the engine (CCLaneKit) must not link AppKit/SwiftUI/Cocoa — the headless differential-testing invariant; UI belongs in CCLaneApp, not the engine") }
  # 패턴 6 (엔진 전용; 테스트 모드에서 제외 — 테스트 타깃은 환경변수를 정당하게 읽는다)
  mode == "engine" && match($0, /ProcessInfo[ \t]*(\.[ \t]*processInfo)?[ \t]*\.[ \t]*environment/) {
    report("the engine must not resolve its own root from the process environment; take the roots by injection as EngineEnv. Only the executable composition root reads the environment") }
  END { exit hit ? 10 : 0 }
' "$@"
rc=$?
[ "$rc" -eq 0 ]  && exit 0     # clean scan of >=1 file
[ "$rc" -eq 10 ] && exit 1     # banned pattern(s) -> block build
echo "EngineGuards: scanner malfunction (awk exit $rc); failing closed" >&2
exit 1                         # any other awk exit -> block, never pass silently
