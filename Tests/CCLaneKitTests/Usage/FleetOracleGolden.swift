import Foundation

/// 고치지 않은 fleet 트래커 판독을 합성 plist 에 돌린 결과와, 그 plist 를 다시 만들 재료. 데이터만 싣는다.
///
/// 페이로드 리터럴은 결정적 생성기가 만든 바이트를 옮긴 것이고, 생성기가 페이로드 파일을 쓴 사례는 그 파일의
/// sha256 을 함께 싣는다. 숫자 기대값은 Swift 가 아니라 따로 유도한 비트다 — 원시 값은 토큰을 binary64 로
/// 읽은 비트, 파생값은 퍼센트를 100 으로 나누고 시각에 978307200 을 더한 binary64 비트다. 사례 순서는 골든
/// 기록의 순서이며 실패 메시지의 순번이 그 자리를 가리킨다.
extension FleetGoldenCase {
    static let case01 = FleetGoldenCase(
        name: "data array",
        payload: .text([
            #"[{"name":"synthetic-A","organizationId":"00000000-0000-4000-8000-000000000001","claudeUsage":{"w"#,
            #"eeklyPercentage":57,"sessionPercentage":81,"lastUpdated":821692769.75,"weeklyResetTime":82177920"#,
            #"0.125,"sessionResetTime":821696400.5}},{"name":"synthetic-B","organizationId":"00000000-0000-400"#,
            #"0-8000-000000000002","claudeUsage":{"weeklyPercentage":12.5,"lastUpdated":821691000.0,"weeklyRes"#,
            #"etTime":821700000}},{"name":"synthetic-C","organizationId":"00000000-0000-4000-8000-000000000003"#,
            #"","claudeUsage":{"weeklyPercentage":40,"lastUpdated":821690999.5,"weeklyResetTime":821700000}},{"#,
            #""name":"synthetic-D","organizationId":"00000000-0000-4000-8000-000000000004","claudeUsage":{"wee"#,
            #"klyPercentage":40,"weeklyResetTime":821700000}},{"name":"synthetic-E","organizationId":"00000000"#,
            #"-0000-4000-8000-000000000005","claudeUsage":{"sessionPercentage":10,"lastUpdated":821692795.0}},"#,
            #"{"name":"synthetic-F","organizationId":"00000000-0000-4000-8000-000000000006","claudeUsage":{"we"#,
            #"eklyPercentage":"57","sessionPercentage":10,"lastUpdated":821692795.0}},{"name":"synthetic-G","o"#,
            #"rganizationId":"00000000-0000-4000-8000-000000000007","claudeUsage":{"weeklyPercentage":150,"ses"#,
            #"sionPercentage":100,"lastUpdated":821692799.8765432,"weeklyResetTime":821692800.0,"sessionResetT"#,
            #"ime":821696400.0}},{"name":"synthetic-I","claudeUsage":{"weeklyPercentage":33.333333333333336,"s"#,
            #"essionPercentage":0,"lastUpdated":821692740.0,"weeklyResetTime":821692900.0}}]"#,
        ].joined()),
        payloadSHA256: "58801d2c7777e8510d2deae2a5d150f949458d1c65322f8b873efdd06ef5d08a",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000001"),
                    weekly: .number(bits: 0x404c800000000000, token: "57"),
                    session: .number(bits: 0x4054400000000000, token: "81"),
                    weeklyReset: .number(bits: 0x41c87dad80100000, token: "821779200.125"),
                    sessionReset: .number(bits: 0x41c87d0bc8400000, token: "821696400.5"),
                    lastUpdated: .number(bits: 0x41c87d04b0e00000, token: "821692769.75")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000002"),
                    weekly: .number(bits: 0x4029000000000000, token: "12.5"),
                    session: .null,
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d013c000000, token: "821691000.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000007"),
                    weekly: .number(bits: 0x4062c00000000000, token: "150"),
                    session: .number(bits: 0x4059000000000000, token: "100"),
                    weeklyReset: .number(bits: 0x41c87d04c0000000, token: "821692800.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bff03291, token: "821692799.8765432")),
                GoldenRow(
                    org: .notHashed("null"),
                    weekly: .number(bits: 0x4040aaaaaaaaaaab, token: "33.333333333333336"),
                    session: .number(bits: 0x0000000000000000, token: "0"),
                    weeklyReset: .number(bits: 0x41c87d04f2000000, token: "821692900.0"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04a2000000, token: "821692740.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000001", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fe9eb851eb851ec, resetsAt: 0x41dad27804200000, observedAt: 0x41dad27478700000),
                    sevenDay: .window(utilization: 0x3fe23d70a3d70a3d, resetsAt: 0x41dad2c8e0080000, observedAt: 0x41dad27478700000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000002", row: 2, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fc0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000007", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ff81948),
                    sevenDay: .window(utilization: 0x3ff8000000000000, resetsAt: 0x41dad27480000000, observedAt: 0x41dad2747ff81948),
                    exhaustedUntil: 0x41dad27804000000),
            ]))

    static let case02 = FleetGoldenCase(
        name: "string base64",
        payload: .text([
            #"[{"name":"synthetic-A","organizationId":"00000000-0000-4000-8000-000000000001","claudeUsage":{"w"#,
            #"eeklyPercentage":57,"sessionPercentage":81,"lastUpdated":821692769.75,"weeklyResetTime":82177920"#,
            #"0.125,"sessionResetTime":821696400.5}},{"name":"synthetic-B","organizationId":"00000000-0000-400"#,
            #"0-8000-000000000002","claudeUsage":{"weeklyPercentage":12.5,"lastUpdated":821691000.0,"weeklyRes"#,
            #"etTime":821700000}},{"name":"synthetic-C","organizationId":"00000000-0000-4000-8000-000000000003"#,
            #"","claudeUsage":{"weeklyPercentage":40,"lastUpdated":821690999.5,"weeklyResetTime":821700000}},{"#,
            #""name":"synthetic-D","organizationId":"00000000-0000-4000-8000-000000000004","claudeUsage":{"wee"#,
            #"klyPercentage":40,"weeklyResetTime":821700000}},{"name":"synthetic-E","organizationId":"00000000"#,
            #"-0000-4000-8000-000000000005","claudeUsage":{"sessionPercentage":10,"lastUpdated":821692795.0}},"#,
            #"{"name":"synthetic-F","organizationId":"00000000-0000-4000-8000-000000000006","claudeUsage":{"we"#,
            #"eklyPercentage":"57","sessionPercentage":10,"lastUpdated":821692795.0}},{"name":"synthetic-G","o"#,
            #"rganizationId":"00000000-0000-4000-8000-000000000007","claudeUsage":{"weeklyPercentage":150,"ses"#,
            #"sionPercentage":100,"lastUpdated":821692799.8765432,"weeklyResetTime":821692800.0,"sessionResetT"#,
            #"ime":821696400.0}},{"name":"synthetic-I","claudeUsage":{"weeklyPercentage":33.333333333333336,"s"#,
            #"essionPercentage":0,"lastUpdated":821692740.0,"weeklyResetTime":821692900.0}}]"#,
        ].joined()),
        payloadSHA256: "58801d2c7777e8510d2deae2a5d150f949458d1c65322f8b873efdd06ef5d08a",
        container: .base64String,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000001"),
                    weekly: .number(bits: 0x404c800000000000, token: "57"),
                    session: .number(bits: 0x4054400000000000, token: "81"),
                    weeklyReset: .number(bits: 0x41c87dad80100000, token: "821779200.125"),
                    sessionReset: .number(bits: 0x41c87d0bc8400000, token: "821696400.5"),
                    lastUpdated: .number(bits: 0x41c87d04b0e00000, token: "821692769.75")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000002"),
                    weekly: .number(bits: 0x4029000000000000, token: "12.5"),
                    session: .null,
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d013c000000, token: "821691000.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000007"),
                    weekly: .number(bits: 0x4062c00000000000, token: "150"),
                    session: .number(bits: 0x4059000000000000, token: "100"),
                    weeklyReset: .number(bits: 0x41c87d04c0000000, token: "821692800.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bff03291, token: "821692799.8765432")),
                GoldenRow(
                    org: .notHashed("null"),
                    weekly: .number(bits: 0x4040aaaaaaaaaaab, token: "33.333333333333336"),
                    session: .number(bits: 0x0000000000000000, token: "0"),
                    weeklyReset: .number(bits: 0x41c87d04f2000000, token: "821692900.0"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04a2000000, token: "821692740.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000001", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fe9eb851eb851ec, resetsAt: 0x41dad27804200000, observedAt: 0x41dad27478700000),
                    sevenDay: .window(utilization: 0x3fe23d70a3d70a3d, resetsAt: 0x41dad2c8e0080000, observedAt: 0x41dad27478700000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000002", row: 2, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fc0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000007", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ff81948),
                    sevenDay: .window(utilization: 0x3ff8000000000000, resetsAt: 0x41dad27480000000, observedAt: 0x41dad2747ff81948),
                    exhaustedUntil: 0x41dad27804000000),
            ]))

    static let case03 = FleetGoldenCase(
        name: "string base64 wrapped76",
        payload: .text([
            #"[{"name":"synthetic-A","organizationId":"00000000-0000-4000-8000-000000000001","claudeUsage":{"w"#,
            #"eeklyPercentage":57,"sessionPercentage":81,"lastUpdated":821692769.75,"weeklyResetTime":82177920"#,
            #"0.125,"sessionResetTime":821696400.5}},{"name":"synthetic-B","organizationId":"00000000-0000-400"#,
            #"0-8000-000000000002","claudeUsage":{"weeklyPercentage":12.5,"lastUpdated":821691000.0,"weeklyRes"#,
            #"etTime":821700000}},{"name":"synthetic-C","organizationId":"00000000-0000-4000-8000-000000000003"#,
            #"","claudeUsage":{"weeklyPercentage":40,"lastUpdated":821690999.5,"weeklyResetTime":821700000}},{"#,
            #""name":"synthetic-D","organizationId":"00000000-0000-4000-8000-000000000004","claudeUsage":{"wee"#,
            #"klyPercentage":40,"weeklyResetTime":821700000}},{"name":"synthetic-E","organizationId":"00000000"#,
            #"-0000-4000-8000-000000000005","claudeUsage":{"sessionPercentage":10,"lastUpdated":821692795.0}},"#,
            #"{"name":"synthetic-F","organizationId":"00000000-0000-4000-8000-000000000006","claudeUsage":{"we"#,
            #"eklyPercentage":"57","sessionPercentage":10,"lastUpdated":821692795.0}},{"name":"synthetic-G","o"#,
            #"rganizationId":"00000000-0000-4000-8000-000000000007","claudeUsage":{"weeklyPercentage":150,"ses"#,
            #"sionPercentage":100,"lastUpdated":821692799.8765432,"weeklyResetTime":821692800.0,"sessionResetT"#,
            #"ime":821696400.0}},{"name":"synthetic-I","claudeUsage":{"weeklyPercentage":33.333333333333336,"s"#,
            #"essionPercentage":0,"lastUpdated":821692740.0,"weeklyResetTime":821692900.0}}]"#,
        ].joined()),
        payloadSHA256: "58801d2c7777e8510d2deae2a5d150f949458d1c65322f8b873efdd06ef5d08a",
        container: .base64StringWrapped76,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000001"),
                    weekly: .number(bits: 0x404c800000000000, token: "57"),
                    session: .number(bits: 0x4054400000000000, token: "81"),
                    weeklyReset: .number(bits: 0x41c87dad80100000, token: "821779200.125"),
                    sessionReset: .number(bits: 0x41c87d0bc8400000, token: "821696400.5"),
                    lastUpdated: .number(bits: 0x41c87d04b0e00000, token: "821692769.75")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000002"),
                    weekly: .number(bits: 0x4029000000000000, token: "12.5"),
                    session: .null,
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d013c000000, token: "821691000.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000007"),
                    weekly: .number(bits: 0x4062c00000000000, token: "150"),
                    session: .number(bits: 0x4059000000000000, token: "100"),
                    weeklyReset: .number(bits: 0x41c87d04c0000000, token: "821692800.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bff03291, token: "821692799.8765432")),
                GoldenRow(
                    org: .notHashed("null"),
                    weekly: .number(bits: 0x4040aaaaaaaaaaab, token: "33.333333333333336"),
                    session: .number(bits: 0x0000000000000000, token: "0"),
                    weeklyReset: .number(bits: 0x41c87d04f2000000, token: "821692900.0"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04a2000000, token: "821692740.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000001", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fe9eb851eb851ec, resetsAt: 0x41dad27804200000, observedAt: 0x41dad27478700000),
                    sevenDay: .window(utilization: 0x3fe23d70a3d70a3d, resetsAt: 0x41dad2c8e0080000, observedAt: 0x41dad27478700000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000002", row: 2, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fc0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000007", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ff81948),
                    sevenDay: .window(utilization: 0x3ff8000000000000, resetsAt: 0x41dad27480000000, observedAt: 0x41dad2747ff81948),
                    exhaustedUntil: 0x41dad27804000000),
            ]))

    static let case04 = FleetGoldenCase(
        name: "xml plist data array",
        payload: .text([
            #"[{"name":"synthetic-A","organizationId":"00000000-0000-4000-8000-000000000001","claudeUsage":{"w"#,
            #"eeklyPercentage":57,"sessionPercentage":81,"lastUpdated":821692769.75,"weeklyResetTime":82177920"#,
            #"0.125,"sessionResetTime":821696400.5}},{"name":"synthetic-B","organizationId":"00000000-0000-400"#,
            #"0-8000-000000000002","claudeUsage":{"weeklyPercentage":12.5,"lastUpdated":821691000.0,"weeklyRes"#,
            #"etTime":821700000}},{"name":"synthetic-C","organizationId":"00000000-0000-4000-8000-000000000003"#,
            #"","claudeUsage":{"weeklyPercentage":40,"lastUpdated":821690999.5,"weeklyResetTime":821700000}},{"#,
            #""name":"synthetic-D","organizationId":"00000000-0000-4000-8000-000000000004","claudeUsage":{"wee"#,
            #"klyPercentage":40,"weeklyResetTime":821700000}},{"name":"synthetic-E","organizationId":"00000000"#,
            #"-0000-4000-8000-000000000005","claudeUsage":{"sessionPercentage":10,"lastUpdated":821692795.0}},"#,
            #"{"name":"synthetic-F","organizationId":"00000000-0000-4000-8000-000000000006","claudeUsage":{"we"#,
            #"eklyPercentage":"57","sessionPercentage":10,"lastUpdated":821692795.0}},{"name":"synthetic-G","o"#,
            #"rganizationId":"00000000-0000-4000-8000-000000000007","claudeUsage":{"weeklyPercentage":150,"ses"#,
            #"sionPercentage":100,"lastUpdated":821692799.8765432,"weeklyResetTime":821692800.0,"sessionResetT"#,
            #"ime":821696400.0}},{"name":"synthetic-I","claudeUsage":{"weeklyPercentage":33.333333333333336,"s"#,
            #"essionPercentage":0,"lastUpdated":821692740.0,"weeklyResetTime":821692900.0}}]"#,
        ].joined()),
        payloadSHA256: "58801d2c7777e8510d2deae2a5d150f949458d1c65322f8b873efdd06ef5d08a",
        container: .data,
        format: .xml,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000001"),
                    weekly: .number(bits: 0x404c800000000000, token: "57"),
                    session: .number(bits: 0x4054400000000000, token: "81"),
                    weeklyReset: .number(bits: 0x41c87dad80100000, token: "821779200.125"),
                    sessionReset: .number(bits: 0x41c87d0bc8400000, token: "821696400.5"),
                    lastUpdated: .number(bits: 0x41c87d04b0e00000, token: "821692769.75")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000002"),
                    weekly: .number(bits: 0x4029000000000000, token: "12.5"),
                    session: .null,
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d013c000000, token: "821691000.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000007"),
                    weekly: .number(bits: 0x4062c00000000000, token: "150"),
                    session: .number(bits: 0x4059000000000000, token: "100"),
                    weeklyReset: .number(bits: 0x41c87d04c0000000, token: "821692800.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bff03291, token: "821692799.8765432")),
                GoldenRow(
                    org: .notHashed("null"),
                    weekly: .number(bits: 0x4040aaaaaaaaaaab, token: "33.333333333333336"),
                    session: .number(bits: 0x0000000000000000, token: "0"),
                    weeklyReset: .number(bits: 0x41c87d04f2000000, token: "821692900.0"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04a2000000, token: "821692740.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000001", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fe9eb851eb851ec, resetsAt: 0x41dad27804200000, observedAt: 0x41dad27478700000),
                    sevenDay: .window(utilization: 0x3fe23d70a3d70a3d, resetsAt: 0x41dad2c8e0080000, observedAt: 0x41dad27478700000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000002", row: 2, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fc0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000007", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ff81948),
                    sevenDay: .window(utilization: 0x3ff8000000000000, resetsAt: 0x41dad27480000000, observedAt: 0x41dad2747ff81948),
                    exhaustedUntil: 0x41dad27804000000),
            ]))

    static let case05 = FleetGoldenCase(
        name: "data object",
        payload: .text([
            #"{"z":{"name":"synthetic-z","organizationId":"00000000-0000-4000-8000-000000000011","claudeUsage""#,
            #":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":82170"#,
            #"0000,"sessionResetTime":821696400}},"a":{"name":"synthetic-a","organizationId":"00000000-0000-40"#,
            #"00-8000-000000000012","claudeUsage":{"weeklyPercentage":11,"sessionPercentage":21,"lastUpdated":"#,
            #"821692795.0,"weeklyResetTime":821700001,"sessionResetTime":821696401}}}"#,
        ].joined()),
        payloadSHA256: "eab11818f1cfcb563d6e200bb70d04483eceed01d7e5f7eb78a1b5fe2f938acb",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000011"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000012"),
                    weekly: .number(bits: 0x4026000000000000, token: "11"),
                    session: .number(bits: 0x4035000000000000, token: "21"),
                    weeklyReset: .number(bits: 0x41c87d12d0800000, token: "821700001"),
                    sessionReset: .number(bits: 0x41c87d0bc8800000, token: "821696401"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000011", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000012", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fcae147ae147ae1, resetsAt: 0x41dad27804400000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fbc28f5c28f5c29, resetsAt: 0x41dad27b88400000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case06 = FleetGoldenCase(
        name: "data array at now plus one",
        payload: .text([
            #"[{"name":"synthetic-A","organizationId":"00000000-0000-4000-8000-000000000001","claudeUsage":{"w"#,
            #"eeklyPercentage":57,"sessionPercentage":81,"lastUpdated":821692769.75,"weeklyResetTime":82177920"#,
            #"0.125,"sessionResetTime":821696400.5}},{"name":"synthetic-B","organizationId":"00000000-0000-400"#,
            #"0-8000-000000000002","claudeUsage":{"weeklyPercentage":12.5,"lastUpdated":821691000.0,"weeklyRes"#,
            #"etTime":821700000}},{"name":"synthetic-C","organizationId":"00000000-0000-4000-8000-000000000003"#,
            #"","claudeUsage":{"weeklyPercentage":40,"lastUpdated":821690999.5,"weeklyResetTime":821700000}},{"#,
            #""name":"synthetic-D","organizationId":"00000000-0000-4000-8000-000000000004","claudeUsage":{"wee"#,
            #"klyPercentage":40,"weeklyResetTime":821700000}},{"name":"synthetic-E","organizationId":"00000000"#,
            #"-0000-4000-8000-000000000005","claudeUsage":{"sessionPercentage":10,"lastUpdated":821692795.0}},"#,
            #"{"name":"synthetic-F","organizationId":"00000000-0000-4000-8000-000000000006","claudeUsage":{"we"#,
            #"eklyPercentage":"57","sessionPercentage":10,"lastUpdated":821692795.0}},{"name":"synthetic-G","o"#,
            #"rganizationId":"00000000-0000-4000-8000-000000000007","claudeUsage":{"weeklyPercentage":150,"ses"#,
            #"sionPercentage":100,"lastUpdated":821692799.8765432,"weeklyResetTime":821692800.0,"sessionResetT"#,
            #"ime":821696400.0}},{"name":"synthetic-I","claudeUsage":{"weeklyPercentage":33.333333333333336,"s"#,
            #"essionPercentage":0,"lastUpdated":821692740.0,"weeklyResetTime":821692900.0}}]"#,
        ].joined()),
        payloadSHA256: nil,
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000001,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000001"),
                    weekly: .number(bits: 0x404c800000000000, token: "57"),
                    session: .number(bits: 0x4054400000000000, token: "81"),
                    weeklyReset: .number(bits: 0x41c87dad80100000, token: "821779200.125"),
                    sessionReset: .number(bits: 0x41c87d0bc8400000, token: "821696400.5"),
                    lastUpdated: .number(bits: 0x41c87d04b0e00000, token: "821692769.75")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000007"),
                    weekly: .number(bits: 0x4062c00000000000, token: "150"),
                    session: .number(bits: 0x4059000000000000, token: "100"),
                    weeklyReset: .number(bits: 0x41c87d04c0000000, token: "821692800.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bff03291, token: "821692799.8765432")),
                GoldenRow(
                    org: .notHashed("null"),
                    weekly: .number(bits: 0x4040aaaaaaaaaaab, token: "33.333333333333336"),
                    session: .number(bits: 0x0000000000000000, token: "0"),
                    weeklyReset: .number(bits: 0x41c87d04f2000000, token: "821692900.0"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04a2000000, token: "821692740.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000001", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fe9eb851eb851ec, resetsAt: 0x41dad27804200000, observedAt: 0x41dad27478700000),
                    sevenDay: .window(utilization: 0x3fe23d70a3d70a3d, resetsAt: 0x41dad2c8e0080000, observedAt: 0x41dad27478700000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000007", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ff81948),
                    sevenDay: .window(utilization: 0x3ff8000000000000, resetsAt: 0x41dad27480000000, observedAt: 0x41dad2747ff81948),
                    exhaustedUntil: 0x41dad27804000000),
            ]))

    static let case07 = FleetGoldenCase(
        name: "decimal percentages",
        payload: .text([
            #"[{"name":"synthetic-P33.3","organizationId":"00000000-0000-4000-8000-000000000020","claudeUsage""#,
            #":{"weeklyPercentage":33.3,"sessionPercentage":0.00001,"lastUpdated":821692795.0,"weeklyResetTime"#,
            #"":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P79.99999999999999","organizationI"#,
            #"d":"00000000-0000-4000-8000-000000000021","claudeUsage":{"weeklyPercentage":79.99999999999999,"s"#,
            #"essionPercentage":57,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":82"#,
            #"1696400}},{"name":"synthetic-P14.285714285714286","organizationId":"00000000-0000-4000-8000-0000"#,
            #"00000022","claudeUsage":{"weeklyPercentage":14.285714285714286,"sessionPercentage":0,"lastUpdate"#,
            #"d":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P0."#,
            #"00001","organizationId":"00000000-0000-4000-8000-000000000023","claudeUsage":{"weeklyPercentage""#,
            #":0.00001,"sessionPercentage":100,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionR"#,
            #"esetTime":821696400}},{"name":"synthetic-P57","organizationId":"00000000-0000-4000-8000-00000000"#,
            #"0024","claudeUsage":{"weeklyPercentage":57,"sessionPercentage":150,"lastUpdated":821692795.0,"we"#,
            #"eklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P0","organizationId":"#,
            #""00000000-0000-4000-8000-000000000025","claudeUsage":{"weeklyPercentage":0,"sessionPercentage":9"#,
            #"9.99999999999999,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696"#,
            #"400}},{"name":"synthetic-P100","organizationId":"00000000-0000-4000-8000-000000000026","claudeUs"#,
            #"age":{"weeklyPercentage":100,"sessionPercentage":0.1,"lastUpdated":821692795.0,"weeklyResetTime""#,
            #":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P150","organizationId":"00000000-00"#,
            #"00-4000-8000-000000000027","claudeUsage":{"weeklyPercentage":150,"sessionPercentage":100.5,"last"#,
            #"Updated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthet"#,
            #"ic-P99.99999999999999","organizationId":"00000000-0000-4000-8000-000000000028","claudeUsage":{"w"#,
            #"eeklyPercentage":99.99999999999999,"sessionPercentage":-3,"lastUpdated":821692795.0,"weeklyReset"#,
            #"Time":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P0.1","organizationId":"000000"#,
            #"00-0000-4000-8000-000000000029","claudeUsage":{"weeklyPercentage":0.1,"sessionPercentage":33.333"#,
            #"333333333336,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}"#,
            #"},{"name":"synthetic-P100.5","organizationId":"00000000-0000-4000-8000-00000000002a","claudeUsag"#,
            #"e":{"weeklyPercentage":100.5,"sessionPercentage":0.001,"lastUpdated":821692795.0,"weeklyResetTim"#,
            #"e":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P-3","organizationId":"00000000-0"#,
            #"000-4000-8000-00000000002b","claudeUsage":{"weeklyPercentage":-3,"sessionPercentage":7,"lastUpda"#,
            #"ted":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P"#,
            #"33.333333333333336","organizationId":"00000000-0000-4000-8000-00000000002c","claudeUsage":{"week"#,
            #"lyPercentage":33.333333333333336,"sessionPercentage":12.5,"lastUpdated":821692795.0,"weeklyReset"#,
            #"Time":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P0.001","organizationId":"0000"#,
            #"0000-0000-4000-8000-00000000002d","claudeUsage":{"weeklyPercentage":0.001,"sessionPercentage":5."#,
            #"0,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":""#,
            #"synthetic-P7","organizationId":"00000000-0000-4000-8000-00000000002e","claudeUsage":{"weeklyPerc"#,
            #"entage":7,"sessionPercentage":1e2,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"session"#,
            #"ResetTime":821696400}},{"name":"synthetic-P12.5","organizationId":"00000000-0000-4000-8000-00000"#,
            #"000002f","claudeUsage":{"weeklyPercentage":12.5,"sessionPercentage":1E-5,"lastUpdated":821692795"#,
            #".0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P5.0","organiza"#,
            #"tionId":"00000000-0000-4000-8000-000000000030","claudeUsage":{"weeklyPercentage":5.0,"sessionPer"#,
            #"centage":1.0e+1,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":8216964"#,
            #"00}},{"name":"synthetic-P1e2","organizationId":"00000000-0000-4000-8000-000000000031","claudeUsa"#,
            #"ge":{"weeklyPercentage":1e2,"sessionPercentage":33.3,"lastUpdated":821692795.0,"weeklyResetTime""#,
            #":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P1E-5","organizationId":"00000000-0"#,
            #"000-4000-8000-000000000032","claudeUsage":{"weeklyPercentage":1E-5,"sessionPercentage":79.999999"#,
            #"99999999,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{""#,
            #"name":"synthetic-P1.0e+1","organizationId":"00000000-0000-4000-8000-000000000033","claudeUsage":"#,
            #"{"weeklyPercentage":1.0e+1,"sessionPercentage":14.285714285714286,"lastUpdated":821692795.0,"wee"#,
            #"klyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-P137-104","organizatio"#,
            #"nId":"00000000-0000-4000-8000-000000000050","claudeUsage":{"weeklyPercentage":137,"sessionPercen"#,
            #"tage":104,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "22ec920695e4d6200f6b53485033445a06afdf559c01f6cf5603399768a6585f",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000020"),
                    weekly: .number(bits: 0x4040a66666666666, token: "33.3"),
                    session: .number(bits: 0x3ee4f8b588e368f1, token: "0.00001"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000021"),
                    weekly: .number(bits: 0x4053ffffffffffff, token: "79.99999999999999"),
                    session: .number(bits: 0x404c800000000000, token: "57"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000022"),
                    weekly: .number(bits: 0x402c924924924925, token: "14.285714285714286"),
                    session: .number(bits: 0x0000000000000000, token: "0"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000023"),
                    weekly: .number(bits: 0x3ee4f8b588e368f1, token: "0.00001"),
                    session: .number(bits: 0x4059000000000000, token: "100"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000024"),
                    weekly: .number(bits: 0x404c800000000000, token: "57"),
                    session: .number(bits: 0x4062c00000000000, token: "150"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000025"),
                    weekly: .number(bits: 0x0000000000000000, token: "0"),
                    session: .number(bits: 0x4058ffffffffffff, token: "99.99999999999999"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000026"),
                    weekly: .number(bits: 0x4059000000000000, token: "100"),
                    session: .number(bits: 0x3fb999999999999a, token: "0.1"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000027"),
                    weekly: .number(bits: 0x4062c00000000000, token: "150"),
                    session: .number(bits: 0x4059200000000000, token: "100.5"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000028"),
                    weekly: .number(bits: 0x4058ffffffffffff, token: "99.99999999999999"),
                    session: .number(bits: 0xc008000000000000, token: "-3"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000029"),
                    weekly: .number(bits: 0x3fb999999999999a, token: "0.1"),
                    session: .number(bits: 0x4040aaaaaaaaaaab, token: "33.333333333333336"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000002a"),
                    weekly: .number(bits: 0x4059200000000000, token: "100.5"),
                    session: .number(bits: 0x3f50624dd2f1a9fc, token: "0.001"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000002b"),
                    weekly: .number(bits: 0xc008000000000000, token: "-3"),
                    session: .number(bits: 0x401c000000000000, token: "7"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000002c"),
                    weekly: .number(bits: 0x4040aaaaaaaaaaab, token: "33.333333333333336"),
                    session: .number(bits: 0x4029000000000000, token: "12.5"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000002d"),
                    weekly: .number(bits: 0x3f50624dd2f1a9fc, token: "0.001"),
                    session: .number(bits: 0x4014000000000000, token: "5.0"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000002e"),
                    weekly: .number(bits: 0x401c000000000000, token: "7"),
                    session: .number(bits: 0x4059000000000000, token: "1E+2"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000002f"),
                    weekly: .number(bits: 0x4029000000000000, token: "12.5"),
                    session: .number(bits: 0x3ee4f8b588e368f1, token: "0.00001"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000030"),
                    weekly: .number(bits: 0x4014000000000000, token: "5.0"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000031"),
                    weekly: .number(bits: 0x4059000000000000, token: "1E+2"),
                    session: .number(bits: 0x4040a66666666666, token: "33.3"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000032"),
                    weekly: .number(bits: 0x3ee4f8b588e368f1, token: "0.00001"),
                    session: .number(bits: 0x4053ffffffffffff, token: "79.99999999999999"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000033"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x402c924924924925, token: "14.285714285714286"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000050"),
                    weekly: .number(bits: 0x4061200000000000, token: "137"),
                    session: .number(bits: 0x405a000000000000, token: "104"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000020", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3e7ad7f29abcaf49, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd54fdf3b645a1c, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000021", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fe23d70a3d70a3d, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fe9999999999998, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000022", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fc2492492492493, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000023", row: 4, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3e7ad7f29abcaf49, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27804000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000024", row: 5, seat: nil,
                    fiveHour: .window(utilization: 0x3ff8000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fe23d70a3d70a3d, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27804000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000025", row: 6, seat: nil,
                    fiveHour: .window(utilization: 0x3fefffffffffffff, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000026", row: 7, seat: nil,
                    fiveHour: .window(utilization: 0x3f50624dd2f1a9fc, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27b88000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000027", row: 8, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0147ae147ae14, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3ff8000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27b88000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000028", row: 9, seat: nil,
                    fiveHour: .window(utilization: 0xbf9eb851eb851eb8, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fefffffffffffff, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000029", row: 10, seat: nil,
                    fiveHour: .window(utilization: 0x3fd5555555555556, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3f50624dd2f1a9fc, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000002a", row: 11, seat: nil,
                    fiveHour: .window(utilization: 0x3ee4f8b588e368f1, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3ff0147ae147ae14, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27b88000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000002b", row: 12, seat: nil,
                    fiveHour: .window(utilization: 0x3fb1eb851eb851ec, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0xbf9eb851eb851eb8, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000002c", row: 13, seat: nil,
                    fiveHour: .window(utilization: 0x3fc0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd5555555555556, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000002d", row: 14, seat: nil,
                    fiveHour: .window(utilization: 0x3fa999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3ee4f8b588e368f1, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000002e", row: 15, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb1eb851eb851ec, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27804000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000002f", row: 16, seat: nil,
                    fiveHour: .window(utilization: 0x3e7ad7f29abcaf49, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fc0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000030", row: 17, seat: nil,
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fa999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000031", row: 18, seat: nil,
                    fiveHour: .window(utilization: 0x3fd54fdf3b645a1c, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27b88000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000032", row: 19, seat: nil,
                    fiveHour: .window(utilization: 0x3fe9999999999998, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3e7ad7f29abcaf49, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000033", row: 20, seat: nil,
                    fiveHour: .window(utilization: 0x3fc2492492492493, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000050", row: 21, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0a3d70a3d70a4, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3ff5eb851eb851ec, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27b88000000),
            ]))

    static let case08 = FleetGoldenCase(
        name: "age boundary",
        payload: .text([
            #"[{"name":"synthetic-age1799","organizationId":"00000000-0000-4000-8000-000000000060","claudeUsag"#,
            #"e":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821691001.0,"weeklyResetTime":821"#,
            #"700000,"sessionResetTime":821696400}},{"name":"synthetic-age1799.9999999","organizationId":"0000"#,
            #"0000-0000-4000-8000-000000000061","claudeUsage":{"weeklyPercentage":11,"sessionPercentage":21,"l"#,
            #"astUpdated":821691000.0000001,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name""#,
            #":"synthetic-age1800","organizationId":"00000000-0000-4000-8000-000000000062","claudeUsage":{"wee"#,
            #"klyPercentage":12,"sessionPercentage":22,"lastUpdated":821691000.0,"weeklyResetTime":821700000,""#,
            #"sessionResetTime":821696400}},{"name":"synthetic-age1800.0000001","organizationId":"00000000-000"#,
            #"0-4000-8000-000000000063","claudeUsage":{"weeklyPercentage":13,"sessionPercentage":23,"lastUpdat"#,
            #"ed":821690999.9999999,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthe"#,
            #"tic-age1800.5","organizationId":"00000000-0000-4000-8000-000000000064","claudeUsage":{"weeklyPer"#,
            #"centage":14,"sessionPercentage":24,"lastUpdated":821690999.5,"weeklyResetTime":821700000,"sessio"#,
            #"nResetTime":821696400}},{"name":"synthetic-age1801","organizationId":"00000000-0000-4000-8000-00"#,
            #"0000000065","claudeUsage":{"weeklyPercentage":15,"sessionPercentage":25,"lastUpdated":821690999."#,
            #"0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-age-string","org"#,
            #"anizationId":"00000000-0000-4000-8000-000000000070","claudeUsage":{"weeklyPercentage":10,"sessio"#,
            #"nPercentage":20,"lastUpdated":"821691000","weeklyResetTime":821700000,"sessionResetTime":8216964"#,
            #"00}},{"name":"synthetic-age-null","organizationId":"00000000-0000-4000-8000-000000000071","claud"#,
            #"eUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":null,"weeklyResetTime":82170"#,
            #"0000,"sessionResetTime":821696400}},{"name":"synthetic-age-missing","organizationId":"00000000-0"#,
            #"000-4000-8000-000000000072","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"weeklyR"#,
            #"esetTime":821700000,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "7b19c6a997d75f62dc8abf699a87bc3b9d540495bc83b4a2fcf4c56d50cddeec",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000060"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013c800000, token: "821691001.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000061"),
                    weekly: .number(bits: 0x4026000000000000, token: "11"),
                    session: .number(bits: 0x4035000000000000, token: "21"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013c000001, token: "821691000.0000001")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000062"),
                    weekly: .number(bits: 0x4028000000000000, token: "12"),
                    session: .number(bits: 0x4036000000000000, token: "22"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013c000000, token: "821691000.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000063"),
                    weekly: .number(bits: 0x402a000000000000, token: "13"),
                    session: .number(bits: 0x4037000000000000, token: "23"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013bffffff, token: "821690999.9999999")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000060", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272be400000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be400000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000061", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fcae147ae147ae1, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272be000000),
                    sevenDay: .window(utilization: 0x3fbc28f5c28f5c29, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000062", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fcc28f5c28f5c29, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272be000000),
                    sevenDay: .window(utilization: 0x3fbeb851eb851eb8, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000063", row: 4, seat: nil,
                    fiveHour: .window(utilization: 0x3fcd70a3d70a3d71, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272be000000),
                    sevenDay: .window(utilization: 0x3fc0a3d70a3d70a4, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
            ]))

    static let case09 = FleetGoldenCase(
        name: "age boundary at now minus one",
        payload: .text([
            #"[{"name":"synthetic-age1799","organizationId":"00000000-0000-4000-8000-000000000060","claudeUsag"#,
            #"e":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821691001.0,"weeklyResetTime":821"#,
            #"700000,"sessionResetTime":821696400}},{"name":"synthetic-age1799.9999999","organizationId":"0000"#,
            #"0000-0000-4000-8000-000000000061","claudeUsage":{"weeklyPercentage":11,"sessionPercentage":21,"l"#,
            #"astUpdated":821691000.0000001,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name""#,
            #":"synthetic-age1800","organizationId":"00000000-0000-4000-8000-000000000062","claudeUsage":{"wee"#,
            #"klyPercentage":12,"sessionPercentage":22,"lastUpdated":821691000.0,"weeklyResetTime":821700000,""#,
            #"sessionResetTime":821696400}},{"name":"synthetic-age1800.0000001","organizationId":"00000000-000"#,
            #"0-4000-8000-000000000063","claudeUsage":{"weeklyPercentage":13,"sessionPercentage":23,"lastUpdat"#,
            #"ed":821690999.9999999,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthe"#,
            #"tic-age1800.5","organizationId":"00000000-0000-4000-8000-000000000064","claudeUsage":{"weeklyPer"#,
            #"centage":14,"sessionPercentage":24,"lastUpdated":821690999.5,"weeklyResetTime":821700000,"sessio"#,
            #"nResetTime":821696400}},{"name":"synthetic-age1801","organizationId":"00000000-0000-4000-8000-00"#,
            #"0000000065","claudeUsage":{"weeklyPercentage":15,"sessionPercentage":25,"lastUpdated":821690999."#,
            #"0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-age-string","org"#,
            #"anizationId":"00000000-0000-4000-8000-000000000070","claudeUsage":{"weeklyPercentage":10,"sessio"#,
            #"nPercentage":20,"lastUpdated":"821691000","weeklyResetTime":821700000,"sessionResetTime":8216964"#,
            #"00}},{"name":"synthetic-age-null","organizationId":"00000000-0000-4000-8000-000000000071","claud"#,
            #"eUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":null,"weeklyResetTime":82170"#,
            #"0000,"sessionResetTime":821696400}},{"name":"synthetic-age-missing","organizationId":"00000000-0"#,
            #"000-4000-8000-000000000072","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"weeklyR"#,
            #"esetTime":821700000,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: nil,
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1799999999,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000060"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013c800000, token: "821691001.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000061"),
                    weekly: .number(bits: 0x4026000000000000, token: "11"),
                    session: .number(bits: 0x4035000000000000, token: "21"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013c000001, token: "821691000.0000001")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000062"),
                    weekly: .number(bits: 0x4028000000000000, token: "12"),
                    session: .number(bits: 0x4036000000000000, token: "22"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013c000000, token: "821691000.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000063"),
                    weekly: .number(bits: 0x402a000000000000, token: "13"),
                    session: .number(bits: 0x4037000000000000, token: "23"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013bffffff, token: "821690999.9999999")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000064"),
                    weekly: .number(bits: 0x402c000000000000, token: "14"),
                    session: .number(bits: 0x4038000000000000, token: "24"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013bc00000, token: "821690999.5")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000065"),
                    weekly: .number(bits: 0x402e000000000000, token: "15"),
                    session: .number(bits: 0x4039000000000000, token: "25"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013b800000, token: "821690999.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000060", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272be400000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be400000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000061", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fcae147ae147ae1, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272be000000),
                    sevenDay: .window(utilization: 0x3fbc28f5c28f5c29, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000062", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fcc28f5c28f5c29, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272be000000),
                    sevenDay: .window(utilization: 0x3fbeb851eb851eb8, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000063", row: 4, seat: nil,
                    fiveHour: .window(utilization: 0x3fcd70a3d70a3d71, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272be000000),
                    sevenDay: .window(utilization: 0x3fc0a3d70a3d70a4, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be000000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000064", row: 5, seat: nil,
                    fiveHour: .window(utilization: 0x3fceb851eb851eb8, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272bde00000),
                    sevenDay: .window(utilization: 0x3fc1eb851eb851ec, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272bde00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000065", row: 6, seat: nil,
                    fiveHour: .window(utilization: 0x3fd0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272bdc00000),
                    sevenDay: .window(utilization: 0x3fc3333333333333, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272bdc00000),
                    exhaustedUntil: nil),
            ]))

    static let case10 = FleetGoldenCase(
        name: "age boundary at now plus one",
        payload: .text([
            #"[{"name":"synthetic-age1799","organizationId":"00000000-0000-4000-8000-000000000060","claudeUsag"#,
            #"e":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821691001.0,"weeklyResetTime":821"#,
            #"700000,"sessionResetTime":821696400}},{"name":"synthetic-age1799.9999999","organizationId":"0000"#,
            #"0000-0000-4000-8000-000000000061","claudeUsage":{"weeklyPercentage":11,"sessionPercentage":21,"l"#,
            #"astUpdated":821691000.0000001,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name""#,
            #":"synthetic-age1800","organizationId":"00000000-0000-4000-8000-000000000062","claudeUsage":{"wee"#,
            #"klyPercentage":12,"sessionPercentage":22,"lastUpdated":821691000.0,"weeklyResetTime":821700000,""#,
            #"sessionResetTime":821696400}},{"name":"synthetic-age1800.0000001","organizationId":"00000000-000"#,
            #"0-4000-8000-000000000063","claudeUsage":{"weeklyPercentage":13,"sessionPercentage":23,"lastUpdat"#,
            #"ed":821690999.9999999,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthe"#,
            #"tic-age1800.5","organizationId":"00000000-0000-4000-8000-000000000064","claudeUsage":{"weeklyPer"#,
            #"centage":14,"sessionPercentage":24,"lastUpdated":821690999.5,"weeklyResetTime":821700000,"sessio"#,
            #"nResetTime":821696400}},{"name":"synthetic-age1801","organizationId":"00000000-0000-4000-8000-00"#,
            #"0000000065","claudeUsage":{"weeklyPercentage":15,"sessionPercentage":25,"lastUpdated":821690999."#,
            #"0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-age-string","org"#,
            #"anizationId":"00000000-0000-4000-8000-000000000070","claudeUsage":{"weeklyPercentage":10,"sessio"#,
            #"nPercentage":20,"lastUpdated":"821691000","weeklyResetTime":821700000,"sessionResetTime":8216964"#,
            #"00}},{"name":"synthetic-age-null","organizationId":"00000000-0000-4000-8000-000000000071","claud"#,
            #"eUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":null,"weeklyResetTime":82170"#,
            #"0000,"sessionResetTime":821696400}},{"name":"synthetic-age-missing","organizationId":"00000000-0"#,
            #"000-4000-8000-000000000072","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"weeklyR"#,
            #"esetTime":821700000,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: nil,
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000001,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000060"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d013c800000, token: "821691001.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000060", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad272be400000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad272be400000),
                    exhaustedUntil: nil),
            ]))

    static let case11 = FleetGoldenCase(
        name: "field shapes",
        payload: .text([
            #"[{"name":"synthetic-T1-all-fields","organizationId":"00000000-0000-4000-8000-000000000080","clau"#,
            #"deUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTim"#,
            #"e":821779200.125,"sessionResetTime":821696400.5}},{"name":"synthetic-T2-no-session","organizatio"#,
            #"nId":"00000000-0000-4000-8000-000000000081","claudeUsage":{"weeklyPercentage":10,"lastUpdated":8"#,
            #"21692795.0,"weeklyResetTime":821779200.0}},{"name":"synthetic-T3-false-fields","organizationId":"#,
            #""00000000-0000-4000-8000-000000000082","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":"#,
            #"false,"lastUpdated":821692795.0,"weeklyResetTime":false,"sessionResetTime":false}},{"name":"synt"#,
            #"hetic-T4-zero-session","organizationId":"00000000-0000-4000-8000-000000000083","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":0,"lastUpdated":821692795.0,"weeklyResetTime":0,"session"#,
            #"ResetTime":0}},{"name":"synthetic-T5-string-session","organizationId":"00000000-0000-4000-8000-0"#,
            #"00000000084","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":"10","lastUpdated":8216927"#,
            #"95.0,"weeklyResetTime":"7","sessionResetTime":"8"}},{"name":"synthetic-T6-null-session","organiz"#,
            #"ationId":"00000000-0000-4000-8000-000000000085","claudeUsage":{"weeklyPercentage":10,"sessionPer"#,
            #"centage":null,"lastUpdated":821692795.0,"weeklyResetTime":null,"sessionResetTime":null}},{"name""#,
            #":"synthetic-T7-bool-weekly-not-admitted","organizationId":"00000000-0000-4000-8000-000000000086""#,
            #","claudeUsage":{"weeklyPercentage":true,"sessionPercentage":10,"lastUpdated":821692795.0}},{"nam"#,
            #"e":"synthetic-T8-null-weekly-not-admitted","organizationId":"00000000-0000-4000-8000-00000000008"#,
            #"7","claudeUsage":{"weeklyPercentage":null,"sessionPercentage":10,"lastUpdated":821692795.0}},{"c"#,
            #"laudeUsage":{"weeklyPercentage":10,"lastUpdated":821692795.0}},{"name":"","organizationId":"","c"#,
            #"laudeUsage":{"weeklyPercentage":11,"lastUpdated":821692795.0}},{"name":"synthetic-T11-upper-org""#,
            #","organizationId":"00000000-0000-4000-8000-0000000000AB","claudeUsage":{"weeklyPercentage":12,"s"#,
            #"essionPercentage":13,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":"#,
            #"821696400.0}}]"#,
        ].joined()),
        payloadSHA256: "3f8d2c5097d1588ec6cc6335a79939f97c0b36700531e9cb1dfd2c4f0cad93d0",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000080"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80100000, token: "821779200.125"),
                    sessionReset: .number(bits: 0x41c87d0bc8400000, token: "821696400.5"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000081"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .null,
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000082"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .null,
                    weeklyReset: .null,
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000083"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x0000000000000000, token: "0"),
                    weeklyReset: .number(bits: 0x0000000000000000, token: "0"),
                    sessionReset: .number(bits: 0x0000000000000000, token: "0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000084"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .nonNumber,
                    weeklyReset: .nonNumber,
                    sessionReset: .nonNumber,
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000085"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .null,
                    weeklyReset: .null,
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .notHashed("null"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .null,
                    weeklyReset: .null,
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .notHashed("\"\""),
                    weekly: .number(bits: 0x4026000000000000, token: "11"),
                    session: .null,
                    weeklyReset: .null,
                    sessionReset: .null,
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-0000000000AB"),
                    weekly: .number(bits: 0x4028000000000000, token: "12"),
                    session: .number(bits: 0x402a000000000000, token: "13"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000080", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804200000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad2c8e0080000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000081", row: 2, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000082", row: 3, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: nil, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000083", row: 4, seat: nil,
                    fiveHour: .window(utilization: 0x0000000000000000, resetsAt: 0x41cd27e440000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41cd27e440000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000084", row: 5, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: nil, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000085", row: 6, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: nil, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-0000000000AB", row: 9, seat: nil,
                    fiveHour: .window(utilization: 0x3fc0a3d70a3d70a4, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fbeb851eb851eb8, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case12 = FleetGoldenCase(
        name: "first weekly reset passed",
        payload: .text([
            #"[{"name":"synthetic-X-first-reset-passed","organizationId":"00000000-0000-4000-8000-00000000000a"#,
            #"","claudeUsage":{"weeklyPercentage":20,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyR"#,
            #"esetTime":821689200.0,"sessionResetTime":821696400.0}},{"name":"synthetic-X-second-alive","organ"#,
            #"izationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"weeklyPercentage":60,"sessionP"#,
            #"ercentage":30,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":8217072"#,
            #"00.0}},{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000000000b","cl"#,
            #"audeUsage":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetT"#,
            #"ime":821865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "0d7cdb2d5c44c6f699704a84303e9f54a90276c87c9b0f02a3094fe5e9d37dc8",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4034000000000000, token: "20"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .number(bits: 0x41c87cfdb8000000, token: "821689200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x404e000000000000, token: "60"),
                    session: .number(bits: 0x403e000000000000, token: "30"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: .fleet(2),
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad270fc000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case13 = FleetGoldenCase(
        name: "first weekly reset string",
        payload: .text([
            #"[{"name":"synthetic-X-first-reset-string","organizationId":"00000000-0000-4000-8000-00000000000a"#,
            #"","claudeUsage":{"weeklyPercentage":20,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyR"#,
            #"esetTime":"soon","sessionResetTime":821696400.0}},{"name":"synthetic-X-second-alive","organizati"#,
            #"onId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"weeklyPercentage":60,"sessionPercen"#,
            #"tage":30,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821707200.0}"#,
            #"},{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000000000b","claudeU"#,
            #"sage":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":"#,
            #"821865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "7ae2e65f627440336e020676464f4c733b7f6c1f4b7c6955c4d1b839f2678be5",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4034000000000000, token: "20"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .nonNumber,
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x404e000000000000, token: "60"),
                    session: .number(bits: 0x403e000000000000, token: "30"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: .fleet(2),
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fc999999999999a, resetsAt: nil, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case14 = FleetGoldenCase(
        name: "first weekly reset null",
        payload: .text([
            #"[{"name":"synthetic-X-first-reset-null","organizationId":"00000000-0000-4000-8000-00000000000a","#,
            #""claudeUsage":{"weeklyPercentage":20,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyRes"#,
            #"etTime":null,"sessionResetTime":821696400.0}},{"name":"synthetic-X-second-alive","organizationId"#,
            #"":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"weeklyPercentage":60,"sessionPercentage"#,
            #"":30,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821707200.0}},{""#,
            #"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000000000b","claudeUsage"#,
            #"":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":8218"#,
            #"65600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "f0cd2219ba5aabdc6e357da57c598c5490602f3b10eb1524b3120fc19d7a7552",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4034000000000000, token: "20"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .null,
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x404e000000000000, token: "60"),
                    session: .number(bits: 0x403e000000000000, token: "30"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: .fleet(2),
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fc999999999999a, resetsAt: nil, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case15 = FleetGoldenCase(
        name: "first weekly reset absent",
        payload: .text([
            #"[{"name":"synthetic-X-first-reset-absent","organizationId":"00000000-0000-4000-8000-00000000000a"#,
            #"","claudeUsage":{"weeklyPercentage":20,"sessionPercentage":10,"lastUpdated":821692795.0,"session"#,
            #"ResetTime":821696400.0}},{"name":"synthetic-X-second-alive","organizationId":"00000000-0000-4000"#,
            #"-8000-00000000000a","claudeUsage":{"weeklyPercentage":60,"sessionPercentage":30,"lastUpdated":82"#,
            #"1692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821707200.0}},{"name":"synthetic-Y-co"#,
            #"ntrol","organizationId":"00000000-0000-4000-8000-00000000000b","claudeUsage":{"weeklyPercentage""#,
            #":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821865600.0,"sessionReset"#,
            #"Time":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "32881e8c5733578c06aa36af3a39c24e323aa0c8906f9c41b2635da13c78b1c8",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4034000000000000, token: "20"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .null,
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x404e000000000000, token: "60"),
                    session: .number(bits: 0x403e000000000000, token: "30"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: .fleet(2),
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fc999999999999a, resetsAt: nil, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case16 = FleetGoldenCase(
        name: "first weekly reset false",
        payload: .text([
            #"[{"name":"synthetic-X-first-reset-false","organizationId":"00000000-0000-4000-8000-00000000000a""#,
            #","claudeUsage":{"weeklyPercentage":20,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyRe"#,
            #"setTime":false,"sessionResetTime":821696400.0}},{"name":"synthetic-X-second-alive","organization"#,
            #"Id":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"weeklyPercentage":60,"sessionPercenta"#,
            #"ge":30,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821707200.0}},"#,
            #"{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000000000b","claudeUsa"#,
            #"ge":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":82"#,
            #"1865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "c2f708f887e309e2d65f3de1febedf3f451d5209d3930d8c3380957b25b05321",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4034000000000000, token: "20"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .null,
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x404e000000000000, token: "60"),
                    session: .number(bits: 0x403e000000000000, token: "30"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: .fleet(2),
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fc999999999999a, resetsAt: nil, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case17 = FleetGoldenCase(
        name: "only row weekly reset passed",
        payload: .text([
            #"[{"name":"synthetic-W-only-reset-passed","organizationId":"00000000-0000-4000-8000-00000000000c""#,
            #","claudeUsage":{"weeklyPercentage":25,"sessionPercentage":15,"lastUpdated":821692795.0,"weeklyRe"#,
            #"setTime":821692740.0,"sessionResetTime":821696400.0}},{"name":"synthetic-Y-control","organizatio"#,
            #"nId":"00000000-0000-4000-8000-00000000000b","claudeUsage":{"weeklyPercentage":30,"sessionPercent"#,
            #"age":20,"lastUpdated":821692795.0,"weeklyResetTime":821865600.0,"sessionResetTime":821710800.0}}"#,
            #"]"#,
        ].joined()),
        payloadSHA256: "abd358a6238e77a82f32e585a2400107d8524be530eb3250332d785caef81d12",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000c"),
                    weekly: .number(bits: 0x4039000000000000, token: "25"),
                    session: .number(bits: 0x402e000000000000, token: "15"),
                    weeklyReset: .number(bits: 0x41c87d04a2000000, token: "821692740.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000c", row: 1, seat: .fleetNone,
                    fiveHour: .window(utilization: 0x3fc3333333333333, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd0000000000000, resetsAt: 0x41dad27471000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case18 = FleetGoldenCase(
        name: "reset boundary",
        payload: .text([
            #"[{"name":"synthetic-V-reset-equals-now","organizationId":"00000000-0000-4000-8000-00000000000d","#,
            #""claudeUsage":{"weeklyPercentage":25,"sessionPercentage":15,"lastUpdated":821692795.0,"weeklyRes"#,
            #"etTime":821692800.0,"sessionResetTime":821696400.0}},{"name":"synthetic-U-reset-now-plus-half",""#,
            #"organizationId":"00000000-0000-4000-8000-00000000000e","claudeUsage":{"weeklyPercentage":25,"ses"#,
            #"sionPercentage":15,"lastUpdated":821692795.0,"weeklyResetTime":821692800.5,"sessionResetTime":82"#,
            #"1696400.0}},{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000000000b"#,
            #"","claudeUsage":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyR"#,
            #"esetTime":821865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "00a3c184351fdf104cb01eabd004efc4d7257e8c68fdb348d639321cd930b321",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000d"),
                    weekly: .number(bits: 0x4039000000000000, token: "25"),
                    session: .number(bits: 0x402e000000000000, token: "15"),
                    weeklyReset: .number(bits: 0x41c87d04c0000000, token: "821692800.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000e"),
                    weekly: .number(bits: 0x4039000000000000, token: "25"),
                    session: .number(bits: 0x402e000000000000, token: "15"),
                    weeklyReset: .number(bits: 0x41c87d04c0400000, token: "821692800.5"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000d", row: 1, seat: .fleetNone,
                    fiveHour: .window(utilization: 0x3fc3333333333333, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd0000000000000, resetsAt: 0x41dad27480000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000e", row: 2, seat: .fleet(2),
                    fiveHour: .window(utilization: 0x3fc3333333333333, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd0000000000000, resetsAt: 0x41dad27480200000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case19 = FleetGoldenCase(
        name: "control first ok then passed",
        payload: .text([
            #"[{"name":"synthetic-X-first-ok","organizationId":"00000000-0000-4000-8000-00000000000a","claudeU"#,
            #"sage":{"weeklyPercentage":60,"sessionPercentage":30,"lastUpdated":821692795.0,"weeklyResetTime":"#,
            #"821779200.0,"sessionResetTime":821707200.0}},{"name":"synthetic-X-second-reset-passed","organiza"#,
            #"tionId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"weeklyPercentage":20,"sessionPerc"#,
            #"entage":10,"lastUpdated":821692795.0,"weeklyResetTime":821689200.0,"sessionResetTime":821696400."#,
            #"0}},{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000000000b","claud"#,
            #"eUsage":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime"#,
            #"":821865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "966c4314536207552b18d819ff22b5269c11f580fe440fa57e9a3b1e6a12035e",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x404e000000000000, token: "60"),
                    session: .number(bits: 0x403e000000000000, token: "30"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4034000000000000, token: "20"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .number(bits: 0x41c87cfdb8000000, token: "821689200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: .fleet(1),
                    fiveHour: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fe3333333333333, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case20 = FleetGoldenCase(
        name: "three rows one org",
        payload: .text([
            #"[{"name":"synthetic-X-r1-passed","organizationId":"00000000-0000-4000-8000-00000000000a","claude"#,
            #"Usage":{"weeklyPercentage":20,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyResetTime""#,
            #":821689200.0,"sessionResetTime":821696400.0}},{"name":"synthetic-X-r2-string","organizationId":""#,
            #"00000000-0000-4000-8000-00000000000a","claudeUsage":{"weeklyPercentage":21,"sessionPercentage":1"#,
            #"1,"lastUpdated":821692795.0,"weeklyResetTime":"later","sessionResetTime":821700000.0}},{"name":""#,
            #"synthetic-X-second-alive","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":"#,
            #"{"weeklyPercentage":60,"sessionPercentage":30,"lastUpdated":821692795.0,"weeklyResetTime":821779"#,
            #"200.0,"sessionResetTime":821707200.0}},{"name":"synthetic-Y-control","organizationId":"00000000-"#,
            #"0000-4000-8000-00000000000b","claudeUsage":{"weeklyPercentage":30,"sessionPercentage":20,"lastUp"#,
            #"dated":821692795.0,"weeklyResetTime":821865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "50f10edf498befe3b8f8e99c72f5911c58362f716b0c31eace79606e501cc770",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4034000000000000, token: "20"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .number(bits: 0x41c87cfdb8000000, token: "821689200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4035000000000000, token: "21"),
                    session: .number(bits: 0x4026000000000000, token: "11"),
                    weeklyReset: .nonNumber,
                    sessionReset: .number(bits: 0x41c87d12d0000000, token: "821700000.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x404e000000000000, token: "60"),
                    session: .number(bits: 0x403e000000000000, token: "30"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: .fleet(3),
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad270fc000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 4, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case21 = FleetGoldenCase(
        name: "weekly overflow",
        payload: .text([
            #"[{"name":"synthetic-X-weekly-overflow","organizationId":"00000000-0000-4000-8000-00000000000a",""#,
            #"claudeUsage":{"weeklyPercentage":1e400,"sessionPercentage":42,"lastUpdated":821692795.0,"weeklyR"#,
            #"esetTime":821779200.0,"sessionResetTime":821707200.0}},{"name":"synthetic-Y-control","organizati"#,
            #"onId":"00000000-0000-4000-8000-00000000000b","claudeUsage":{"weeklyPercentage":30,"sessionPercen"#,
            #"tage":20,"lastUpdated":821692795.0,"weeklyResetTime":821865600.0,"sessionResetTime":821710800.0}"#,
            #"}]"#,
        ].joined()),
        payloadSHA256: "45fc75164b7d483b5cfe8199587e23a0f78b8a52fda0d8b7bb9e65bad4e1e836",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x7ff0000000000000, token: "1E+400"),
                    session: .number(bits: 0x4045000000000000, token: "42"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: .fleet(1),
                    fiveHour: .window(utilization: 0x3fdae147ae147ae1, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .windowNull,
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case22 = FleetGoldenCase(
        name: "session overflow",
        payload: .text([
            #"[{"name":"synthetic-X-session-overflow","organizationId":"00000000-0000-4000-8000-00000000000a","#,
            #""claudeUsage":{"weeklyPercentage":55,"sessionPercentage":1e400,"lastUpdated":821692795.0,"weekly"#,
            #"ResetTime":821779200.0,"sessionResetTime":821707200.0}},{"name":"synthetic-Y-control","organizat"#,
            #"ionId":"00000000-0000-4000-8000-00000000000b","claudeUsage":{"weeklyPercentage":30,"sessionPerce"#,
            #"ntage":20,"lastUpdated":821692795.0,"weeklyResetTime":821865600.0,"sessionResetTime":821710800.0"#,
            #"}}]"#,
        ].joined()),
        payloadSHA256: "4c3050ab4f672401af47f8aee68475d813e1a606bbe44394b2dd12bb81bea22f",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x404b800000000000, token: "55"),
                    session: .number(bits: 0x7ff0000000000000, token: "1E+400"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fe199999999999a, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case23 = FleetGoldenCase(
        name: "weekly neg overflow",
        payload: .text([
            #"[{"name":"synthetic-X-weekly-neg-overflow","organizationId":"00000000-0000-4000-8000-00000000000"#,
            #"a","claudeUsage":{"weeklyPercentage":-1e400,"sessionPercentage":42,"lastUpdated":821692795.0,"we"#,
            #"eklyResetTime":821779200.0,"sessionResetTime":821707200.0}},{"name":"synthetic-Y-control","organ"#,
            #"izationId":"00000000-0000-4000-8000-00000000000b","claudeUsage":{"weeklyPercentage":30,"sessionP"#,
            #"ercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821865600.0,"sessionResetTime":8217108"#,
            #"00.0}}]"#,
        ].joined()),
        payloadSHA256: "d42a9362c1f75d7368a7f62f326c8646576877131e61b6229e182e848a39bdc2",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0xfff0000000000000, token: "-1E+400"),
                    session: .number(bits: 0x4045000000000000, token: "42"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fdae147ae147ae1, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .windowNull,
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case24 = FleetGoldenCase(
        name: "finite extremes",
        payload: .text([
            #"[{"name":"synthetic-E1-dbl-max","organizationId":"00000000-0000-4000-8000-00000000000a","claudeU"#,
            #"sage":{"weeklyPercentage":1.7976931348623157e308,"sessionPercentage":10,"lastUpdated":821692795."#,
            #"0,"weeklyResetTime":821779200.0,"sessionResetTime":821707200.0}},{"name":"synthetic-E2-1e308","o"#,
            #"rganizationId":"00000000-0000-4000-8000-00000000000b","claudeUsage":{"weeklyPercentage":1e308,"s"#,
            #"essionPercentage":10,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":"#,
            #"821707200.0}},{"name":"synthetic-E3-just-above-dbl-max","organizationId":"00000000-0000-4000-800"#,
            #"0-00000000000c","claudeUsage":{"weeklyPercentage":1.797693134862316e308,"sessionPercentage":10,""#,
            #"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821707200.0}},{"name":"#,
            #""synthetic-E4-1e309","organizationId":"00000000-0000-4000-8000-00000000000d","claudeUsage":{"wee"#,
            #"klyPercentage":1e309,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyResetTime":82177920"#,
            #"0.0,"sessionResetTime":821707200.0}}]"#,
        ].joined()),
        payloadSHA256: "1961a18145acf3cee832459c2b731421a643c8b1daf427a78ff79f2c98b4657e",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x7fefffffffffffff, token: "1.7976931348623157E+308"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x7fe1ccf385ebc8a0, token: "1E+308"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000c"),
                    weekly: .number(bits: 0x7ff0000000000000, token: "1.797693134862316E+308"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000d"),
                    weekly: .number(bits: 0x7ff0000000000000, token: "1E+309"),
                    session: .number(bits: 0x4024000000000000, token: "10"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x7f847ae147ae147a, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad2c8e0000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x7f76c8e5ca239029, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad2c8e0000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000c", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .windowNull,
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000d", row: 4, seat: nil,
                    fiveHour: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .windowNull,
                    exhaustedUntil: nil),
            ]))

    static let case25 = FleetGoldenCase(
        name: "time overflow",
        payload: .text([
            #"[{"name":"synthetic-T-lastUpdated-overflow","organizationId":"00000000-0000-4000-8000-0000000000"#,
            #"0a","claudeUsage":{"weeklyPercentage":40,"sessionPercentage":20,"lastUpdated":1e400,"weeklyReset"#,
            #"Time":821779200.0,"sessionResetTime":821707200.0}},{"name":"synthetic-T-weeklyReset-overflow","o"#,
            #"rganizationId":"00000000-0000-4000-8000-00000000000b","claudeUsage":{"weeklyPercentage":40,"sess"#,
            #"ionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":1e400,"sessionResetTime":821707200"#,
            #".0}},{"name":"synthetic-T-sessionReset-neg-overflow","organizationId":"00000000-0000-4000-8000-0"#,
            #"0000000000c","claudeUsage":{"weeklyPercentage":40,"sessionPercentage":20,"lastUpdated":821692795"#,
            #".0,"weeklyResetTime":821779200.0,"sessionResetTime":-1e400}}]"#,
        ].joined()),
        payloadSHA256: "77265b3af1e7a5a53d45bf5a018daa1c3fc95e6ce3a3e7105348f35d5871c045",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4044000000000000, token: "40"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x7ff0000000000000, token: "1E+400")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x4044000000000000, token: "40"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x7ff0000000000000, token: "1E+400"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000c"),
                    weekly: .number(bits: 0x4044000000000000, token: "40"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0xfff0000000000000, token: "-1E+400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .windowNull,
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd999999999999a, resetsAt: nil, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000c", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: nil, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd999999999999a, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case26 = FleetGoldenCase(
        name: "overflow then finite same org",
        payload: .text([
            #"[{"name":"synthetic-X-r1-overflow","organizationId":"00000000-0000-4000-8000-00000000000a","clau"#,
            #"deUsage":{"weeklyPercentage":1e400,"sessionPercentage":42,"lastUpdated":821692795.0,"weeklyReset"#,
            #"Time":821779200.0,"sessionResetTime":821707200.0}},{"name":"synthetic-X-r2-finite","organization"#,
            #"Id":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"weeklyPercentage":60,"sessionPercenta"#,
            #"ge":30,"lastUpdated":821692795.0,"weeklyResetTime":821782800.0,"sessionResetTime":821707200.0}},"#,
            #"{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000000000b","claudeUsa"#,
            #"ge":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":82"#,
            #"1865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "72ccf3d1d8a67617f02e493d7bf9d82b69211988c7886d8adbf8e5b552b2c199",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x7ff0000000000000, token: "1E+400"),
                    session: .number(bits: 0x4045000000000000, token: "42"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x404e000000000000, token: "60"),
                    session: .number(bits: 0x403e000000000000, token: "30"),
                    weeklyReset: .number(bits: 0x41c87db488000000, token: "821782800.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x403e000000000000, token: "30"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87e5640000000, token: "821865600.0"),
                    sessionReset: .number(bits: 0x41c87d27e8000000, token: "821710800.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: .fleet(1),
                    fiveHour: .window(utilization: 0x3fdae147ae147ae1, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .windowNull,
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad28614000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fd3333333333333, resetsAt: 0x41dad31d40000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case27 = FleetGoldenCase(
        name: "underflow",
        payload: .text([
            #"[{"name":"synthetic-U-underflow","organizationId":"00000000-0000-4000-8000-00000000000a","claude"#,
            #"Usage":{"weeklyPercentage":1e-400,"sessionPercentage":1e-400,"lastUpdated":821692795.0,"weeklyRe"#,
            #"setTime":821779200.0,"sessionResetTime":821707200.0}}]"#,
        ].joined()),
        payloadSHA256: "43a12b0078964b96252d476aef18da81e341fda2153301825cb6cef256fd85c7",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x0000000000000000, token: "1E-400"),
                    session: .number(bits: 0x0000000000000000, token: "1E-400"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d20e0000000, token: "821707200.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad28290000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case28 = FleetGoldenCase(
        name: "row null",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},null]"#,
        ].joined()),
        payloadSHA256: "513aec4cf5ca545d8331f813afd9c248b34ad268666597a44483e2d75dfb2fe4",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case29 = FleetGoldenCase(
        name: "row emptyobj",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{}]"#,
        ].joined()),
        payloadSHA256: "c6c714c4440994b8b6931a8a5554c37a468913a8bd826de7d37642edb9020ced",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case30 = FleetGoldenCase(
        name: "cu null",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-X","organizationId":"00000000-0000-4000-8000-"#,
            #"00000000000b","claudeUsage":null}]"#,
        ].joined()),
        payloadSHA256: "d646237ee58bc88c9f414b1adf118d98ffbad6fc6b9693129647b50449cb1e7a",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case31 = FleetGoldenCase(
        name: "cu emptyobj",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-X","organizationId":"00000000-0000-4000-8000-"#,
            #"00000000000b","claudeUsage":{}}]"#,
        ].joined()),
        payloadSHA256: "5670dbf972e7eba0742ca108e05fa5e0932eb625b75ea33b084af4ff91d5292b",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case32 = FleetGoldenCase(
        name: "weekly object",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-X","organizationId":"00000000-0000-4000-8000-"#,
            #"00000000000b","claudeUsage":{"weeklyPercentage":{},"lastUpdated":821692795.0}}]"#,
        ].joined()),
        payloadSHA256: "b92221eec1c49f590a653ba1319981bb3e3a89fa77250adc53217bcc3e50e439",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case33 = FleetGoldenCase(
        name: "lu neg overflow with valid",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-T-lu-neg","organizationId":"00000000-0000-400"#,
            #"0-8000-00000000000b","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":-"#,
            #"1e400,"weeklyResetTime":821700000,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "9471247d4dc3f79054e96e7f774c16592c94afcdd17bf90ca293693a04c16fee",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case34 = FleetGoldenCase(
        name: "org shapes",
        payload: .text([
            #"[{"name":"synthetic-o0","organizationId":7,"claudeUsage":{"weeklyPercentage":10,"sessionPercenta"#,
            #"ge":20,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400.0}},"#,
            #"{"name":"synthetic-o1","organizationId":true,"claudeUsage":{"weeklyPercentage":10,"sessionPercen"#,
            #"tage":20,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400.0}"#,
            #"},{"name":"synthetic-o2","organizationId":false,"claudeUsage":{"weeklyPercentage":10,"sessionPer"#,
            #"centage":20,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400"#,
            #".0}},{"name":"synthetic-o3","organizationId":"","claudeUsage":{"weeklyPercentage":10,"sessionPer"#,
            #"centage":20,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400"#,
            #".0}},{"name":"synthetic-o4","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpd"#,
            #"ated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400.0}},{"name":"synthe"#,
            #"tic-o5","organizationId":null,"claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastU"#,
            #"pdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400.0}},{"name":"synt"#,
            #"hetic-o6","organizationId":"  ","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"las"#,
            #"tUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400.0}},{"name":"sy"#,
            #"nthetic-o7","organizationId":["x"],"claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,""#,
            #"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400.0}},{"name":"#,
            #""synthetic-o8","organizationId":{},"claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,""#,
            #"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400.0}},{"name":"#,
            #""synthetic-o9","organizationId":"00000000-0000-4000-8000-0000000000AB","claudeUsage":{"weeklyPer"#,
            #"centage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sess"#,
            #"ionResetTime":821696400.0}},{"name":"synthetic-o10","organizationId":"00000000-0000-4000-8000-00"#,
            #"00000000ab","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795."#,
            #"0,"weeklyResetTime":821779200.0,"sessionResetTime":821696400.0}},{"name":"synthetic-o11","organi"#,
            #"zationId":"00000000-0000-4000-8000-0000000000ab ","claudeUsage":{"weeklyPercentage":10,"sessionP"#,
            #"ercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821779200.0,"sessionResetTime":8216964"#,
            #"00.0}}]"#,
        ].joined()),
        payloadSHA256: "3a80bf29fcb5139b740f251d3c41eb403deb8429048ff0445de750b8433fefcb",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .notHashed("7"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .notHashed("true"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .notHashed("null"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .notHashed("\"\""),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .notHashed("null"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .notHashed("null"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("  "),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .notHashed("[\"x\"]"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .notHashed("{}"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-0000000000AB"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-0000000000ab"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-0000000000ab "),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87dad80000000, token: "821779200.0"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400.0"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "  ", row: 7, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-0000000000AB", row: 10, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-0000000000ab", row: 11, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-0000000000ab ", row: 12, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad2c8e0000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case35 = FleetGoldenCase(
        name: "lu pos overflow only",
        payload: .text([
            #"[{"name":"synthetic-T-lu-pos","organizationId":"00000000-0000-4000-8000-00000000000b","claudeUsa"#,
            #"ge":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":1e400,"weeklyResetTime":82170000"#,
            #"0,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "fa128b3f1b1581a07cac87fc2c4fcec4c7470510e5bd6a92919a7977291071b2",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000b"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x7ff0000000000000, token: "1E+400")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000b", row: 1, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .windowNull,
                    exhaustedUntil: nil),
            ]))

    static let case36 = FleetGoldenCase(
        name: "spellings",
        payload: .text([
            #"[{"name":"synthetic-Z0","organizationId":"00000000-0000-4000-8000-000000000090","claudeUsage":{""#,
            #"weeklyPercentage":-0,"sessionPercentage":-0.0,"lastUpdated":821692795.0,"weeklyResetTime":821700"#,
            #"000,"sessionResetTime":821696400}},{"name":"synthetic-Z1","organizationId":"00000000-0000-4000-8"#,
            #"000-000000000091","claudeUsage":{"weeklyPercentage":-0.0,"sessionPercentage":0.0,"lastUpdated":8"#,
            #"21692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-Z2","or"#,
            #"ganizationId":"00000000-0000-4000-8000-000000000092","claudeUsage":{"weeklyPercentage":0.0,"sess"#,
            #"ionPercentage":0e0,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":8216"#,
            #"96400}},{"name":"synthetic-Z3","organizationId":"00000000-0000-4000-8000-000000000093","claudeUs"#,
            #"age":{"weeklyPercentage":0e0,"sessionPercentage":0E+0,"lastUpdated":821692795.0,"weeklyResetTime"#,
            #"":821700000,"sessionResetTime":821696400}},{"name":"synthetic-Z4","organizationId":"00000000-000"#,
            #"0-4000-8000-000000000094","claudeUsage":{"weeklyPercentage":0E+0,"sessionPercentage":1.000,"last"#,
            #"Updated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthet"#,
            #"ic-Z5","organizationId":"00000000-0000-4000-8000-000000000095","claudeUsage":{"weeklyPercentage""#,
            #":1.000,"sessionPercentage":100000000000000000001,"lastUpdated":821692795.0,"weeklyResetTime":821"#,
            #"700000,"sessionResetTime":821696400}},{"name":"synthetic-Z6","organizationId":"00000000-0000-400"#,
            #"0-8000-000000000096","claudeUsage":{"weeklyPercentage":100000000000000000001,"sessionPercentage""#,
            #":12.50,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"na"#,
            #"me":"synthetic-Z7","organizationId":"00000000-0000-4000-8000-000000000097","claudeUsage":{"weekl"#,
            #"yPercentage":12.50,"sessionPercentage":1E2,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-Z8","organizationId":"00000000-0000-4000-8000"#,
            #"-000000000098","claudeUsage":{"weeklyPercentage":1E2,"sessionPercentage":1e+2,"lastUpdated":8216"#,
            #"92795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-Z9","organ"#,
            #"izationId":"00000000-0000-4000-8000-000000000099","claudeUsage":{"weeklyPercentage":1e+2,"sessio"#,
            #"nPercentage":0.1e1,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":8216"#,
            #"96400}},{"name":"synthetic-Z10","organizationId":"00000000-0000-4000-8000-00000000009a","claudeU"#,
            #"sage":{"weeklyPercentage":0.1e1,"sessionPercentage":-1e-400,"lastUpdated":821692795.0,"weeklyRes"#,
            #"etTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-Z11","organizationId":"00000"#,
            #"000-0000-4000-8000-00000000009b","claudeUsage":{"weeklyPercentage":-1e-400,"sessionPercentage":1"#,
            #"E-400,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"nam"#,
            #"e":"synthetic-Z12","organizationId":"00000000-0000-4000-8000-00000000009c","claudeUsage":{"weekl"#,
            #"yPercentage":1E-400,"sessionPercentage":4.9e-324,"lastUpdated":821692795.0,"weeklyResetTime":821"#,
            #"700000,"sessionResetTime":821696400}},{"name":"synthetic-Z13","organizationId":"00000000-0000-40"#,
            #"00-8000-00000000009d","claudeUsage":{"weeklyPercentage":4.9e-324,"sessionPercentage":2.225073858"#,
            #"5072014e-308,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}"#,
            #"},{"name":"synthetic-Z14","organizationId":"00000000-0000-4000-8000-00000000009e","claudeUsage":"#,
            #"{"weeklyPercentage":2.2250738585072014e-308,"sessionPercentage":9007199254740993,"lastUpdated":8"#,
            #"21692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}},{"name":"synthetic-Z15","o"#,
            #"rganizationId":"00000000-0000-4000-8000-00000000009f","claudeUsage":{"weeklyPercentage":90071992"#,
            #"54740993,"sessionPercentage":0.30000000000000004,"lastUpdated":821692795.0,"weeklyResetTime":821"#,
            #"700000,"sessionResetTime":821696400}},{"name":"synthetic-Z16","organizationId":"00000000-0000-40"#,
            #"00-8000-0000000000a0","claudeUsage":{"weeklyPercentage":0.30000000000000004,"sessionPercentage":"#,
            #"-0,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "9e43658fabbaabc74aee0bac6119a919ec91c33f7362b2ed0175f9409e7fb42d",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000090"),
                    weekly: .number(bits: 0x8000000000000000, token: "-0"),
                    session: .number(bits: 0x8000000000000000, token: "-0.0"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000091"),
                    weekly: .number(bits: 0x8000000000000000, token: "-0.0"),
                    session: .number(bits: 0x0000000000000000, token: "0.0"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000092"),
                    weekly: .number(bits: 0x0000000000000000, token: "0.0"),
                    session: .number(bits: 0x0000000000000000, token: "0"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000093"),
                    weekly: .number(bits: 0x0000000000000000, token: "0"),
                    session: .number(bits: 0x0000000000000000, token: "0"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000094"),
                    weekly: .number(bits: 0x0000000000000000, token: "0"),
                    session: .number(bits: 0x3ff0000000000000, token: "1.000"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000095"),
                    weekly: .number(bits: 0x3ff0000000000000, token: "1.000"),
                    session: .number(bits: 0x4415af1d78b58c40, token: "100000000000000000001"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000096"),
                    weekly: .number(bits: 0x4415af1d78b58c40, token: "100000000000000000001"),
                    session: .number(bits: 0x4029000000000000, token: "12.50"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000097"),
                    weekly: .number(bits: 0x4029000000000000, token: "12.50"),
                    session: .number(bits: 0x4059000000000000, token: "1E+2"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000098"),
                    weekly: .number(bits: 0x4059000000000000, token: "1E+2"),
                    session: .number(bits: 0x4059000000000000, token: "1E+2"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-000000000099"),
                    weekly: .number(bits: 0x4059000000000000, token: "1E+2"),
                    session: .number(bits: 0x3ff0000000000000, token: "1"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000009a"),
                    weekly: .number(bits: 0x3ff0000000000000, token: "1"),
                    session: .number(bits: 0x8000000000000000, token: "-1E-400"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000009b"),
                    weekly: .number(bits: 0x8000000000000000, token: "-1E-400"),
                    session: .number(bits: 0x0000000000000000, token: "1E-400"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000009c"),
                    weekly: .number(bits: 0x0000000000000000, token: "1E-400"),
                    session: .number(bits: 0x0000000000000001, token: "4.9E-324"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000009d"),
                    weekly: .number(bits: 0x0000000000000001, token: "4.9E-324"),
                    session: .number(bits: 0x0010000000000000, token: "2.2250738585072014E-308"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000009e"),
                    weekly: .number(bits: 0x0010000000000000, token: "2.2250738585072014E-308"),
                    session: .number(bits: 0x4340000000000000, token: "9007199254740993"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000009f"),
                    weekly: .number(bits: 0x4340000000000000, token: "9007199254740993"),
                    session: .number(bits: 0x3fd3333333333334, token: "0.30000000000000004"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-0000000000a0"),
                    weekly: .number(bits: 0x3fd3333333333334, token: "0.30000000000000004"),
                    session: .number(bits: 0x8000000000000000, token: "-0"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000090", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x8000000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x8000000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000091", row: 2, seat: nil,
                    fiveHour: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x8000000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000092", row: 3, seat: nil,
                    fiveHour: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000093", row: 4, seat: nil,
                    fiveHour: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000094", row: 5, seat: nil,
                    fiveHour: .window(utilization: 0x3f847ae147ae147b, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000095", row: 6, seat: nil,
                    fiveHour: .window(utilization: 0x43abc16d674ec800, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3f847ae147ae147b, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27804000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000096", row: 7, seat: nil,
                    fiveHour: .window(utilization: 0x3fc0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x43abc16d674ec800, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27b88000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000097", row: 8, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fc0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27804000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000098", row: 9, seat: nil,
                    fiveHour: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27b88000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-000000000099", row: 10, seat: nil,
                    fiveHour: .window(utilization: 0x3f847ae147ae147b, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3ff0000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27b88000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000009a", row: 11, seat: nil,
                    fiveHour: .window(utilization: 0x8000000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3f847ae147ae147b, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000009b", row: 12, seat: nil,
                    fiveHour: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x8000000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000009c", row: 13, seat: nil,
                    fiveHour: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000009d", row: 14, seat: nil,
                    fiveHour: .window(utilization: 0x000028f5c28f5c29, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x0000000000000000, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000009e", row: 15, seat: nil,
                    fiveHour: .window(utilization: 0x42d47ae147ae147b, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x000028f5c28f5c29, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27804000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000009f", row: 16, seat: nil,
                    fiveHour: .window(utilization: 0x3f689374bc6a7efb, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x42d47ae147ae147b, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: 0x41dad27b88000000),
                GoldenAccount(
                    org: "00000000-0000-4000-8000-0000000000a0", row: 17, seat: nil,
                    fiveHour: .window(utilization: 0x8000000000000000, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3f689374bc6a7efb, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case37 = FleetGoldenCase(
        name: "string rawjson",
        payload: .text([
            #"[{"name":"synthetic-A","organizationId":"00000000-0000-4000-8000-000000000001","claudeUsage":{"w"#,
            #"eeklyPercentage":57,"sessionPercentage":81,"lastUpdated":821692769.75,"weeklyResetTime":82177920"#,
            #"0.125,"sessionResetTime":821696400.5}},{"name":"synthetic-B","organizationId":"00000000-0000-400"#,
            #"0-8000-000000000002","claudeUsage":{"weeklyPercentage":12.5,"lastUpdated":821691000.0,"weeklyRes"#,
            #"etTime":821700000}},{"name":"synthetic-C","organizationId":"00000000-0000-4000-8000-000000000003"#,
            #"","claudeUsage":{"weeklyPercentage":40,"lastUpdated":821690999.5,"weeklyResetTime":821700000}},{"#,
            #""name":"synthetic-D","organizationId":"00000000-0000-4000-8000-000000000004","claudeUsage":{"wee"#,
            #"klyPercentage":40,"weeklyResetTime":821700000}},{"name":"synthetic-E","organizationId":"00000000"#,
            #"-0000-4000-8000-000000000005","claudeUsage":{"sessionPercentage":10,"lastUpdated":821692795.0}},"#,
            #"{"name":"synthetic-F","organizationId":"00000000-0000-4000-8000-000000000006","claudeUsage":{"we"#,
            #"eklyPercentage":"57","sessionPercentage":10,"lastUpdated":821692795.0}},{"name":"synthetic-G","o"#,
            #"rganizationId":"00000000-0000-4000-8000-000000000007","claudeUsage":{"weeklyPercentage":150,"ses"#,
            #"sionPercentage":100,"lastUpdated":821692799.8765432,"weeklyResetTime":821692800.0,"sessionResetT"#,
            #"ime":821696400.0}},{"name":"synthetic-I","claudeUsage":{"weeklyPercentage":33.333333333333336,"s"#,
            #"essionPercentage":0,"lastUpdated":821692740.0,"weeklyResetTime":821692900.0}}]"#,
        ].joined()),
        payloadSHA256: "58801d2c7777e8510d2deae2a5d150f949458d1c65322f8b873efdd06ef5d08a",
        container: .string,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case38 = FleetGoldenCase(
        name: "integer",
        payload: nil,
        payloadSHA256: nil,
        container: .plistValue(.integer(5)),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case39 = FleetGoldenCase(
        name: "dict",
        payload: nil,
        payloadSHA256: nil,
        container: .plistValue(.dictionary(["k": "v"])),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case40 = FleetGoldenCase(
        name: "array",
        payload: nil,
        payloadSHA256: nil,
        container: .plistValue(.array(["x", "y"])),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case41 = FleetGoldenCase(
        name: "bool",
        payload: nil,
        payloadSHA256: nil,
        container: .plistValue(.bool(true)),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case42 = FleetGoldenCase(
        name: "real",
        payload: nil,
        payloadSHA256: nil,
        container: .plistValue(.real(1.5)),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case43 = FleetGoldenCase(
        name: "date",
        payload: nil,
        payloadSHA256: nil,
        container: .plistValue(.date(1767225600.0)),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case44 = FleetGoldenCase(
        name: "data base64 text",
        payload: .text([
            #"W3sibmFtZSI6InN5bnRoZXRpYy1BIiwib3JnYW5pemF0aW9uSWQiOiIwMDAwMDAwMC0wMDAwLTQwMDAtODAwMC0wMDAwMDAw"#,
            #"MDAwMDEiLCJjbGF1ZGVVc2FnZSI6eyJ3ZWVrbHlQZXJjZW50YWdlIjo1Nywic2Vzc2lvblBlcmNlbnRhZ2UiOjgxLCJsYXN0"#,
            #"VXBkYXRlZCI6ODIxNjkyNzY5Ljc1LCJ3ZWVrbHlSZXNldFRpbWUiOjgyMTc3OTIwMC4xMjUsInNlc3Npb25SZXNldFRpbWUi"#,
            #"OjgyMTY5NjQwMC41fX0seyJuYW1lIjoic3ludGhldGljLUIiLCJvcmdhbml6YXRpb25JZCI6IjAwMDAwMDAwLTAwMDAtNDAw"#,
            #"MC04MDAwLTAwMDAwMDAwMDAwMiIsImNsYXVkZVVzYWdlIjp7IndlZWtseVBlcmNlbnRhZ2UiOjEyLjUsImxhc3RVcGRhdGVk"#,
            #"Ijo4MjE2OTEwMDAuMCwid2Vla2x5UmVzZXRUaW1lIjo4MjE3MDAwMDB9fSx7Im5hbWUiOiJzeW50aGV0aWMtQyIsIm9yZ2Fu"#,
            #"aXphdGlvbklkIjoiMDAwMDAwMDAtMDAwMC00MDAwLTgwMDAtMDAwMDAwMDAwMDAzIiwiY2xhdWRlVXNhZ2UiOnsid2Vla2x5"#,
            #"UGVyY2VudGFnZSI6NDAsImxhc3RVcGRhdGVkIjo4MjE2OTA5OTkuNSwid2Vla2x5UmVzZXRUaW1lIjo4MjE3MDAwMDB9fSx7"#,
            #"Im5hbWUiOiJzeW50aGV0aWMtRCIsIm9yZ2FuaXphdGlvbklkIjoiMDAwMDAwMDAtMDAwMC00MDAwLTgwMDAtMDAwMDAwMDAw"#,
            #"MDA0IiwiY2xhdWRlVXNhZ2UiOnsid2Vla2x5UGVyY2VudGFnZSI6NDAsIndlZWtseVJlc2V0VGltZSI6ODIxNzAwMDAwfX0s"#,
            #"eyJuYW1lIjoic3ludGhldGljLUUiLCJvcmdhbml6YXRpb25JZCI6IjAwMDAwMDAwLTAwMDAtNDAwMC04MDAwLTAwMDAwMDAw"#,
            #"MDAwNSIsImNsYXVkZVVzYWdlIjp7InNlc3Npb25QZXJjZW50YWdlIjoxMCwibGFzdFVwZGF0ZWQiOjgyMTY5Mjc5NS4wfX0s"#,
            #"eyJuYW1lIjoic3ludGhldGljLUYiLCJvcmdhbml6YXRpb25JZCI6IjAwMDAwMDAwLTAwMDAtNDAwMC04MDAwLTAwMDAwMDAw"#,
            #"MDAwNiIsImNsYXVkZVVzYWdlIjp7IndlZWtseVBlcmNlbnRhZ2UiOiI1NyIsInNlc3Npb25QZXJjZW50YWdlIjoxMCwibGFz"#,
            #"dFVwZGF0ZWQiOjgyMTY5Mjc5NS4wfX0seyJuYW1lIjoic3ludGhldGljLUciLCJvcmdhbml6YXRpb25JZCI6IjAwMDAwMDAw"#,
            #"LTAwMDAtNDAwMC04MDAwLTAwMDAwMDAwMDAwNyIsImNsYXVkZVVzYWdlIjp7IndlZWtseVBlcmNlbnRhZ2UiOjE1MCwic2Vz"#,
            #"c2lvblBlcmNlbnRhZ2UiOjEwMCwibGFzdFVwZGF0ZWQiOjgyMTY5Mjc5OS44NzY1NDMyLCJ3ZWVrbHlSZXNldFRpbWUiOjgy"#,
            #"MTY5MjgwMC4wLCJzZXNzaW9uUmVzZXRUaW1lIjo4MjE2OTY0MDAuMH19LHsibmFtZSI6InN5bnRoZXRpYy1JIiwiY2xhdWRl"#,
            #"VXNhZ2UiOnsid2Vla2x5UGVyY2VudGFnZSI6MzMuMzMzMzMzMzMzMzMzMzM2LCJzZXNzaW9uUGVyY2VudGFnZSI6MCwibGFz"#,
            #"dFVwZGF0ZWQiOjgyMTY5Mjc0MC4wLCJ3ZWVrbHlSZXNldFRpbWUiOjgyMTY5MjkwMC4wfX1d"#,
        ].joined()),
        payloadSHA256: "d5762061c3de6a944f6ed1fb220e9806a6f1b834995c3f8b776974e10fa71d6c",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case45 = FleetGoldenCase(
        name: "data garbage",
        payload: .bytes([
            0x00, 0x01, 0x67, 0x61, 0x72, 0x62, 0x61, 0x67, 0x65, 0xff,
        ]),
        payloadSHA256: "3a60446c3320215b17993628130f02145df1d28988cc12ad705cf810b7db641b",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case46 = FleetGoldenCase(
        name: "data emptyarray",
        payload: .text(#"[]"#),
        payloadSHA256: "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case47 = FleetGoldenCase(
        name: "allstale mtime fresh",
        payload: .text([
            #"[{"name":"synthetic-S1","organizationId":"00000000-0000-4000-8000-000000000008","claudeUsage":{""#,
            #"weeklyPercentage":10,"sessionPercentage":10,"lastUpdated":800000000.0,"weeklyResetTime":80010000"#,
            #"0.0}}]"#,
        ].joined()),
        payloadSHA256: "3be8434c5fc69adffb2e786844cb0b54f9e5de5f13a77430c72317fb8853b7cc",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case48 = FleetGoldenCase(
        name: "allstale mtime 1800",
        payload: .text([
            #"[{"name":"synthetic-S1","organizationId":"00000000-0000-4000-8000-000000000008","claudeUsage":{""#,
            #"weeklyPercentage":10,"sessionPercentage":10,"lastUpdated":800000000.0,"weeklyResetTime":80010000"#,
            #"0.0}}]"#,
        ].joined()),
        payloadSHA256: "3be8434c5fc69adffb2e786844cb0b54f9e5de5f13a77430c72317fb8853b7cc",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1799998200.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case49 = FleetGoldenCase(
        name: "data json scalar",
        payload: .text(#"5"#),
        payloadSHA256: "ef2d127de37b942baad06145e54b0c619a1f22327b2ebbcfbec78f5564afe39d",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case50 = FleetGoldenCase(
        name: "data array of scalars",
        payload: .text(#"[1,2]"#),
        payloadSHA256: "49a64717d5d4cb19952e6eac2946415cf6879adacf9908e7d872332d32c6e684",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case51 = FleetGoldenCase(
        name: "data rows without claudeusage",
        payload: .text(#"[{"name":"x"},{"name":"y","claudeUsage":null}]"#),
        payloadSHA256: "9300c88d6a8bf2867db6d7f325ef67d0fa2237b3c6e2453a2f6ae57d5c95652f",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case52 = FleetGoldenCase(
        name: "lone surrogate name",
        payload: .text([
            #"[{"name":"bad\ud800name","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"#,
            #""weeklyPercentage":10,"lastUpdated":821692795.0}}]"#,
        ].joined()),
        payloadSHA256: "0c71b678ef815db3be7065953dbcbc2b1417129f625de9520239235ddd82207b",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case53 = FleetGoldenCase(
        name: "row number",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},1]"#,
        ].joined()),
        payloadSHA256: "c09a24bc550bbb586063b26b79eaffde5eabe5732bb7efe9063ccae811087248",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case54 = FleetGoldenCase(
        name: "row string",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},"s"]"#,
        ].joined()),
        payloadSHA256: "0b08bb72a2dabc52c637d0fa4770cbfafd5c7ba50a6b633b1666e9ceff42c2fb",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case55 = FleetGoldenCase(
        name: "row array",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},[1]]"#,
        ].joined()),
        payloadSHA256: "871a3efe678bd1427064d12bfb21c7de79bf42b68022fcc1e8d78ba0d2bfb59f",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case56 = FleetGoldenCase(
        name: "row true",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},true]"#,
        ].joined()),
        payloadSHA256: "988f59420adb6498385c2820d83ade6c91836ca36691966c6eb06205217ac729",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case57 = FleetGoldenCase(
        name: "row false",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},false]"#,
        ].joined()),
        payloadSHA256: "f47cc0456c593e2794b056de0c1699f966dba36142efe24c071037e32d693efd",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case58 = FleetGoldenCase(
        name: "number row first",
        payload: .text([
            #"[1,{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"#,
            #""weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":8217000"#,
            #"00,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "b2ffd2032d2bbdf01fbda8d3690f46b57746326352c746bbb594165354fe6758",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case59 = FleetGoldenCase(
        name: "cu string",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-X","organizationId":"00000000-0000-4000-8000-"#,
            #"00000000000b","claudeUsage":"x"}]"#,
        ].joined()),
        payloadSHA256: "07186bb25bc00401fc7baa70bcd1985a8d716afd29d6b4c0fb66cd11cafa6d1d",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case60 = FleetGoldenCase(
        name: "cu number",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-X","organizationId":"00000000-0000-4000-8000-"#,
            #"00000000000b","claudeUsage":5}]"#,
        ].joined()),
        payloadSHA256: "a620469a5f46e66217bf4ebb22e2297110dee525e044eaa9e3fd7cc5719f31b0",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case61 = FleetGoldenCase(
        name: "cu array",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-X","organizationId":"00000000-0000-4000-8000-"#,
            #"00000000000b","claudeUsage":[]}]"#,
        ].joined()),
        payloadSHA256: "68fa8d7d584e8ab99c37ec59c1f2118ed300632d113820d608182cd76105fd7f",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case62 = FleetGoldenCase(
        name: "cu true",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-X","organizationId":"00000000-0000-4000-8000-"#,
            #"00000000000b","claudeUsage":true}]"#,
        ].joined()),
        payloadSHA256: "19e03568e22f57276ec2d6cb0fe1cf661604ccc08727e7900f8dde586111fe13",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case63 = FleetGoldenCase(
        name: "cu false",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}},{"name":"synthetic-X","organizationId":"00000000-0000-4000-8000-"#,
            #"00000000000b","claudeUsage":false}]"#,
        ].joined()),
        payloadSHA256: "983b9a044fb19722283044460b32ef0a26880ef82cee34d8ebd5db15af3552ac",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case64 = FleetGoldenCase(
        name: "toplevel object with scalar",
        payload: .text([
            #"{"a":{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage""#,
            #":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":82170"#,
            #"0000,"sessionResetTime":821696400}},"b":1}"#,
        ].joined()),
        payloadSHA256: "cf8a6da407eaa8c034f3856f18222e598af1b73584c338f2dc27a5650964bbc1",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case65 = FleetGoldenCase(
        name: "string not base64",
        payload: .text(#"not base64!!"#),
        payloadSHA256: nil,
        container: .string,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case66 = FleetGoldenCase(
        name: "string b64 emptyarray",
        payload: .text(#"[]"#),
        payloadSHA256: nil,
        container: .base64String,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case67 = FleetGoldenCase(
        name: "string b64 emptyobject",
        payload: .text(#"{}"#),
        payloadSHA256: nil,
        container: .base64String,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case68 = FleetGoldenCase(
        name: "string b64 scalar string",
        payload: .text(#""x""#),
        payloadSHA256: nil,
        container: .base64String,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case69 = FleetGoldenCase(
        name: "string b64 row without weekly",
        payload: .text(#"[{"claudeUsage":{}}]"#),
        payloadSHA256: nil,
        container: .base64String,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case70 = FleetGoldenCase(
        name: "data emptyobject",
        payload: .text(#"{}"#),
        payloadSHA256: "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case71 = FleetGoldenCase(
        name: "data scalar string",
        payload: .text(#""x""#),
        payloadSHA256: "ba2df4903a2c14e86dc3bcca58911b44ac1d2514b7227bf6eb08cfb978f55a1b",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case72 = FleetGoldenCase(
        name: "data row without weekly",
        payload: .text(#"[{"claudeUsage":{}}]"#),
        payloadSHA256: "2fa958d21469d74f651ce5f4c038ace4b3ffd9db9a05ceed00e074e514f6b47d",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case73 = FleetGoldenCase(
        name: "lu neg overflow only",
        payload: .text([
            #"[{"name":"synthetic-T-lu-neg","organizationId":"00000000-0000-4000-8000-00000000000b","claudeUsa"#,
            #"ge":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":-1e400,"weeklyResetTime":8217000"#,
            #"00,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "fd5f691aeae312eb3bc09faaf3a48724b090c81af853d39b56ad43a3d28f824e",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case74 = FleetGoldenCase(
        name: "mtime age 1799 5",
        payload: .text([
            #"[{"name":"synthetic-S1","organizationId":"00000000-0000-4000-8000-000000000008","claudeUsage":{""#,
            #"weeklyPercentage":10,"sessionPercentage":10,"lastUpdated":800000000.0,"weeklyResetTime":80010000"#,
            #"0.0}}]"#,
        ].joined()),
        payloadSHA256: "3be8434c5fc69adffb2e786844cb0b54f9e5de5f13a77430c72317fb8853b7cc",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1799998200.5,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case75 = FleetGoldenCase(
        name: "mtime future",
        payload: .text([
            #"[{"name":"synthetic-S1","organizationId":"00000000-0000-4000-8000-000000000008","claudeUsage":{""#,
            #"weeklyPercentage":10,"sessionPercentage":10,"lastUpdated":800000000.0,"weeklyResetTime":80010000"#,
            #"0.0}}]"#,
        ].joined()),
        payloadSHA256: "3be8434c5fc69adffb2e786844cb0b54f9e5de5f13a77430c72317fb8853b7cc",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000100.0,
        nowSeconds: 1800000000,
        expectation: .parseError)

    static let case76 = FleetGoldenCase(
        name: "absent",
        payload: nil,
        payloadSHA256: nil,
        container: .keyAbsent,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case77 = FleetGoldenCase(
        name: "allstale mtime old",
        payload: .text([
            #"[{"name":"synthetic-S1","organizationId":"00000000-0000-4000-8000-000000000008","claudeUsage":{""#,
            #"weeklyPercentage":10,"sessionPercentage":10,"lastUpdated":800000000.0,"weeklyResetTime":80010000"#,
            #"0.0}}]"#,
        ].joined()),
        payloadSHA256: "3be8434c5fc69adffb2e786844cb0b54f9e5de5f13a77430c72317fb8853b7cc",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1799992800.0,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case78 = FleetGoldenCase(
        name: "allstale mtime 1801",
        payload: .text([
            #"[{"name":"synthetic-S1","organizationId":"00000000-0000-4000-8000-000000000008","claudeUsage":{""#,
            #"weeklyPercentage":10,"sessionPercentage":10,"lastUpdated":800000000.0,"weeklyResetTime":80010000"#,
            #"0.0}}]"#,
        ].joined()),
        payloadSHA256: "3be8434c5fc69adffb2e786844cb0b54f9e5de5f13a77430c72317fb8853b7cc",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1799998199.0,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case79 = FleetGoldenCase(
        name: "not a plist",
        payload: nil,
        payloadSHA256: nil,
        container: .rawFile([
                0x74, 0x68, 0x69, 0x73, 0x20, 0x69, 0x73, 0x20, 0x6e, 0x6f, 0x74, 0x20, 0x61, 0x20, 0x70, 0x6c,
                0x69, 0x73, 0x74, 0x0a,
            ]),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case80 = FleetGoldenCase(
        name: "root array plist",
        payload: nil,
        payloadSHA256: nil,
        container: .rawFile([
                0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0x30, 0x30, 0xa2, 0x01, 0x02, 0x51, 0x61, 0x51, 0x62, 0x08,
                0x0b, 0x0d, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x00, 0x0f,
            ]),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case81 = FleetGoldenCase(
        name: "empty file",
        payload: nil,
        payloadSHA256: nil,
        container: .rawFile([
            ]),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case82 = FleetGoldenCase(
        name: "missing file",
        payload: nil,
        payloadSHA256: nil,
        container: .noFile,
        format: .binary,
        unreadable: false,
        modifiedAt: nil,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case83 = FleetGoldenCase(
        name: "mode 000",
        payload: .text([
            #"[{"name":"synthetic-V","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"w"#,
            #"eeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000"#,
            #","sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "31b3d7105c431e4508e835eba39a20de681af33565d633f7d09d28568fe5519f",
        container: .data,
        format: .binary,
        unreadable: true,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case84 = FleetGoldenCase(
        name: "mtime age 1800 5",
        payload: .text([
            #"[{"name":"synthetic-S1","organizationId":"00000000-0000-4000-8000-000000000008","claudeUsage":{""#,
            #"weeklyPercentage":10,"sessionPercentage":10,"lastUpdated":800000000.0,"weeklyResetTime":80010000"#,
            #"0.0}}]"#,
        ].joined()),
        payloadSHA256: "3be8434c5fc69adffb2e786844cb0b54f9e5de5f13a77430c72317fb8853b7cc",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1799998199.5,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case85 = FleetGoldenCase(
        name: "mtime zero",
        payload: .text([
            #"[{"name":"synthetic-S1","organizationId":"00000000-0000-4000-8000-000000000008","claudeUsage":{""#,
            #"weeklyPercentage":10,"sessionPercentage":10,"lastUpdated":800000000.0,"weeklyResetTime":80010000"#,
            #"0.0}}]"#,
        ].joined()),
        payloadSHA256: "3be8434c5fc69adffb2e786844cb0b54f9e5de5f13a77430c72317fb8853b7cc",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 0.0,
        nowSeconds: 1800000000,
        expectation: .unavailable)

    static let case86 = FleetGoldenCase(
        name: "nan",
        payload: .text([
            #"[{"name":"synthetic-N-nan","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage""#,
            #":{"weeklyPercentage":NaN,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyResetTime":8217"#,
            #"79200.0}},{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000000000b","#,
            #""claudeUsage":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyRes"#,
            #"etTime":821865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "d3bd7dae877a1dad5c41b75d2dc03cff7a006231f0e2fb95a57c925e4e1dfda6",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .boundary(fleetRows: 2))

    static let case87 = FleetGoldenCase(
        name: "infinity",
        payload: .text([
            #"[{"name":"synthetic-N-inf","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage""#,
            #":{"weeklyPercentage":Infinity,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyResetTime""#,
            #":821779200.0}},{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-000000000"#,
            #"00b","claudeUsage":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"week"#,
            #"lyResetTime":821865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "bdd99569d01f01d75fdb61d649089f4b916ed0089925df467bcdf3d92e0494c2",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .boundary(fleetRows: 2))

    static let case88 = FleetGoldenCase(
        name: "neg infinity",
        payload: .text([
            #"[{"name":"synthetic-N-neginf","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsa"#,
            #"ge":{"weeklyPercentage":-Infinity,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyResetT"#,
            #"ime":821779200.0}},{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000"#,
            #"000000b","claudeUsage":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,""#,
            #"weeklyResetTime":821865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "63bc384793e72f844947fd32b4bc9da086e72993298f741441b077d9fc744e42",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .boundary(fleetRows: 2))

    static let case89 = FleetGoldenCase(
        name: "lower nan",
        payload: .text([
            #"[{"name":"synthetic-N-lnan","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage"#,
            #"":{"weeklyPercentage":nan,"sessionPercentage":10,"lastUpdated":821692795.0,"weeklyResetTime":821"#,
            #"779200.0}},{"name":"synthetic-Y-control","organizationId":"00000000-0000-4000-8000-00000000000b""#,
            #","claudeUsage":{"weeklyPercentage":30,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyRe"#,
            #"setTime":821865600.0,"sessionResetTime":821710800.0}}]"#,
        ].joined()),
        payloadSHA256: "99bd60f2d9055097c6eaef04bc99d36d2178de7608fff0629dee79a85f3a02e7",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .boundary(fleetRows: 2))

    static let case90 = FleetGoldenCase(
        name: "bom",
        payload: .bytes([
            0xef, 0xbb, 0xbf, 0x5b, 0x7b, 0x22, 0x6e, 0x61, 0x6d, 0x65, 0x22, 0x3a, 0x22, 0x73, 0x79, 0x6e,
            0x74, 0x68, 0x65, 0x74, 0x69, 0x63, 0x2d, 0x41, 0x22, 0x2c, 0x22, 0x6f, 0x72, 0x67, 0x61, 0x6e,
            0x69, 0x7a, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x49, 0x64, 0x22, 0x3a, 0x22, 0x30, 0x30, 0x30, 0x30,
            0x30, 0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x2d, 0x34, 0x30, 0x30, 0x30, 0x2d, 0x38,
            0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x31,
            0x22, 0x2c, 0x22, 0x63, 0x6c, 0x61, 0x75, 0x64, 0x65, 0x55, 0x73, 0x61, 0x67, 0x65, 0x22, 0x3a,
            0x7b, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x50, 0x65, 0x72, 0x63, 0x65, 0x6e, 0x74, 0x61,
            0x67, 0x65, 0x22, 0x3a, 0x35, 0x37, 0x2c, 0x22, 0x73, 0x65, 0x73, 0x73, 0x69, 0x6f, 0x6e, 0x50,
            0x65, 0x72, 0x63, 0x65, 0x6e, 0x74, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x38, 0x31, 0x2c, 0x22, 0x6c,
            0x61, 0x73, 0x74, 0x55, 0x70, 0x64, 0x61, 0x74, 0x65, 0x64, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x36,
            0x39, 0x32, 0x37, 0x36, 0x39, 0x2e, 0x37, 0x35, 0x2c, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79,
            0x52, 0x65, 0x73, 0x65, 0x74, 0x54, 0x69, 0x6d, 0x65, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x37, 0x37,
            0x39, 0x32, 0x30, 0x30, 0x2e, 0x31, 0x32, 0x35, 0x2c, 0x22, 0x73, 0x65, 0x73, 0x73, 0x69, 0x6f,
            0x6e, 0x52, 0x65, 0x73, 0x65, 0x74, 0x54, 0x69, 0x6d, 0x65, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x36,
            0x39, 0x36, 0x34, 0x30, 0x30, 0x2e, 0x35, 0x7d, 0x7d, 0x2c, 0x7b, 0x22, 0x6e, 0x61, 0x6d, 0x65,
            0x22, 0x3a, 0x22, 0x73, 0x79, 0x6e, 0x74, 0x68, 0x65, 0x74, 0x69, 0x63, 0x2d, 0x42, 0x22, 0x2c,
            0x22, 0x6f, 0x72, 0x67, 0x61, 0x6e, 0x69, 0x7a, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x49, 0x64, 0x22,
            0x3a, 0x22, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x2d,
            0x34, 0x30, 0x30, 0x30, 0x2d, 0x38, 0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
            0x30, 0x30, 0x30, 0x30, 0x30, 0x32, 0x22, 0x2c, 0x22, 0x63, 0x6c, 0x61, 0x75, 0x64, 0x65, 0x55,
            0x73, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x7b, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x50, 0x65,
            0x72, 0x63, 0x65, 0x6e, 0x74, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x31, 0x32, 0x2e, 0x35, 0x2c, 0x22,
            0x6c, 0x61, 0x73, 0x74, 0x55, 0x70, 0x64, 0x61, 0x74, 0x65, 0x64, 0x22, 0x3a, 0x38, 0x32, 0x31,
            0x36, 0x39, 0x31, 0x30, 0x30, 0x30, 0x2e, 0x30, 0x2c, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79,
            0x52, 0x65, 0x73, 0x65, 0x74, 0x54, 0x69, 0x6d, 0x65, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x37, 0x30,
            0x30, 0x30, 0x30, 0x30, 0x7d, 0x7d, 0x2c, 0x7b, 0x22, 0x6e, 0x61, 0x6d, 0x65, 0x22, 0x3a, 0x22,
            0x73, 0x79, 0x6e, 0x74, 0x68, 0x65, 0x74, 0x69, 0x63, 0x2d, 0x43, 0x22, 0x2c, 0x22, 0x6f, 0x72,
            0x67, 0x61, 0x6e, 0x69, 0x7a, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x49, 0x64, 0x22, 0x3a, 0x22, 0x30,
            0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x2d, 0x34, 0x30, 0x30,
            0x30, 0x2d, 0x38, 0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
            0x30, 0x30, 0x33, 0x22, 0x2c, 0x22, 0x63, 0x6c, 0x61, 0x75, 0x64, 0x65, 0x55, 0x73, 0x61, 0x67,
            0x65, 0x22, 0x3a, 0x7b, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x50, 0x65, 0x72, 0x63, 0x65,
            0x6e, 0x74, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x34, 0x30, 0x2c, 0x22, 0x6c, 0x61, 0x73, 0x74, 0x55,
            0x70, 0x64, 0x61, 0x74, 0x65, 0x64, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x36, 0x39, 0x30, 0x39, 0x39,
            0x39, 0x2e, 0x35, 0x2c, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x52, 0x65, 0x73, 0x65, 0x74,
            0x54, 0x69, 0x6d, 0x65, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x37, 0x30, 0x30, 0x30, 0x30, 0x30, 0x7d,
            0x7d, 0x2c, 0x7b, 0x22, 0x6e, 0x61, 0x6d, 0x65, 0x22, 0x3a, 0x22, 0x73, 0x79, 0x6e, 0x74, 0x68,
            0x65, 0x74, 0x69, 0x63, 0x2d, 0x44, 0x22, 0x2c, 0x22, 0x6f, 0x72, 0x67, 0x61, 0x6e, 0x69, 0x7a,
            0x61, 0x74, 0x69, 0x6f, 0x6e, 0x49, 0x64, 0x22, 0x3a, 0x22, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
            0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x2d, 0x34, 0x30, 0x30, 0x30, 0x2d, 0x38, 0x30, 0x30,
            0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x34, 0x22, 0x2c,
            0x22, 0x63, 0x6c, 0x61, 0x75, 0x64, 0x65, 0x55, 0x73, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x7b, 0x22,
            0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x50, 0x65, 0x72, 0x63, 0x65, 0x6e, 0x74, 0x61, 0x67, 0x65,
            0x22, 0x3a, 0x34, 0x30, 0x2c, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x52, 0x65, 0x73, 0x65,
            0x74, 0x54, 0x69, 0x6d, 0x65, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x37, 0x30, 0x30, 0x30, 0x30, 0x30,
            0x7d, 0x7d, 0x2c, 0x7b, 0x22, 0x6e, 0x61, 0x6d, 0x65, 0x22, 0x3a, 0x22, 0x73, 0x79, 0x6e, 0x74,
            0x68, 0x65, 0x74, 0x69, 0x63, 0x2d, 0x45, 0x22, 0x2c, 0x22, 0x6f, 0x72, 0x67, 0x61, 0x6e, 0x69,
            0x7a, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x49, 0x64, 0x22, 0x3a, 0x22, 0x30, 0x30, 0x30, 0x30, 0x30,
            0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x2d, 0x34, 0x30, 0x30, 0x30, 0x2d, 0x38, 0x30,
            0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x35, 0x22,
            0x2c, 0x22, 0x63, 0x6c, 0x61, 0x75, 0x64, 0x65, 0x55, 0x73, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x7b,
            0x22, 0x73, 0x65, 0x73, 0x73, 0x69, 0x6f, 0x6e, 0x50, 0x65, 0x72, 0x63, 0x65, 0x6e, 0x74, 0x61,
            0x67, 0x65, 0x22, 0x3a, 0x31, 0x30, 0x2c, 0x22, 0x6c, 0x61, 0x73, 0x74, 0x55, 0x70, 0x64, 0x61,
            0x74, 0x65, 0x64, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x36, 0x39, 0x32, 0x37, 0x39, 0x35, 0x2e, 0x30,
            0x7d, 0x7d, 0x2c, 0x7b, 0x22, 0x6e, 0x61, 0x6d, 0x65, 0x22, 0x3a, 0x22, 0x73, 0x79, 0x6e, 0x74,
            0x68, 0x65, 0x74, 0x69, 0x63, 0x2d, 0x46, 0x22, 0x2c, 0x22, 0x6f, 0x72, 0x67, 0x61, 0x6e, 0x69,
            0x7a, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x49, 0x64, 0x22, 0x3a, 0x22, 0x30, 0x30, 0x30, 0x30, 0x30,
            0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x2d, 0x34, 0x30, 0x30, 0x30, 0x2d, 0x38, 0x30,
            0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x36, 0x22,
            0x2c, 0x22, 0x63, 0x6c, 0x61, 0x75, 0x64, 0x65, 0x55, 0x73, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x7b,
            0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x50, 0x65, 0x72, 0x63, 0x65, 0x6e, 0x74, 0x61, 0x67,
            0x65, 0x22, 0x3a, 0x22, 0x35, 0x37, 0x22, 0x2c, 0x22, 0x73, 0x65, 0x73, 0x73, 0x69, 0x6f, 0x6e,
            0x50, 0x65, 0x72, 0x63, 0x65, 0x6e, 0x74, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x31, 0x30, 0x2c, 0x22,
            0x6c, 0x61, 0x73, 0x74, 0x55, 0x70, 0x64, 0x61, 0x74, 0x65, 0x64, 0x22, 0x3a, 0x38, 0x32, 0x31,
            0x36, 0x39, 0x32, 0x37, 0x39, 0x35, 0x2e, 0x30, 0x7d, 0x7d, 0x2c, 0x7b, 0x22, 0x6e, 0x61, 0x6d,
            0x65, 0x22, 0x3a, 0x22, 0x73, 0x79, 0x6e, 0x74, 0x68, 0x65, 0x74, 0x69, 0x63, 0x2d, 0x47, 0x22,
            0x2c, 0x22, 0x6f, 0x72, 0x67, 0x61, 0x6e, 0x69, 0x7a, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x49, 0x64,
            0x22, 0x3a, 0x22, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30,
            0x2d, 0x34, 0x30, 0x30, 0x30, 0x2d, 0x38, 0x30, 0x30, 0x30, 0x2d, 0x30, 0x30, 0x30, 0x30, 0x30,
            0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x37, 0x22, 0x2c, 0x22, 0x63, 0x6c, 0x61, 0x75, 0x64, 0x65,
            0x55, 0x73, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x7b, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x50,
            0x65, 0x72, 0x63, 0x65, 0x6e, 0x74, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x31, 0x35, 0x30, 0x2c, 0x22,
            0x73, 0x65, 0x73, 0x73, 0x69, 0x6f, 0x6e, 0x50, 0x65, 0x72, 0x63, 0x65, 0x6e, 0x74, 0x61, 0x67,
            0x65, 0x22, 0x3a, 0x31, 0x30, 0x30, 0x2c, 0x22, 0x6c, 0x61, 0x73, 0x74, 0x55, 0x70, 0x64, 0x61,
            0x74, 0x65, 0x64, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x36, 0x39, 0x32, 0x37, 0x39, 0x39, 0x2e, 0x38,
            0x37, 0x36, 0x35, 0x34, 0x33, 0x32, 0x2c, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x52, 0x65,
            0x73, 0x65, 0x74, 0x54, 0x69, 0x6d, 0x65, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x36, 0x39, 0x32, 0x38,
            0x30, 0x30, 0x2e, 0x30, 0x2c, 0x22, 0x73, 0x65, 0x73, 0x73, 0x69, 0x6f, 0x6e, 0x52, 0x65, 0x73,
            0x65, 0x74, 0x54, 0x69, 0x6d, 0x65, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x36, 0x39, 0x36, 0x34, 0x30,
            0x30, 0x2e, 0x30, 0x7d, 0x7d, 0x2c, 0x7b, 0x22, 0x6e, 0x61, 0x6d, 0x65, 0x22, 0x3a, 0x22, 0x73,
            0x79, 0x6e, 0x74, 0x68, 0x65, 0x74, 0x69, 0x63, 0x2d, 0x49, 0x22, 0x2c, 0x22, 0x63, 0x6c, 0x61,
            0x75, 0x64, 0x65, 0x55, 0x73, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x7b, 0x22, 0x77, 0x65, 0x65, 0x6b,
            0x6c, 0x79, 0x50, 0x65, 0x72, 0x63, 0x65, 0x6e, 0x74, 0x61, 0x67, 0x65, 0x22, 0x3a, 0x33, 0x33,
            0x2e, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x36,
            0x2c, 0x22, 0x73, 0x65, 0x73, 0x73, 0x69, 0x6f, 0x6e, 0x50, 0x65, 0x72, 0x63, 0x65, 0x6e, 0x74,
            0x61, 0x67, 0x65, 0x22, 0x3a, 0x30, 0x2c, 0x22, 0x6c, 0x61, 0x73, 0x74, 0x55, 0x70, 0x64, 0x61,
            0x74, 0x65, 0x64, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x36, 0x39, 0x32, 0x37, 0x34, 0x30, 0x2e, 0x30,
            0x2c, 0x22, 0x77, 0x65, 0x65, 0x6b, 0x6c, 0x79, 0x52, 0x65, 0x73, 0x65, 0x74, 0x54, 0x69, 0x6d,
            0x65, 0x22, 0x3a, 0x38, 0x32, 0x31, 0x36, 0x39, 0x32, 0x39, 0x30, 0x30, 0x2e, 0x30, 0x7d, 0x7d,
            0x5d,
        ]),
        payloadSHA256: "1439107adf70c40f607e4d8031ade5f186e7dfb326829e4c4d6a6e94a28a443d",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .boundary(fleetRows: 4))

    static let case91 = FleetGoldenCase(
        name: "depth49",
        payload: .text([
            #"[{"name":"synthetic-deep","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":"#,
            #"{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700"#,
            #"000,"sessionResetTime":821696400},"deep":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[]]]]]]"#,
            #"]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}]"#,
        ].joined()),
        payloadSHA256: "3771b8f5f9b39699348dd12f88dac79bc426efb60622e7639b44042fb0341fad",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .boundary(fleetRows: 1))

    static let case92 = FleetGoldenCase(
        name: "duplicate keys",
        payload: .text([
            #"[{"name":"synthetic-dup","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"#,
            #""weeklyPercentage":10,"weeklyPercentage":90,"sessionPercentage":20,"lastUpdated":821692795.0,"we"#,
            #"eklyResetTime":821700000,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "38fbecd138ec1f584e00190f42883b63094954d8dde1ef1a12473d89beab20ff",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4056800000000000, token: "90"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3feccccccccccccd, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case93 = FleetGoldenCase(
        name: "session string",
        payload: .text([
            #"[{"name":"synthetic-sess-str","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsa"#,
            #"ge":{"weeklyPercentage":10,"sessionPercentage":"20","lastUpdated":821692795.0,"weeklyResetTime":"#,
            #"821700000,"sessionResetTime":821696400}}]"#,
        ].joined()),
        payloadSHA256: "2e4e2e92d0fbe4b0d597adbad116e9c5b61a80c975892ecf5a9cae978e439498",
        container: .data,
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .nonNumber,
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .windowNull,
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case94 = FleetGoldenCase(
        name: "size 4MiB",
        payload: nil,
        payloadSHA256: nil,
        container: .sized(fileSize: 4194304, prefix: #"[{"name":"synthetic-big","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400},"pad":""#, suffix: #""}]"#),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .ok(
            rows: [
                GoldenRow(
                    org: .string("00000000-0000-4000-8000-00000000000a"),
                    weekly: .number(bits: 0x4024000000000000, token: "10"),
                    session: .number(bits: 0x4034000000000000, token: "20"),
                    weeklyReset: .number(bits: 0x41c87d12d0000000, token: "821700000"),
                    sessionReset: .number(bits: 0x41c87d0bc8000000, token: "821696400"),
                    lastUpdated: .number(bits: 0x41c87d04bd800000, token: "821692795.0")),
            ],
            accounts: [
                GoldenAccount(
                    org: "00000000-0000-4000-8000-00000000000a", row: 1, seat: nil,
                    fiveHour: .window(utilization: 0x3fc999999999999a, resetsAt: 0x41dad27804000000, observedAt: 0x41dad2747ec00000),
                    sevenDay: .window(utilization: 0x3fb999999999999a, resetsAt: 0x41dad27b88000000, observedAt: 0x41dad2747ec00000),
                    exhaustedUntil: nil),
            ]))

    static let case95 = FleetGoldenCase(
        name: "size 4MiB plus1",
        payload: nil,
        payloadSHA256: nil,
        container: .sized(fileSize: 4194305, prefix: #"[{"name":"synthetic-big","organizationId":"00000000-0000-4000-8000-00000000000a","claudeUsage":{"weeklyPercentage":10,"sessionPercentage":20,"lastUpdated":821692795.0,"weeklyResetTime":821700000,"sessionResetTime":821696400},"pad":""#, suffix: #""}]"#),
        format: .binary,
        unreadable: false,
        modifiedAt: 1800000000.0,
        nowSeconds: 1800000000,
        expectation: .boundary(fleetRows: 1))

    static let all: [FleetGoldenCase] = [
        case01, case02, case03, case04, case05, case06, case07, case08,
        case09, case10, case11, case12, case13, case14, case15, case16,
        case17, case18, case19, case20, case21, case22, case23, case24,
        case25, case26, case27, case28, case29, case30, case31, case32,
        case33, case34, case35, case36, case37, case38, case39, case40,
        case41, case42, case43, case44, case45, case46, case47, case48,
        case49, case50, case51, case52, case53, case54, case55, case56,
        case57, case58, case59, case60, case61, case62, case63, case64,
        case65, case66, case67, case68, case69, case70, case71, case72,
        case73, case74, case75, case76, case77, case78, case79, case80,
        case81, case82, case83, case84, case85, case86, case87, case88,
        case89, case90, case91, case92, case93, case94, case95,
    ]
}
