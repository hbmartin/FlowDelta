import FlowDeltaCore
import Foundation

extension FlowRewriteClassifier {
    /// Marks a removed statement and an added one as rewrites when the added one replaces it with an equivalent
    /// form that the pairing could not link, as when `x = x & m` becomes Swift's `x &= m` and the statement's
    /// syntax kind changes. The two must be the only unpaired statements of their kind whose edges connect the same
    /// paired neighbors with the same kinds and labels, and their syntax must be equivalent under the rules.
    func classifyReplacedStatements(_ drafts: inout [NodeDraft], partners: DraftPartners, context: Context) {
        var removedBySignature: [[String]: [Int]] = [:]
        var addedBySignature: [[String]: [Int]] = [:]
        for index in drafts.indices where drafts[index].noise == nil {
            let draft = drafts[index]
            if draft.state == .removed, let old = draft.old, !old.isStructural,
               let signature = neighbors(of: old, onTarget: false, partners: partners, context: context)
            {
                removedBySignature[signature, default: []].append(index)
            } else if draft.state == .added, let new = draft.new, !new.isStructural,
                      let signature = neighbors(of: new, onTarget: true, partners: partners, context: context)
            {
                addedBySignature[signature, default: []].append(index)
            }
        }
        // Each removed node has its own entry, so the order of the dictionary does not matter.
        for (signature, removed) in removedBySignature {
            guard removed.count == 1, let added = addedBySignature[signature], added.count == 1,
                  let old = drafts[removed[0]].old, let new = drafts[added[0]].new,
                  rules(old: old, new: new, substitution: nil, context: context)?.isEmpty == false
            else { continue }
            drafts[removed[0]].noise = .rewrite
            drafts[added[0]].noise = .rewrite
        }
    }

    /// The node's kind and its edges, each as its direction, kind, label and the neighbor's ID in the new graph,
    /// sorted; or nil when a neighbor is unpaired.
    private func neighbors(of node: FlowNode, onTarget: Bool, partners: DraftPartners, context: Context)
        -> [String]?
    {
        func newID(_ id: StableID) -> String? {
            guard let partner = partners.partner(of: id, onTarget: onTarget) else { return nil }
            return onTarget ? id.rawValue : partner.id.rawValue
        }
        let graph = context.graph(onTarget: onTarget)
        var result: [String] = []
        for (isOutgoing, edges) in [(true, graph.outgoing(from: node.id)), (false, graph.incoming(to: node.id))] {
            for edge in edges {
                guard let neighbor = newID(isOutgoing ? edge.target : edge.source) else { return nil }
                result.append("\(isOutgoing ? "out" : "in") \(edge.kind.rawValue) \(neighbor) \(edge.label ?? "")")
            }
        }
        return [node.kind.rawValue] + result.sorted()
    }
}
