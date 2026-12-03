# FlowDelta benchmarks

`Benchmarks/FlowDeltaBench` measures FlowDelta's accuracy and speed on public datasets. It is a separate Swift
package that depends on FlowDelta by path, so the root package, its tests and its CI never build it or download
anything. A [scheduled workflow](../.github/workflows/benchmarks.yml) runs it weekly on macOS and Linux.

Run every command below from `Benchmarks/FlowDeltaBench`.

## Quick start (offline)

```sh
swift test                                                     # the package's own tests, on the fixtures
swift run flowdelta-bench run --data-dir Fixtures/synthetic    # score the synthetic fixture dataset
```

`Fixtures/synthetic` holds a few hand-written cases in the ChangeGuard and CoRe formats. They are original to this
repository and share its license (LGPL-3.0).

## Fetch the datasets

```sh
swift build -c release
.build/release/flowdelta-bench fetch --allow-network                  # every dataset
.build/release/flowdelta-bench fetch --allow-network --dataset core   # one dataset
```

`fetch` refuses to run without `--allow-network`. Each dataset's source, pinned version, download URLs, SHA-256
checksums and license are listed in [`FlowDeltaBench/datasets.json`](FlowDeltaBench/datasets.json). Data goes into
`FlowDeltaBench/.data/`, which git ignores. Never commit anything from it.

Fetched data is untrusted:

- Downloads use a generic user agent. One whose SHA-256 differs from the manifest is refused and deleted.
- An archive is listed before extraction. It is refused if it holds absolute paths, `..` components, links or
  special files. Accepted archives are extracted into a new directory without keeping file owners, and the result is
  checked again for links.
- Repositories (PyRef's) are cloned bare over https only, with hooks disabled and the user's and system's git
  configuration ignored. Their oracle commits are pinned by SHA-1.
- Nothing fetched is executed. Adapters only read files and ask git for blobs. A CoRe query whose `code_file` is
  absolute or contains `..` fails the dataset.

Running `fetch` again downloads only what is missing or was fetched at a different checksum.

## Run

```sh
.build/release/flowdelta-bench run --output results.json      # every dataset; a summary goes to stderr
.build/release/flowdelta-bench run --dataset pyref --limit 20  # one dataset, first 20 cases, JSON on stdout
```

A dataset that is a stub, hasn't been fetched or lacks its repository history is recorded as `skipped`, with the
reason, and doesn't stop the others.

`run` always writes its results, then fails on its own, with no baseline needed:

- It exits **1** when a dataset failed (an adapter threw, or a tangle commit is missing) or a metric broke its own
  limit. The limits are `noiseSafety.hiddenChangingRate` above 2% and `analysis.errorRate` above 1%.
- It exits **2** when every dataset was skipped, so nothing was measured. Pass `--allow-skipped` to accept that
  locally.

A case FlowDelta fails to analyze counts against the dataset. In ChangeGuard it counts as the wrong answer, so a
failed semantics-changing case counts as hidden. In every dataset that analyzes comparisons, it raises
`analysis.errorRate`. The `flowdelta-tangles` dataset reads this repository's own history. Its commits are pinned only to
history already on `origin/main`, so squash or rebase merges can't remove them. It needs a full clone
(`fetch-depth: 0` in CI) and fails when a commit is missing. It finds the repository from the manifest's location,
unless you pass `--repository`.

| Dataset | Status | Measures | License |
| --- | --- | --- | --- |
| `changeguard` | active | Noise safety: share of semantics-changing changes that FlowDelta's `hideCosmetic` noise policy hides (limit 2%) | MIT ([ChangeGuard](https://github.com/sola-st/ChangeGuard)) |
| `core` | active | Control and data dependence F1 on CoRe's Python trace queries | Apache-2.0 ([CoRe](https://github.com/CoReBench/CoRe)) |
| `pyref` | active | Rename, move and parameter-change detection: precision and recall | MIT ([PyRef](https://github.com/PyRef/PyRef)); subject repositories BSD-3-Clause and Apache-2.0 |
| `flowdelta-tangles` | active | Concern grouping: mean adjusted Rand index on 12 synthetic tangles of this repository's commits | LGPL-3.0 (this repository) |
| `atomiccommitbench` | stub | Would measure concern ARI on real tangles | MIT ([AtomicCommit](https://github.com/mathieu0905/AtomicCommit)) |
| `refdiff-js` | stub | Would measure JavaScript refactoring detection | MIT ([RefDiff](https://github.com/aserg-ufmg/RefDiff)) |
| `gumtree-pairs` | stub | Would measure edit-script size and time | None declared ([GumTree datasets](https://github.com/GumTreeDiff/datasets)) |

The `skipReason` of each stub in `datasets.json` says why it can't run yet. Every dataset that analyzes revision
comparisons also reports edit-script size (`editScript.meanOperations`, `editScript.p95Operations`) and analysis
time (`analysis.meanMilliseconds`, `analysis.p95Milliseconds`).

CoRe scores data-dependence queries on resolved named definitions. The `data.resolutionRate` metric and
`unresolvedDataQueries` count show how many queries the adapter could score. A nonempty data run with zero resolved
queries fails.

## Compare against a baseline

```sh
.build/release/flowdelta-bench compare baseline.json results.json --tolerance 0.02
.build/release/flowdelta-bench compare baseline.json results.json --dataset core   # after `run --dataset core`
```

`compare` prints one line per metric. It exits 1 when any of these hold:

- a rate (precision, recall, F1, ARI, noise safety) dropped by more than the tolerance, in absolute terms;
- a deterministic size, such as edit-script length, grew by more than the tolerance as a share of the baseline;
- a metric broke its own limit, such as `noiseSafety.hiddenChangingRate` above 0.02;
- a gated metric in the baseline is missing from the results. Pass `--dataset` to compare only the dataset a
  partial run produced.

Wall-clock times are reported but never fail, because CI machines vary.

### Set or update the baseline

1. Run the **Benchmarks** workflow from the Actions tab (`workflow_dispatch`), or run `fetch` and `run` locally on a
   clean checkout of `main`.
2. Download the `benchmark-results-macos` artifact. Check that every active dataset is `completed` and that the
   numbers are what you expect.
3. Save it as `Benchmarks/FlowDeltaBench/baseline.json` and commit it, saying in the commit message which change
   moved which metric.

Until `baseline.json` exists, the workflow skips the comparison with a notice. When a change is meant to move a
metric, update the baseline in the same pull request, so the comparison keeps guarding against unintended
regressions.

## Determinism

```sh
.build/release/flowdelta-bench determinism --runs 3 --sample 10
```

This command analyzes up to `--sample` revision comparisons from each runnable dataset (ChangeGuard, PyRef and the
tangles; CoRe has none) in `--runs` separate processes. Each
process prints the SHA-256 of FlowDelta's JSON for every comparison, and the command fails if any digest differs.
Swift seeds hashing differently in each process, so this catches output that depends on dictionary or set order.
Point `--data-dir` at `Fixtures/synthetic` to run it offline.

## Add a dataset

1. Find its canonical source, a pinned version and its license. Add it to `datasets.json` only after checking the
   license, and give the license file's URL at that version.
2. Download each artifact once, record its SHA-256 in the manifest and run `fetch`.
3. Write an adapter in `Sources/FlowDeltaBenchKit` that conforms to `DatasetAdapter`, register it in
   `BenchRunner.defaultAdapters`, and add a small hand-written fixture in the dataset's format under
   `Fixtures/synthetic`, with a test.
