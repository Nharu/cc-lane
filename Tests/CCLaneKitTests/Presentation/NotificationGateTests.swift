import Testing
import Foundation
@testable import CCLaneKit

/// 상태 조회와 요청 횟수를 세는 알림 권한 페이크.
private actor RecordingAuthorizer: NotificationAuthorizing {
    private(set) var status: NotificationAuthorization
    private let grants: Bool
    private(set) var statusQueries = 0
    private(set) var requests = 0

    init(status: NotificationAuthorization, grants: Bool = true) {
        self.status = status
        self.grants = grants
    }

    func authorizationStatus() async -> NotificationAuthorization {
        statusQueries += 1
        return status
    }

    func requestAuthorization() async -> Bool {
        requests += 1
        status = grants ? .authorized : .denied
        return grants
    }

    func setStatus(_ new: NotificationAuthorization) { status = new }
}

/// 게시한 배너를 모으는 게시기 페이크.
private actor RecordingPoster: NotificationPosting {
    private(set) var posted: [NotificationContent] = []

    func post(_ content: NotificationContent) async {
        posted.append(content)
    }
}

// 알림 권한 거부 경로와 요청 시점 규칙, 그리고 배너 게시.
@MainActor
@Suite struct NotificationGateTests {
    private static let banners = [
        NotificationContent(identifier: "borrow.borrowed.n1", title: "차용 시작", body: "cc 가 u3 를 빌려 씁니다"),
        NotificationContent(identifier: "borrow.refused.flagOff", title: "차용 거부", body: "꺼짐"),
    ]

    /// 권한을 받았을 때만 게시하고, 게시하지 않은 것을 돌려준다.
    @Test(arguments: [NotificationAuthorization.authorized, .denied, .unavailable])
    func deliverPostsOnlyWhenAuthorized(_ status: NotificationAuthorization) async {
        let poster = RecordingPoster()
        let authorizer = RecordingAuthorizer(status: status)
        let gate = NotificationGate(authorizer: authorizer, poster: poster)
        await gate.checkAtLaunch()
        let unposted = await gate.deliver(Self.banners)
        if status == .authorized {
            #expect(unposted.isEmpty)
            #expect(await poster.posted == Self.banners)
        } else {
            #expect(unposted == Self.banners)
            #expect(await poster.posted.isEmpty)
        }
        #expect(await authorizer.requests == 0)
        #expect(gate.primingMoment == nil)
    }

    /// 확인 전에는 게시하지 않는다.
    @Test func deliverBeforeTheLaunchCheckPostsNothing() async {
        let poster = RecordingPoster()
        let gate = NotificationGate(authorizer: RecordingAuthorizer(status: .authorized), poster: poster)
        #expect(await gate.deliver(Self.banners) == Self.banners)
        #expect(await poster.posted.isEmpty)
    }

    /// 미결정인 채 비지 않은 묶음이 오면 차용 사건을 계기로 안내를 열고, 그 묶음은 게시하지 않는다.
    @Test func undeterminedBatchOpensBorrowPriming() async {
        let poster = RecordingPoster()
        let authorizer = RecordingAuthorizer(status: .notDetermined)
        let gate = NotificationGate(authorizer: authorizer, poster: poster)
        await gate.checkAtLaunch()

        #expect(await gate.deliver([]).isEmpty)
        #expect(gate.phase == .awaitingMeaningfulMoment, "빈 묶음이 안내를 열었다")

        #expect(await gate.deliver(Self.banners) == Self.banners)
        #expect(gate.phase == .priming)
        #expect(gate.primingMoment == .borrowEvent)
        #expect(gate.primingMessage == NotificationGate.borrowPrimingText)
        #expect(await authorizer.requests == 0)

        // 권한을 받은 뒤에도 앞의 묶음을 다시 띄우지 않는다 — 게이트가 지니지 않는다.
        await gate.primingAccepted()
        #expect(gate.phase == .authorized)
        #expect(await poster.posted.isEmpty)
        #expect(await gate.deliver([Self.banners[0]]).isEmpty)
        #expect(await poster.posted == [Self.banners[0]])
    }

    /// 안내 문구는 계기를 따른다. 기본 인자 경로는 오늘의 문구다.
    @Test func primingMessageFollowsTheMoment() async {
        let gate = NotificationGate(authorizer: RecordingAuthorizer(status: .notDetermined))
        #expect(gate.primingMessage == NotificationGate.primingText)
        await gate.checkAtLaunch()
        gate.meaningfulMomentReached()
        #expect(gate.primingMoment == .warningThreshold)
        #expect(gate.primingMessage == NotificationGate.primingText)

        // 이미 안내 중이면 차용 묶음이 계기를 바꾸지 않는다.
        #expect(await gate.deliver(Self.banners) == Self.banners)
        #expect(gate.primingMoment == .warningThreshold)
        #expect(NotificationGate.primingText != NotificationGate.borrowPrimingText)
    }

