import Foundation

/// 틱 타이머의 이벤트 핸들러를 만든다.
///
/// 타이머는 전용 직렬 큐에서 발화한다. `@MainActor` 타입의 메서드 안에서 만든 클로저를
/// `setEventHandler` 에 그대로 넘기면, 그 매개변수 타입(`DispatchSourceHandler`)이 `@Sendable`
/// 이 아니라서 클로저가 메인 액터 격리를 물려받는다. Swift 6 은 엄격 동시성을 채택하지 않은
/// 모듈(Dispatch)로 넘기는 격리 클로저의 진입부에 실행자 검사를 넣으므로, 전용 큐에서의 첫
/// 발화가 트랩으로 끝난다. 비격리인 이 함수 안에서 만든 핸들러는 어느 격리도 물려받지 않고,
/// 일은 메인 액터로 명시적으로 넘어간다.
enum TickEventHandler {
    static func hoppingToMainActor(
        _ work: @escaping @MainActor @Sendable () async -> Void
    ) -> @Sendable () -> Void {
        { Task { @MainActor in await work() } }
    }
}
