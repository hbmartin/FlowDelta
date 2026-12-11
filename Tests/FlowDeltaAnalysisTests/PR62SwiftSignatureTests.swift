import XCTest

final class PR62SwiftSignatureTests: XCTestCase {
    func testEscapedQualifiedMembersAndTupleLabelsMatchProtocolDefaults() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            struct Types { struct some {} }
            struct `Any` {}
            protocol P {
                func qualified(_ value: Types.some)
                func generic<T>(_ value: Types.some, _ other: T)
                func labels(_ value: (Self: Int, other: Int))
                func distinct(_ value: Any)
            }
            extension P {
                func qualified(_ value: Types.`some`) {}
                func generic<U>(_ value: Types.`some`, _ other: U) {}
                func labels(_ value: (`Self`: Int, other: Int)) {}
                func distinct(_ value: `Any`) {}
            }
            func run(_ p: any P) {
                p.qualified(Types.some())
                p.generic(Types.some(), 0)
                p.labels((Self: 0, other: 1))
                p.distinct(0 as Any)
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["qualified", "generic", "labels", "distinct"]),
            [
                "run -> ?distinct",
                "run -> P.generic @ use.swift",
                "run -> P.labels @ use.swift",
                "run -> P.qualified @ use.swift"
            ]
        )
    }
}
