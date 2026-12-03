import FlowDeltaCore

extension HeuristicConcernGrouper {
    /// The behavioral members whose body starts or stops using a member that another behavioral member adds, changes
    /// or removes, such as a function's new `branch.flowCaseSourceHeader` and the extension that adds that property,
    /// as member indices in user and then definer order. `MemberReferences` decides which uses link.
    static func memberLinks(
        in report: RevisionFlowDeltaReport,
        members: [Member],
        behavioral: [Int]
    ) -> [(user: Int, definer: Int)] {
        let indexByID = Dictionary(behavioral.map { (members[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        var pairs: Set<[Int]> = []
        for reference in MemberReferences.references(in: report.files) {
            if let user = indexByID[reference.user], let definer = indexByID[reference.definer], user != definer {
                pairs.insert([user, definer])
            }
        }
        return pairs.sorted { $0.lexicographicallyPrecedes($1) }.map { ($0[0], $0[1]) }
    }
}