    /// 리셋권 알림이 안내를 열면 리셋권 문구다. 요청은 여기서 하지 않는다.
    @Test func resetPassMomentHasItsOwnPrimingText() async {
        let authorizer = RecordingAuthorizer(status: .notDetermined)
        let gate = NotificationGate(authorizer: authorizer)
        await gate.checkAtLaunch()
        gate.meaningfulMomentReached(.resetPass)
        #expect(gate.phase == .priming)
        #expect(gate.primingMoment == .resetPass)
        #expect(gate.primingMessage == NotificationGate.resetPassPrimingText)
        #expect(Set([NotificationGate.primingText, NotificationGate.borrowPrimingText,
                     NotificationGate.resetPassPrimingText]).count == 3)
        #expect(await authorizer.requests == 0)
    }
    /// 거부 상태로 기동하면 고정 배너가 켜지고, 요청은 한 번도 하지 않는다.
    @Test func deniedAtLaunchShowsBannerWithoutRequesting() async {
        let authorizer = RecordingAuthorizer(status: .denied)
        let gate = NotificationGate(authorizer: authorizer)
        await gate.checkAtLaunch()
        #expect(gate.phase == .denied)
        #expect(gate.showsDeniedBanner)
        #expect(NotificationGate.deniedBannerText == "알림이 꺼져 있어 스왑 전에 경고받지 못합니다")
        #expect(await authorizer.requests == 0)

        // 거부 상태에서 의미 있는 순간이 와도 요청하지 않는다 — 시스템 설정으로만 되돌릴 수 있다.
        gate.meaningfulMomentReached()
        await gate.primingAccepted()
        #expect(await authorizer.requests == 0)
        #expect(gate.showsDeniedBanner)
    }

    /// 번들 없이 실행돼 알림 센터를 쓸 수 없으면 거부와 같게 배너를 띄운다.
    @Test func unavailableCenterShowsTheSameBanner() async {
        let gate = NotificationGate(authorizer: RecordingAuthorizer(status: .unavailable))
        await gate.checkAtLaunch()
        #expect(gate.showsDeniedBanner)
    }

    /// 미결정이면 기동 시에도, 의미 있는 순간 전에도, 안내에 응하기 전에도 요청하지 않는다.
    @Test func notDeterminedRequestsOnlyAfterPrimingAtTheMeaningfulMoment() async {
        let authorizer = RecordingAuthorizer(status: .notDetermined)
        let gate = NotificationGate(authorizer: authorizer)
        await gate.checkAtLaunch()
        #expect(gate.phase == .awaitingMeaningfulMoment)
        #expect(!gate.showsDeniedBanner)
        #expect(await authorizer.requests == 0)

        // 의미 있는 순간 전에 안내 수락이 와도 요청하지 않는다.
        await gate.primingAccepted()
        #expect(await authorizer.requests == 0)

        gate.meaningfulMomentReached()
        #expect(gate.phase == .priming)
        await gate.refresh()
        #expect(gate.phase == .priming, "상태 재조회가 안내를 거두었다")
        #expect(await authorizer.requests == 0)

        await gate.primingAccepted()
        #expect(await authorizer.requests == 1)
        #expect(gate.phase == .authorized)
    }

    @Test func refusalAtThePromptTurnsTheBannerOn() async {
        let authorizer = RecordingAuthorizer(status: .notDetermined, grants: false)
        let gate = NotificationGate(authorizer: authorizer)
        await gate.checkAtLaunch()
        gate.meaningfulMomentReached()
        await gate.primingAccepted()
        #expect(gate.phase == .denied)
        #expect(gate.showsDeniedBanner)
        // 다시 수락해도 두 번째 요청은 없다.
        await gate.primingAccepted()
        #expect(await authorizer.requests == 1)
    }

    /// 사용자가 시스템 설정에서 켜고 돌아오면 재조회로 배너가 내려간다.
    @Test func refreshClearsBannerAfterUserEnablesInSettings() async {
        let authorizer = RecordingAuthorizer(status: .denied)
        let gate = NotificationGate(authorizer: authorizer)
        await gate.checkAtLaunch()
        await authorizer.setStatus(.authorized)
        await gate.refresh()
        #expect(!gate.showsDeniedBanner)
        #expect(await authorizer.requests == 0)
    }

    /// 경고 임계에 처음 닿은 틱이 의미 있는 순간이다. 그 전의 틱은 안내를 띄우지 않는다.
    @Test func warningThresholdTickIsTheMeaningfulMoment() async {
        let authorizer = RecordingAuthorizer(status: .notDetermined)
        let state = EngineState(notifications: NotificationGate(authorizer: authorizer))
        await state.notifications.checkAtLaunch()

        func tick(_ utilization: Double) -> TickResult {
            TickResult(usage: UsageSnapshot(fileFailure: nil, accounts: [
                "a": AccountUsage(id: "a", fiveHour: .known(utilization: utilization, resetsAtEpoch: nil),
                                  sevenDay: .unknown(.windowStale), exhaustedUntilEpoch: nil, status: nil),
            ]), keychain: .unlocked)
        }
        state.applyTick(tick(0.5), at: Date())
        #expect(state.notifications.phase == .awaitingMeaningfulMoment)
        state.applyTick(tick(0.9), at: Date())
        #expect(state.notifications.phase == .priming)
        #expect(await authorizer.requests == 0)
    }
}
