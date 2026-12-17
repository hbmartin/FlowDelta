# Rust, Go 0.25 and SCIP enrichment: design record

Started 2026-12-12 from `origin/main` at `b283f8d`, on the branch `claude/rust-go-support`. The work comes in three parts:

1. Rust as a sixth language, at the depth Go already has.
2. The Go grammar moves from 0.23.4 to 0.25.0.
3. Call graphs for Go and Rust are enriched from SCIP indexes.

## Grammar pins

- **tree-sitter-go 0.25.0.** It is ABI 15, and the tree-sitter runtime is already 0.25.10.
  - **`statement_list`.** 0.25 adds a visible `statement_list` between `block` (and the case clauses) and their statements. `LanguageProfile.flattenedKinds` (Go: `statement_list`) splices it out in `SyntaxConversion`, so the code downstream sees 0.23's shapes. Node IDs, digests and every existing Go test stay unchanged.
  - **Generic calls.** In 0.25, `Pick[int](x)` parses as a call whose function is an `index_expression`. `goInstantiatedCallee` reads it as a call to `Pick` when the operand names a declared generic function. Any other indexed callee, such as `handlers[k]()`, is still dropped.
- **tree-sitter-swift 0.7.4 was not adopted.** It parses `a + f(2)` as `(a + f)(2)`, which breaks call sites and data flow. Swift stays on 0.7.3.
- **tree-sitter-rust 0.24.2.** It is ABI 15. Its manifest lists `parser.c` and `scanner.c` and uses ChimeHQ's SwiftTreeSitter, so it resolves beside the other grammars.
- **SwiftTreeSitter 0.10.0 (2026-12-17).** Upstream deleted the `0.25.0` tag that FlowDelta required exactly, sometime between 2026-12-15 and 2026-12-17. `ChimeHQ/SwiftTreeSitter` and `tree-sitter/swift-tree-sitter` now list only 0.9.0 and 0.10.0. A lockfile still checked out the pinned commit `08ef81eb`, but any fresh resolution failed: "no versions of 'swifttreesitter' match the requirement 0.25.0". That broke GitX too, since it resolves FlowDelta's graph.
  - FlowDelta now requires exact 0.10.0 (`f97df585`), the newest tag. It is `08ef81eb` plus 14 commits.
  - Those commits add API (`Node.text`, `Tree.applyEdit`, public `LanguageLayer.apply(_:)` and `parse(with:affecting:resolveSublayers:)`) and fix `LanguageConfiguration`, which FlowDelta does not use. They also rename `Parser.parse(_:)`'s internal parameter name. FlowDelta's own `Node` extension adds only `cursorChildren`.
  - The core requirement is still `.upToNextMinor(from: "0.25.0")`, so the runtime stays at 0.25.10.
  - Every grammar's SwiftTreeSitter requirement (`from: "0.8.0"` or `from: "0.9.0"`) admits 0.10.0, and the `ChimeHQ/SwiftTreeSitter` URL keeps the package identity the grammars share.
  - A revision pin would not do: SwiftPM rejects a semantically versioned package whose dependencies use revisions (note 010).
  - The root, IndexStore and benchmark lockfiles moved only this pin. swift-argument-parser stays at 0.5.0 in the root lockfile, because GitX's Sparkle 2.11.0 still allows only 0.4.3 to below 1.0.

## Rust

Every new `LanguageProfile` and `LanguageBindingRules` field defaults to the behavior the other languages have today, so their output stays byte-identical. Rust code lives in `+Rust` files beside each stage.

### Parse

- **Leaf kinds.** `LanguageProfile.leafKinds` makes a node a leaf and can rename it. Rust maps `line_comment` and `block_comment` to `comment`, so the comment checks every language shares need no Rust case, and doc-comment children never reach matching.
- **Entities.**
  - `function_item` is a function, or a method inside an `impl` or `trait`.
  - Structs, enums, unions, traits and type aliases are types.
  - Module-level `const` and `static` items are top-level bindings.
- **Containers.** An `impl` takes its owner and trait from parsed type syntax. Reference and value implementations have distinct identities for calls such as `<&Type as Trait>::run`. Receiver inference can use the pointee. An inline `mod` qualifies names and contributes to crate-relative lookup.
- **Test files.** `tests.rs`, `*_test.rs`, `*_tests.rs` and anything under `tests/`.

