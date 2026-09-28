import Testing
import Foundation
import Dispatch
@testable import CCLaneKit

// 틱 핸들러가 전용 큐에서 발화해도 트랩 없이 메인 액터로 일을 넘기는지.
@Suite struct TickEventHandlerTests {
    /// 앱과 같은 모양이다: 메인 액터 격리 문맥에서 핸들러를 만들고, 전용 직렬 큐의 타이머가
    /// 그것을 발화한다. 격리를 물려받은 핸들러였다면 이 발화에서 프로세스가 트랩으로 죽는다.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func handlerFiredFromADedicatedQueueRunsWorkOnTheMainActor() async {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "cc-lane.test.tick"))
        defer { timer.cancel() }
        await withCheckedContinuation { (fired: CheckedContinuation<Void, Never>) in
            timer.setEventHandler(handler: TickEventHandler.hoppingToMainActor {
                MainActor.assertIsolated()
                fired.resume()
            })
            timer.schedule(deadline: .now() + .milliseconds(10))
            timer.resume()
        }
    }
}
