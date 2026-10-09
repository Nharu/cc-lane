import Foundation

/// 시계 두 개를 한 번에 읽은 값. 입력 신선도와 깨어남을 이 쌍의 차로 잰다.
struct ClockMark: Sendable, Equatable {
    /// 잠을 세는 시계.
    let continuous: Duration
    /// 잠자는 동안 멈추는 시계.
    let suspending: Duration

    init(continuous: Duration, suspending: Duration) {
        self.continuous = continuous
        self.suspending = suspending
    }

    static func read(_ clocks: any SchedulerClocks) -> ClockMark {
        ClockMark(continuous: clocks.continuous(), suspending: clocks.suspending())
    }

    /// `earlier` 이후 잠이 있었는가. 잠을 세는 시계만 그만큼 더 나아간다.
    func slept(since earlier: ClockMark, epsilon: Duration = WakeDetector.epsilon) -> Bool {
        (continuous - earlier.continuous) - (suspending - earlier.suspending) > epsilon
    }
}

/// 깨어남 감지. 엔진 안의 시계 쌍만으로 하며, 앱의 잠자기 알림에 기대지 않는다.
///
/// 시작도 깨어남으로 센다 — 앞선 프로세스가 잠들기 전에 읽은 입력이 남아 있지 않다는 것을 증명할 길이
/// 없다. `noteWake()` 는 무효화를 더할 수만 있다. 앱이 그것을 부르는 것을 잊어도 시계 쌍이 같은 잠을
/// 잡는다.
struct WakeDetector: Sendable, Equatable {
    /// 잠 없이 2초 동안 잰 두 시계 차의 잡음은 나노초 단위다.
    static let epsilon: Duration = .seconds(2)

    private var last: ClockMark?
    /// 마지막 깨어남의 벽시계 epoch. 이보다 늦게 쓰인 사용량 파일만 쓸 수 있다.
    private(set) var wakeEpoch: Double = 0
    /// 앞 관측 뒤에 들어온 깨어남 힌트.
    private var hinted = false

    init() {}

    /// 틱마다 부른다. 이번 관측이 깨어남이면 true.
    mutating func observe(_ mark: ClockMark, wall: Double) -> Bool {
        defer {
            last = mark
            hinted = false
        }
        let woke: Bool
        if let last {
            woke = hinted || mark.slept(since: last)
        } else {
            woke = true
        }
        if woke { wakeEpoch = max(wakeEpoch, wall) }
        return woke
    }

    /// 앱이 준 깨어남 힌트. 무효화를 더할 뿐 시계 쌍의 판정을 지우지 않는다.
    mutating func noteWake(wall: Double) {
        hinted = true
        wakeEpoch = max(wakeEpoch, wall)
    }

    /// 앞 관측 뒤에 힌트가 들어왔는가. 제출 직전의 신선도 가드가 본다.
    var hintPending: Bool { hinted }
}
