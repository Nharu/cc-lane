# 편의용 타깃. 단독 가드가 아니다 — 안전 강제는 EngineGuards 프리빌드 플러그인이
# swift build/test 시 수행하고, guards 타깃은 스캐너 자가검증을 돌린다.
# app 은 서명된 CC Lane.app 을 .build/app 아래 조립하고(서명 후 entitlement 게이트 포함),
# app-check 는 그 게이트의 판별력 자기 점검이다. guards 가 둘 다 돌린다.
.PHONY: build test guards app app-check clean

build:
	swift build

test:
	swift test

guards:
	./Scripts/test-guards.sh
	./Scripts/mkapp.sh --self-check

app:
	./Scripts/mkapp.sh

app-check:
	./Scripts/mkapp.sh --self-check

clean:
	swift package clean
	rm -rf .build
