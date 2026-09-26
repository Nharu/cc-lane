import Foundation

/// 레거시 스왑 도구가 쓰는 generation 필드의 이름.
///
/// **이름은 주입받는다.** 엔진 소스에는 그 이름이 문면으로 등장할 수 없고(빌드 가드), 그래서 조립
/// 지점이나 시험이 넘긴다. 받는 자리에서 그 이름이 정말 양보한 필드인지를 확인한다 — 레인
/// generation 키나 계열 밖의 이름을 넘기면 값이 만들어지지 않으므로, 인터록이 엉뚱한 필드를 보고
/// 「레거시가 움직이지 않았다」고 판정하는 경로가 없다.
struct LegacyGenerationField: Equatable, Sendable {
    let name: String

    init?(_ name: String) {
        guard LaneGenerationWriter.rejection(forKey: name) == .cededToLegacy(name) else { return nil }
        self.name = name
    }
}

/// 레거시 generation 필드의 관측값.
enum LegacyGenerationReading: Equatable, Sendable {
    case absent
    case value(Int64)
}

/// 레거시 인터록을 판정할 수 없는 이유.
enum LegacyInterlockFault: Error, Equatable, Sendable {
    case documentUnreadable(path: String)
    case documentUnparsable(path: String)
    /// 필드가 있으나 정수가 아니다. 레거시 도구가 쓰는 모양이 아니므로 누가 썼는지 알 수 없다.
    case fieldMalformed(path: String)
}

/// 인터록 판정.
enum LegacyInterlockVerdict: Equatable, Sendable {
    case allow
    /// 사람이 레인을 본 뒤 레거시 도구가 그 레인을 스왑했다.
    case refusedLegacyMoved(from: LegacyGenerationReading, to: LegacyGenerationReading)
    case refusedUndecidable(LegacyInterlockFault)
}

/// 레거시 스왑 도구와의 공존 인터록.
///
/// 레거시 도구는 이쪽의 락을 잡지 않으므로 두 도구 사이에는 상호 배제가 없다. 이 인터록이 대신
/// 잡는 것은 **사람이 레인 상태를 본 시점과 재바인딩을 실행하는 시점 사이에 레거시 도구가 그
/// 레인을 스왑했는가**다. 레거시 도구는 스왑마다 자기 generation 필드를 올리므로, 두 시점의 값이
/// 다르면 사람이 본 계정 상태는 이미 낡았고 그 위의 재바인딩은 레거시가 방금 묶은 계정의 토큰을
/// 엉뚱한 파킹 슬롯으로 옮긴다.
///
/// 판정할 수 없으면(문서를 읽을 수 없거나 필드가 정수가 아니면) 거절한다.
struct LegacyCoexistenceInterlock: Sendable {
    let field: LegacyGenerationField

    init(field: LegacyGenerationField) {
        self.field = field
    }

    func observe(documentFile: URL) -> Result<LegacyGenerationReading, LegacyInterlockFault> {
        guard let data = try? Data(contentsOf: documentFile) else {
            return .failure(.documentUnreadable(path: documentFile.path))
        }
        guard let tree = try? CanonJSON.parse(data), case .object(let document) = tree else {
            return .failure(.documentUnparsable(path: documentFile.path))
        }
        switch document.get(field.name) {
        case .absent:
            return .success(.absent)
        case .present(.number(let number)):
            guard let value = number.int64Value else { return .failure(.fieldMalformed(path: documentFile.path)) }
            return .success(.value(value))
        case .present:
            return .failure(.fieldMalformed(path: documentFile.path))
        }
    }

    func admit(documentFile: URL, since observed: LegacyGenerationReading) -> LegacyInterlockVerdict {
        switch observe(documentFile: documentFile) {
        case .failure(let fault):
            return .refusedUndecidable(fault)
        case .success(let now):
            return now == observed ? .allow : .refusedLegacyMoved(from: observed, to: now)
        }
    }
}