### Control flow

- **Unwrapping.** `expression_statement` is unwrapped when it holds a control construct or a transfer. `else_clause` is unwrapped into a block or an `else if`.
- **`match`.**
  - Arms are cases; an arm's header is its pattern and guard.
  - A block body is lowered as statements; any other body is one node.
  - Rust matches are exhaustive, so there is no "no match" edge, and `break` inside an arm leaves the enclosing loop.
- **Loops.**
  - `loop` exits only through `break`.
  - Labels (`'outer`) are kept on a stack in `GenericFlowContext`, keyed by the loop's `label` child.
- **Early exits.**
  - A statement with a `?` outside closures, async blocks and nested items gets an error edge to the exit, as Swift `try` does.
  - `panic!`, `unreachable!`, `todo!` and `unimplemented!` behave like a throw.
  - `let … else` is a guard.
- **Value position.** Control flow in value position (`let x = match …`) stays one node, as Swift `if` expressions do. A tail-position `match` or `if` is lowered.

### Def-use

- **Bindings.**
  - Patterns bind through tuples, tuple structs, struct patterns (a shorthand field binds its name), `ref`, `mut`, `@`, or-patterns, slices and references.
  - A capitalized bare identifier is a constant or variant, not a binding (`capitalizedPatternNamesAreConstants`).
  - The value of a `let` is read before its pattern binds, so `let x = x + 1` reads the outer `x`.
- **Macros.** Identifiers inside a macro's token tree are reads. Inline format arguments (`{x}`, `{x:?}`, `{:w$}`) in the first string literal of the format macros are reads too.

### Rewrites and noise

- **Inlining.** A plain `let` can be inlined. A value that is borrowed mutably (`&mut x`), or used where it may not run (inside a loop, an `if`, a match arm or a closure), is not inlined.
- **Compound assignment.** `a += b` is never rewritten to `a = a + b`, because `AddAssign` and `Add` are separate traits. Python's rule is the same.
- **Noise.** `;` changes a block's value, so Rust has no optional tokens. A trailing comma is optional syntax.

### Calls

- **Shapes.** A call's function is one of:
  - an `identifier`, which is a bare call;
  - a `field_expression`, which is a member call;
  - a `scoped_identifier`, which is a module path (`crate::`, `self::`, `super::`, `m::f`) or a type path (`Type::f`, `Self::f`), and resolves by receiver;
  - a `generic_function`, which is unwrapped first.

  Calls inside macro token trees are read from their tokens.
- **Crates and modules.** Conventional Cargo libraries, binaries, tests, examples, and benches root separate crates. Git comparisons read bounded declaration context and conventional library names from the matching revision, so an unchanged library root can still establish the ownership of a changed module. Snapshot-only comparisons also use conventional paths such as `src/a.rs` and `src/a/mod.rs`. Custom target paths, `#[path]`, and Cargo configuration are outside this model.
- **Imports** (`RustModules`). `use` trees, with groups, `as`, `self`, globs and `pub use`, and `extern crate … as` are read from tokens. Each import is scoped to the inline module it is declared in, so a `use super::*` inside `mod tests` does not leak into a sibling `mod plain`.
- **Resolution.**
  - A bare call resolves in its own module, then through `use`d names and globs.
  - A module path resolves by its crate and module.
  - A type path resolves by its type, and `Self` names the `impl` type.
  - Receivers are typed by `let x: T`, by constructors (`T::new()`, `T { … }`, `T(…)`), by known function results, by parameter types through `&`, `&mut`, `Box`, `Rc` and `Arc`, and by iteration adapters (`iter`, `iter_mut`, `into_iter`, `drain`) over typed collections.
  - Rust's common method names, such as `unwrap`, `clone`, `iter` and `collect`, never resolve by name alone (`isCommonCallName(_:family:)`).
- **Not modelled.** Trait default methods: no language resolves inherited members yet. Also `pub` visibility, `Deref`, and macro bodies.

### Member stacks and conflicts

- **`MemberFamily.rust`.** Reads of `Type::assoc` and `Self::assoc` are recorded, `Self` resolves to the `impl` type, and an assignment counts as a read.
- **Conflict previews.** `ConflictCall` reads `Type::f(` and turbofish calls.

## SCIP enrichment

