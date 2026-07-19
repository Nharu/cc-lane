# 편의용 타깃. 단독 가드가 아니다 — 안전 강제는 EngineGuards 프리빌드 플러그인이
# swift build/test 시 수행하고, guards 타깃은 스캐너 자가검증을 돌린다.
.PHONY: build test guards clean

build:
	swift build

test:
	swift test

guards:
	./Scripts/test-guards.sh

clean:
	swift package clean
	rm -rf .build
