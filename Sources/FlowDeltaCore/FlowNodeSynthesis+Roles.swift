/// The roles the control-flow builders give the nodes they synthesize.
///
/// A synthesized node stands for no statement of its own: it is a join, a dispatcher or an anchor that a compound
/// statement needs, or a copy of deferred code. Its `ownerSyntaxID` is the compound statement or clause whose lowering
/// made it, so the same role and owner name the same node in two revisions whenever the owner's syntax maps between
/// them. Roles are plain strings so that reports with roles a reader does not know still decode.
///
/// **Syntax.** A synthesized node lists no `syntaxIDs`, because it compares and reads no syntax of its own, except a
/// node whose role `executesOwner` (``deferCopy``), whose `syntaxIDs` are exactly `[ownerSyntaxID]`. A node may keep
/// its owner's range in `sourceRanges` so a review can navigate to it.
///
/// **Uniqueness.** Within one graph, the role and owner identify a node, except ``deferCopy``: a `defer` body or a
/// `finally` clause is copied onto each way out of its scope, so its copies share their role and owner and differ by
/// their single incoming `.deferredFlow` edge: its source and its label, which names the way out (`normal-exit`,
/// `return`, `throwing-expression`, `if-scope`, …). The source alone is not enough: after a final `try` statement,
/// the copy its throw runs and the copy the function's normal end runs both follow that statement.
public extension FlowNodeSynthesis {
    /// The join after a loop. The loop's exit edge and its `break`s lead here; its owner is the loop statement.
    /// Labeled `after for`, `after while` or `after repeat` in Swift and `after loop` elsewhere.
    static let loopExit = "loop-exit"
    /// The node a Swift `repeat`-`while` loop's back edge returns to, before the body runs. Its owner is the loop
    /// statement. Labeled `repeat`.
    static let loopBody = "loop-body"
    /// The join after a `switch`, `match` or `select` statement, which its cases leave to. Its owner is the statement.
    /// Labeled `after switch`.
    static let switchJoin = "switch-join"
    /// The node a Swift `do` statement starts at, before its body runs, so the statement has a node of its own to
    /// enter its region through. Its owner is the `do` statement. Labeled `do`.
    static let doEntry = "do-entry"
    /// The join after a Swift `do` statement, which its body and its `catch` clauses complete to. Its owner is the
    /// `do` statement. Labeled `after do`.
    static let doJoin = "do-join"
    /// The node a `try` statement starts at, before its body runs. Its owner is the `try` statement. Labeled `try`.
    static let tryEntry = "try-entry"
    /// The join after a `try` statement, which its body, handlers and `finally` clause complete to. Its owner is the
    /// `try` statement. Labeled `after try`.
    static let tryJoin = "try-join"
    /// The node errors thrown in a body go to before a handler is chosen; its `.catchFlow` edges lead to the handlers.
    /// Its owner is the Swift `do` statement or the `try` statement. Labeled `catch`.
    static let catchDispatch = "catch-dispatch"
    /// After a Python `except*` clause, the exceptions of the group that remain for the next clause. Its owner is
    /// that `except*` clause. Labeled `remaining exceptions`.
    static let exceptionGroupGate = "exception-group-gate"
    /// The node a `finally` clause starts at when control reaches it normally or from a handler; the clause's
    /// statements follow it. Its owner is the `finally` clause. Labeled `finally`.
    static let finallyEntry = "finally-entry"
    /// A copy of a Swift `defer` body or of a `finally` clause, run on one way out of its scope (a return, a throw, a
    /// jump or the scope's normal end). Its owner is the `defer` statement or the `finally` clause, and it runs the
    /// owner's code. Labeled `defer …` or `finally …`.
    static let deferCopy = "defer-copy"

    /// Every role a builder gives, in the order above.
    static let roles: [String] = [
        loopExit, loopBody, switchJoin, doEntry, doJoin, tryEntry, tryJoin, catchDispatch, exceptionGroupGate,
        finallyEntry, deferCopy
    ]

    /// Whether the node runs its owner's code, so that data flow reads it and its `syntaxIDs` are its owner's.
    var executesOwner: Bool {
        role == Self.deferCopy
    }
}
