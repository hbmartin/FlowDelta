import FlowDeltaCore

/// The candidates that the matches of one resolution admit (`CallResolver.pick(_:for:as:)`), counted where a Rust call
/// is resolved again (`CallResolver.resolveRust(_:for:)`), and whether the resolution met a trait impl whose written
/// self type names no known type (`RustAliasedOwner.unknown`).
final class PickTally {
    var admitted = 0
    var metUnknownOwner = false
}

extension CallResolver {
    /// Where a Rust call goes. Alternate `mod` items can leave it uncertain whether a candidate's file compiles with
    /// the caller's (`RustModules.Index.compatibility(of:with:)`), and a trait impl whose written self type names no
    /// known type, as an alias of a projection does, may or may not be the receiver type's
    /// (`RustAliasedOwner.unknown`). Such a candidate takes no call from another candidate: the call goes where it
    /// goes without those candidates, or, where no other candidate comes up for any match without them, where it goes
    /// with them. Otherwise the call has no target, as where an inherent method in such a file would come before a
    /// trait method of the caller's own file, which rustc reaches wherever the inherent method's file does not compile
    /// with the caller's, or where such an impl's by-value method would come before an inherent method that borrows,
    /// which rustc reaches wherever the impl is another type's.
    func resolveRust(_ site: CallSite, for caller: Caller) -> Resolved? {
        var recording = self
        let met = PickTally()
        recording.tally = met
        let found = recording.resolve(site, for: caller)
        guard caller.callables.rustModules.mayBeUncertain(caller.entity.path) || met.metUnknownOwner else {
            return found
        }
        var certain = caller
        certain.excludesUncertainFiles = true
        certain.excludesUnknownOwners = true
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
