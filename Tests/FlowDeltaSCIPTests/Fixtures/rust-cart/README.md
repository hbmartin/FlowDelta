# rust-cart SCIP fixture

`index.scip` is the SCIP index that `rust-analyzer scip` wrote for this two-file crate. `SCIPCallGraphEnricherTests` reads it against `src/lib.rs` and `src/util.rs`, placed under `crates/cart` in the repository.

To regenerate it after changing the sources, with rust-analyzer installed (`rustup component add rust-analyzer`):

```sh
cd Tests/FlowDeltaSCIPTests/Fixtures/rust-cart
rust-analyzer scip .
```

rust-analyzer records the absolute directory it ran in as the index's `project_root`. Replace that with `file:///workspace/rust-cart` before committing, so the index does not carry a local path. The reader ignores the field, so only the bytes change. The tests expect the call edges this crate makes; update them if the sources change. Remove the `target/` directory that rust-analyzer may create.