- **Why SCIP.** `scip-go` and `rust-analyzer scip` both write SCIP, so one wire reader serves both languages.
- **No protobuf dependency.** The reader is a small, pure-Swift wire decoder (`SCIPWireReader`), so the root package keeps its exact pins and builds on Linux.
- **Fields read** (checked against `scip.proto`):
  - `Index`: `metadata` 1 and `documents` 2.
  - `Metadata`: `project_root` 3.
  - `Document`: `relative_path` 1, `occurrences` 2 and `position_encoding` 6.
  - `Occurrence`: `range` 1, `symbol` 2, `symbol_roles` 3, `single_line_range` 8 and `multi_line_range` 9. The typed ranges win over the packed one.

  Unknown fields are skipped, and groups (wire types 3 and 4) are refused.
- **Symbols** (`SCIPSymbol`).
  - Read: scheme, package, and descriptors with their escapes.
  - A symbol is callable when its last descriptor is a method `name().`. Both indexers write functions that way.
- **Enricher** (`SCIPCallGraphEnricher`).
  - **Scope.** The index describes the target revision. Only documents whose repository path (`--scip-root` joined to `relative_path`) holds a live internal node are decoded.
  - **Positions.** These are converted to UTF-16 offsets in the document's encoding. An unspecified encoding is tried as UTF-8, then UTF-16.
  - **Languages.** Only Go and Rust documents are read. A document in another language is skipped as `unsupportedLanguage` and reported, and its definitions make their calls uncertain. The earlier text heuristic (a reference followed by `(`) is not used for other languages, because it cannot give the per-site evidence that replacing contradicted edges needs.
  - **Stale guard.** In each document, every callable definition must spell its symbol's name at its range (an `r#` prefix is allowed). Otherwise the document is skipped as stale and reported. A document without target text is reported too.
  - **Definitions.** A definition locates the innermost live node of its file that holds it and has the symbol's simple name. A definition that locates no node makes its calls uncertain, which protects the caller's edges of that name.
  - **Calls.** An indexed reference must match the source range of a parsed Go or Rust callee. Where its spelling differs from the indexed symbol, the source must establish the alias.
  - **Callers and callees.** The caller is the innermost live node holding the reference. A callee with no definition in the graph documents can be external. A definition in a skipped document leaves the reference uncertain.
- **Merge.** Both enrichers use `IndexedCallMerge` in `FlowDeltaCore`. The SCIP path overlays verified target evidence:
  - Index calls confirm edges as `.index`. A base edge previously marked removed becomes retained when the target index confirms it.
  - Calls the source missed are added as `.retained`, since the index knows only the target.
  - The merge drops contradicted heuristic edges only when every corresponding target site has verified evidence.
- **Diagnostics.** No `DiagnosticCode` case was added, because GitX decodes that enum. Skipped documents are warnings on the CLI's standard error, and `SCIPCallGraphEnricher.enrichment(of:)` returns them to library callers.
- **CLI.** `analyze --scip FILE` (repeatable) and `--scip-root DIR`. A saved summary report has no source text, so `--scip` turns off the summary read-back path, as `--coverage` does. The Action takes validated `scip` and `scip-root` inputs.
- **Fixtures.**
  - `Tests/FlowDeltaSCIPTests/Fixtures/rust-cart` holds a real `rust-analyzer scip` index of a two-file crate. Its `README.md` says how to regenerate it.
  - `Tests/FlowDeltaSCIPTests/Fixtures/go-calls` holds a scip-go v0.2.9 index with a Go generic call through an import alias.

## Public API changes (relevant to GitX)

- **New cases.** `SourceLanguage.rust` and `MemberFamily.rust`. Exhaustive switches over either need the new case.
- **New fields.** `LanguageProfile.flattenedKinds`, `LanguageProfile.leafKinds` and the other new profile and binding-rule fields; all default to empty.
- **Moved API.** `IndexedCallMerge`, `IndexedCall` and `IndexedNamedCall` are public in `FlowDeltaCore` now. The IndexStore extension uses them.
- **New product.** `FlowDeltaSCIP`.
- **SCIP skip reasons.** `SCIPSkippedDocument.Reason` has `stale`, `missingSource` and `unsupportedLanguage`, the last for a document in a language other than Go and Rust. An exhaustive switch over it needs every case.
