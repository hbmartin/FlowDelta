import FlowDeltaCore

/// The candidates that the matches of one resolution admit (`CallResolver.pick(_:for:as:)`), counted where a Rust call
/// is resolved again (`CallResolver.resolveRust(_:for:)`).
final class PickTally {
    var admitted = 0
}

extension CallResolver {
    /// Where a Rust call goes. Alternate `mod` items can leave it uncertain whether a candidate's file compiles with
    /// the caller's (`RustModules.Index.compatibility(of:with:)`), and such a candidate takes no call from another
    /// candidate: the call goes where it goes without those candidates, or, where no other candidate comes up for any
    /// match without them, where it goes with them. Otherwise the call has no target, as where an inherent method in
    /// such a file would come before a trait method of the caller's own file, which rustc reaches wherever the
    /// inherent method's file does not compile with the caller's.
    func resolveRust(_ site: CallSite, for caller: Caller) -> Resolved? {
        let found = resolve(site, for: caller)
        guard caller.callables.rustModules.mayBeUncertain(caller.entity.path) else { return found }
        var certain = caller
        certain.excludesUncertainFiles = true
        var counting = self
        let tally = PickTally()
        counting.tally = tally
        let alone = counting.resolve(site, for: certain)
        if found?.node == alone?.node {
            return found
        }
        return alone == nil && tally.admitted == 0 ? found : nil
    }
}
