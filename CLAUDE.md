# CLAUDE.md — working notes for agents & contributors on `running-ng`

Auto-loaded context for Claude Code (and orientation for contributors).
`README.md` is the human-facing overview: what the tool is, how to run it, how
to add a benchmark or an experiment. This file holds what doesn't belong there —
the internals you need when something breaks, the exact contracts, the
hard-won gotchas, and the current list of known-broken files.

## What this is

- A Python benchmark-orchestration framework (fork of `running-ng`, upstream
  `anupli/running-ng`) used here to evaluate **OCaml** compiler/GC performance:
  it builds compilers (via `opam-compiler`), builds benchmark binaries per
  runtime, runs them under `perf` + `olly`, sweeps GC parameters, and emits
  data-contract artifacts.
- Benchmarks live in sibling repos: micro = `~/micro-benches` (13 suites, 196 enabled
  programs of 200 declared; 195 of the 196 run on stock OCaml, `oxcaml_prefetch`
  needs an OxCaml runtime), macro = `~/macro-benches` (23 suites declared, 21 with
  programs, 94 enabled; merlin and lavyek disabled). Both are driven through
  `OCamlBenchmarkSuite`.
  Both repos also carry their own program list (`manifest.yml` /
  `benchmarks/manifest.yml`) with `args` copied verbatim from the matching base
  config here, so they can build and run themselves without this repo.
  `~/micro-benches/scripts/ci-manifest.py check --running-ng` diffs its manifest
  against `micro_base.yml` program-for-program and argument-for-argument — run it
  after touching `micro_base.yml`, since a program in only one of the two is
  either a benchmark that silently never runs or a sweep entry that fails every
  time.
- Entry points: `run_ocaml_bench_gc_sweep.sh` (build **+ run**) and
  `build_ocaml_binaries_gc_sweep.sh` (build **only**) → both find/create a tools
  switch (dune/ocamlfind), put it on `PATH`, then call `python3 -m running <cmd> …`.
  `runbms` builds olly per runtime itself (see "olly" below).
- Consumers: `~/ocaml-bench-dashboard` (owns the data contract + ingestor +
  dashboard), `notebooks/`, `scripts/plot_gc_sweep.py`.

## Hard rules (do not violate)

- **Do not comment on PRs, or add to PRs, unless explicitly asked to.**
- **No "Claude"/Anthropic/`Co-Authored-By: Claude` in commit messages.**
- **Remote is `origin = github.com/ocaml-bench/running-ng`**.
  Default working branch is **`adding-ocaml-support`** (all the OCaml support;
  it is also `origin/HEAD`); `master` is the upstream JVM/DaCapo lineage.
  Commit/push only when asked.
- **Don't commit `gc-sweep-logs*/`, `*-logs/`, or other run output** — huge and
  timestamped.
- **Config layering is law:** an experiment `includes:` a base
  (`base/ocaml/{micro_base,macro_base}.yml`) and declares only `runtimes`,
  `configs`, `modifiers`, `config_sweep`, `comparisons`, and `overrides`. See
  "Config merge" below — getting it wrong is the #1 config bug.
- Keep this file and the header comment of any config you touch consistent
  with every commit. For `README.md` and `docs/`, follow the docs rule below.
- **Human-facing docs are written by a human.** `README.md` and every other
  `.md` file except this one are maintained by hand. When a change calls for a
  docs update, do not edit the prose. Put an invisible HTML comment next to the
  passage that needs to change, saying what changed and what the text should
  now say: `<!-- TODO(docs): ... -->` (it does not render). When a PR is being
  prepared, list every such comment so they can be resolved by hand before
  merge: `grep -rn 'TODO(docs)' --include='*.md' .`
- **Comments only where the code is not self-explanatory.** Never add a comment
  that restates the code. Where one is needed, keep it short and explain the
  intent or the non-obvious constraint at a high level, for a human reader.

## Branch state (read before editing docs)

`adding-ocaml-support` is the trunk of this fork. As of 2026-07-31 it carries
the data contract (PR #5), reproducible switch provisioning (PR #4) and memtrace
support (PR #3) — all three merged, so the contract, `adapt`, `MemtraceAttach`
and the opam-root lock documented here are all present on it.

`knob-a-rungs` (the input-size ladders: `<tool>_..._{small,default,large}` rungs
in `macro_base.yml` plus the size/legacy tags) and `fix-switch-provisioning` are
merged into it too. The `knob-a-rungs` branch name keeps the historical label;
the docs and configs call it the input-size ladder.

Still unmerged:

- **`mmtk-minheap`** — `experiments/mmtk_minheap.yml` + its result file (see the
  known-broken table).

## Input-size ladder + tags (macro, `knob-a-rungs`)

Each macro tool has a `{small,default,large}` (a few also `huge`) input-size
ladder — rungs chosen so each reaches a different GC/runtime regime, not just a
scaled-up copy of the one below. `macro_base.yml` enables **every** program in
`benchmarks:` (all rungs + legacy = 94), and `tags:` carries the run selectors:

- `default_run` / `small_run` / `large_run` / `huge_run` — the rung of that size
  across every tool (`default_run` = 21, one per tool; `huge_run` = 1, zarith).
- `legacy` (30) — the pre-ladder benches kept but not run by default: original
  anchors, extra per-tool workloads (cpdf ops, alt-ergo problems, menhir
  grammars, devkit stre/network/gzip), and the frozen issue reproducers
  (`liq_video_frames_pool` #14533, `goblint` #13733).
- `all_benches` (94) — everything runnable at once.

Alongside those six, `tags:` carries the **runtime-feature** selectors, re-derived
2026-09-21 by reading every enabled benchmark and checking each claim against a perf
profile and an strace of the small rungs on 5.5.0: `weak_refs`, `ephemerons`,
`effects`, `domains`, `marshal`, `compare_hash`, `c_side_allocation`, `custom_blocks`,
`bigarrays`, `ffi_bulk`, `off_heap_accounting`, `lwt`, plus the documented gaps
`io_uring` and `ocaml_finalisers` (which error loudly when selected). A feature tag
earns its place only if it names runtime code someone actually edits AND selects a set
no other tag already gives you — that test removed `kcas`, `eio_fibers`, `atomics`,
`mutex_condition`, `pthread_affinity`, `foreign_threads`, `subprocess_spawn`,
`digests`, `lex_parse_engines`, `signals` and `memprof`. Every `exercised_by:` entry
carries a `verified_at:` citation, now including the measurement behind it;
`docs/ocaml/tags.md` is the human-facing page and the matrix lives in macro-benches'
CLAUDE.md.

**A bare run (no `RUNNING_TAG`) auto-applies `default_run`** (`runbms.py` — guarded
on the tag existing, so micro-benches is unaffected). So the standard suite is the
default rungs; other sizes / legacy / everything are opt-in via `RUNNING_TAG`. The
tag filter is *intersection-only* (can't re-enable a program absent from
`benchmarks:`), which is why `benchmarks:` lists everything. (The per-tool
`*_ladder_5.5.0.yml` one-tool olly-pass configs are not on this branch; narrow
`overrides.benchmarks` to a tool instead, and pass
`RUNNING_TAG=small_run,default_run,large_run` for all three rungs.)

## Where things live (read first)

- `src/running/command/` — subcommands registered in `__main__.MODULES`:
  `fillin`, `runbms`, `buildbms`, `minheap`, `log_preprocessor`, `adapt`.
  (`genadvice.py` exists but is **not** registered — dead code, not reachable
  as a subcommand.)
- `src/running/__main__.py`: besides dispatch, its `finally` calls
  `OCaml.release_opam_lock()`, which drops the shared locks this run holds on
  its opam roots.
- `src/running/`
  - `runtime.py` — `OCaml` / `OxCaml` / `OCamlMMTk` / `NativeExecutable` + the
    JVM/JS lineage; builds each runtime's compiler into its opam root, satellite
    switches.
  - `opam_roots.py`: one opam root per compiler identity (see "Opam roots").
  - `switches.py`: running-ng's own tools switch, in its own root.
  - `olly/`: olly built per runtime, with its dependency lock, overlays and
    patches (see "olly" below).
  - `benchmark.py` — `OCamlBuiltBinaryBenchmark` (build contract, binary
    caching, `.build-failed` sentinel) and the `PerfAndOllyAttach` run path.
  - `suite.py` — `OCamlBenchmarkSuite`, `OCamlMulticoreBenchmarkSuite`,
    `OCamlOxcamlBenchmarkSuite`, `OCamlMacroBenchmarkSuite`.
  - `modifier.py` — `OCamlRunParam`, `EnvVar`, `Wrapper`, `ProgramArg`,
    `PerfAndOllyAttach`, `MemtraceAttach`, `ModifierSet`, `Companion`,
    `CpuPin`.
  - `osinfo.py` — the OS abstraction: PID-to-executable lookup, host probes
    for the log prologue, CPU/SMT/NUMA topology, and the pinning command.
    Everything degrades rather than raising, because it all runs on the
    measurement path.
  - `counters.py` — hardware counter backends (`linux-perf`, `freebsd-pmc`,
    `macos-mperf`, `none`) behind one interface.
  - `config.py` — includes/overrides merge, `validate()`, `validate_tags()`,
    `apply_tag_filter()`.
  - `contract/` — native contract emission (`native.py` orchestrates,
    `emit.py` normalizes, `vocab.py` is generated from the OCaml contract).
  - `analysis/json_sidecars.py` — sidecar discovery/parsing (new per-tool form
    plus the old combined form).
- `src/running/config/` — `base/ocaml/{micro_base,macro_base}.yml`,
  `examples/` (`baseline_{micro,macro,variants,sweep}.yml`, the copy-me
  templates `docs/ocaml/adding-an-experiment.md` walks through, plus the
  smoke tests), `experiments/` (one file per lab run, plus a few
  `*.md` findings write-ups). `experiments/` was cut to six on 2026-09-23
  (`{micro,macro,macro_fp_flambda,macro_sweep}_5.5.1.yml`, `mmtk_macro.yml`,
  `memtrace.yml`); the 5.4.1/5.5.0-era investigations are in git history, not
  the tree. **Everything from the JVM/DaCapo lineage lives
  under `upstream/`** (`base/upstream/*.yml`, `examples/upstream/*.yml`),
  segregated on 2026-09-23 so it is not mistaken for something this fork runs.
  Put nothing OCaml there and change nothing in it that upstream might also
  change. The fork's own early OCaml scaffolding that had been mixed into that
  lineage (`base/ocaml.yml`, and the `ocaml.yml` line it added to `jvms.yml`,
  plus `examples/ocaml_example.yml`) was deleted the same day: superseded by
  `base/ocaml/` and `examples/`, and `jvms.yml` is byte-identical to upstream
  again.
- `contract-adapter/` — OCaml legacy→contract adapter + `gen_contract_py.py`
  (regenerates `src/running/contract/vocab.py` from the contract). The adapter
  reads the whole run config (`--config`, the PyYAML-resolved `runbms.yml` that
  `running adapt` passes; `--runbms` picks another copy). PyYAML is needed
  because `runbms.yml` carries anchors from `macro_base`, which the OCaml YAML
  reader rejects; `bin/adapter` run directly then falls back, with a warning, to
  identity from the filenames. With an `experiment`
  block it resolves declared dimensions and checks views with the ingestor's
  rules, and writes `experiment.yml` beside `contract/`, keeping an existing one
  since it is edited by hand. It also maps `builds.json`. Unlike native
  emission, it treats observer-type modifiers without `measurement_only` as
  measurement-only, because runs older than the flag never set it.
- `experiments/memtrace-poc/` — a standalone `Makefile` + `summarize_json.py`
  for poking at memtrace output; separate from the shipped
  `config/experiments/memtrace.yml`.
- `run_ocaml_bench_gc_sweep.sh`, `build_ocaml_binaries_gc_sweep.sh`,
  `install_deps{,_linux,_macos,_freebsd}.sh`, `scripts/plot_gc_sweep.py`,
  `scripts/portability_probe.sh`, `notebooks/`.
  The three `install_deps_<os>.sh` clone `micro-benches` and `macro-benches`
  **beside this repo** if they are absent, and skip any directory that already
  exists; `BENCHES_DIR` / `MACRO_BENCHES_DIR` redirect them. They install cmake
  and libffi for olly but do not build it. They deliberately do **not** run
  macro-benches' `make setup` (slow, and it fails for reasons unrelated to this
  repo). The bench service passes explicit `RUNNING_*_BENCH_DIR` pointing at its
  own pinned checkouts under `$BENCH_AGENT_STATE`.
- `README.md` — deliberately short: what this is, quick start, and links out.
  Reference material lives in `docs/ocaml/` (`running.md` covers the scripts,
  subcommands, env vars and output layout; then `configs.md`, `runtimes.md`,
  `modifiers.md`, `tags.md`, `adding-a-benchmark.md`,
  `adding-an-experiment.md`). Put new OCaml-facing prose there, not in the
  README.
- `docs/` — upstream's mdBook (`docs/src/`, JVM-oriented). The fork's docs
  are `docs/ocaml/`; per-OS status is `docs/ocaml/portability.md` (a short
  summary for humans) and the section below (the detail).

## Build / run

- Env vars: see the table in `docs/ocaml/running.md`. `RUNNING_BENCH_DIR` and
  `RUNNING_MACRO_BENCH_DIR` are **synonyms**, and **both** launch scripts now
  export both, with a lazy `../micro-benches` fallback that does not require the
  directory to exist. Until 2026-08-10 only `run_ocaml_bench_gc_sweep.sh` did
  that; `build_ocaml_binaries_gc_sweep.sh` read `RUNNING_BENCH_DIR` alone and
  resolved its fallback **eagerly** under `set -e`, so a macro-only *build* that
  set only `RUNNING_MACRO_BENCH_DIR` aborted when `~/micro-benches` was absent — and
  when it was present, the macro config's `${RUNNING_MACRO_BENCH_DIR}` reached
  the YAML unset. Keep the two blocks identical. The expansion is still the
  trap: `${…}` in a config is read at YAML-load time, so an unset variable gives
  you paths starting with its literal name rather than an error.
- Commands (`python3 -m running`, or the launch scripts):
  - `runbms LOG_DIR CONFIG` — build (skips if the output binary exists) then run.
    Extra args after the script name are forwarded (`-i`, `--resume`, `-d`, …).
  - `buildbms CONFIG` — build only. Prints a per-benchmark OK/FAILED table.
  - `minheap CONFIG RESULT.yml [-a N]` — per-(benchmark,config) binary search
    for the smallest heap. Needs binaries built; writes RESULT incrementally
    (**resumable** — skips benches already recorded).
- Runtimes: `OCaml` (`version:` | `commit:`/`hash:` | `executable:`), `OxCaml`,
  `OCamlMMTk`. Each non-`executable` runtime gets its own opam root (see "Opam
  roots" below), holding one switch named `runtime`.
  `version:`/`commit:` both resolve to a **git SHA** before anything is built:
  `version: "5.5.0"` is the release tag's commit, built with `opam-compiler create
  ocaml/ocaml:<sha>`, not the `ocaml-base-compiler` opam package. That is what keeps
  a runtime immune to whatever a shadowing opam repo publishes under the same
  version number. An abbreviated SHA is refused.
- **OxCaml** roots need the opam-compiler from ocaml-opam/opam-compiler#42
  (OxCaml has no compiler opam file in its tree; the released plugin silently
  builds a *stock* compiler from OxCaml's source). Until #42 is released,
  `switches.py` pins the tools switch's opam-compiler to that PR's commit
  (`pins:`; the commit is tagged `running-ng-pin-3add038` on udesou/opam-compiler
  so it stays fetchable if the PR branch is rewritten); once released, delete
  the pin and `running.switches ensure` rebuilds the tools switch. The plugin
  installs the dune and menhir the commit's `oxcaml-dev.opam` asks for into a
  build switch inside the root, then builds OxCaml into the runtime switch
  with that dune. The runtime switch gets only the compiler (no oxcaml/opam-repository,
  no `+ox` packages), so micro benchmarks whose build scripts `opam install`
  packages fail on OxCaml. Nothing beyond the build's own flags is configured:
  OxCaml runtimes need `configure_args: ["--enable-multidomain",
  "--enable-poll-insertion", "--enable-stack-checks"]` (the old recipe's flags;
  without the first two, multicore programs fail with "failed to allocate
  domain"). `OxCaml.__init__` refuses a compiler that rejects mode syntax.
  `GITHUB_TOKEN` avoids GitHub's API rate limit while the plugin resolves the
  source. Roots built by the earlier recipe flow were removed from this machine
  2026-11-10; the identity does not record the build method, so remove any
  left elsewhere.

### Opam roots (`opam_roots.py`)

- **One opam root per compiler identity**, under `$RUNNING_OPAM_ROOTS` (default
  `~/.cache/running-ng/opam-roots/`; the bench service points it under its state
  dir). The identity is everything that determines the root's contents: runtime
  type, repo, the compiler's git SHA, `configure_args`,
  `relocatable`, and the opam-repository commit the root is initialised from
  (`opam_roots.OPAM_REPOSITORY_COMMIT`, bumped by PR; `opam_repository:` on a
  runtime overrides it). The directory name is `<type>-<sha12>-<hash>`, and
  `root.json` records the identity in full, so two runs with different pins never
  share a root. The runtime's *config name* is not part of it: two runtimes
  declaring the same compiler share a root.
- **Reused whenever the identity matches**, never rebuilt: there is no leftover
  switch to guess about, so `RUNNING_REUSE_SWITCHES` is gone (a warning if set).
  To force a rebuild, delete the root (`python3 -m running.opam_roots list`).
- **Built in place, not moved into place**: a compiler records its install path,
  so a root cannot be built elsewhere and renamed. It is built at its final path
  under `<key>.create.lock`, and `root.json` is written last; a root without it is
  incomplete (an interrupted build) and is wiped and rebuilt by the next run.
- **Locks are per root**: a run holds `<key>.use.lock` shared for as long as it
  uses the root; `gc` takes both locks without waiting and skips busy roots.
  Separate create/use locks are deliberate: one lock taken shared and upgraded to
  build would deadlock two runs that both find the root missing.
- **The download cache is shared** (`$RUNNING_OPAM_ROOTS/download-cache`, a
  symlink from each root): opam addresses it by checksum.
- **opam-compiler is run directly** from the tools switch (`RUNNING_OPAM_COMPILER`
  overrides it): a runtime root registers no plugins.
- **running-ng's own switch** (tools) lives in its own root,
  `$RUNNING_OPAM_ROOTS/running-ng`, initialised from the same pinned commit;
  `python3 -m running.switches root` prints it. Nothing running-ng does touches
  the user's `~/.opam` any more; old `running-ng-*` switches there are unused.
- `python3 -m running.opam_roots list` shows each root and what built it; `gc
  --unused-for DAYS [--dry-run]` removes roots unused that long. Manual only.
- Disk: ~0.1 GB of repository metadata per root plus the compiler switch
  (~0.7 GB for 5.4.1); first build of a 5.4.1 root ~100 s on 32 cores.
- **dune is the tools switch's, for every runtime**: `switches.py` pins it
  (3.24.2) and runtime roots hold only the compiler, so two runtimes compared
  in one run, or provisioned months apart, build with the same dune, and it is
  built with stock OCaml so it never has to bootstrap on the compiler under
  test. It reaches builds through `PATH` (the launch scripts put the tools
  switch's `bin` after the runtime switch's), and `tool_versions.dune` in the
  contract records it. `ocamlfind` reaches builds the same way; macro-benches
  points it at each runtime with its own `findlib.conf` (`use_prefix_findlib`).
  `dune_version:` / `dune_commit:` on a runtime are
  refused. History: each root used to install its own pinned dune, which
  broke whenever a compiler outran it: 3.22.1 could not bootstrap on 5.6
  trunk, OxCaml needed oxcaml/opam-repository's `3.22.2+ox`, and OxCaml main
  after oxcaml#5462 bootstrapped neither. Before raising the pin: build the
  *whole* suite with the candidate on stock, trunk and OxCaml, and note that
  an already-populated `macro-benches/duniverse/` keeps its old `dune-project`
  until `make setup` is re-run.
  Also build olly: dune 3.25 (ocaml/dune#16223) sandboxes ctypes' generated
  stub compile, and olly's vendored hdr_histogram then cannot find its own
  header (fixed upstream by ocaml-multicore/hdr_histogram_ocaml#15, open) or
  ctypes' headers (a dune limitation with a vendored ctypes). The fix for both
  is declaring them as `deps` in
  `olly/patches/hdr_histogram-vendored-ctypes.patch`; it is in closed #56.
- The overlay repo is **opt-in** (`relocatable: true`) and scoped to one switch.
  It used to be added to every switch with `--set-default`; see the gotcha below.
- `configure_args:` is honoured (passed as `--configure-command "./configure …"`).
  `make_targets:` is **not implemented** — don't put it in a config.

### olly (`src/running/olly/`)

- **Built per runtime, with that runtime's compiler**, because olly reads the
  runtime's runtime_events counters and their enum differs between compilers
  (OxCaml shifted it; a stock-built olly misread OxCaml's major words). Nothing
  is installed in the runtime's switch.
- **Which olly:** `COMMIT` in `olly/__init__.py` by default. `OLLY_COMMIT=<sha>`
  overrides it for a run (the bench agent passes its pin this way) without
  touching anything tracked; `OLLY_DIR` builds a working tree as-is (uncommitted
  changes included, keyed on their content); `OLLY_BIN` (a binary or its
  directory) uses one olly for every runtime and builds nothing. `OLLY_DIR`
  with `OLLY_COMMIT` is an error.
- **Sources are prepared once per olly + inputs** under
  `$RUNNING_OPAM_ROOTS/olly/src/<sha12>-<hash>`: olly from a cached bare clone
  (`olly/git`), the lock's archives (sha256-checked, cached in
  `olly/downloads`) into `duniverse/`, plus `duniverse/dune` = `(vendored_dirs
  *)` (without it, warnings in vendored code are errors), the overlays and the
  patches. The hash covers the lock, overlays, patches and `PREPARE_VERSION`
  (bump it when `prepare()` changes what it writes).
  `.running-ng-olly.json` is written last.
- **Built into `<runtime root>/olly/<key>/`** with `dune build --profile release`
  in the runtime's switch env, by `runbms` before the benchmark builds, only for
  runtimes whose configs attach olly (`PerfAndOllyAttach`). A failure is fatal
  before any run; the log is `<root>/olly/<key>.build.log`. Executable-mode
  runtimes build under `olly/builds/<hash of the executable>/`. A root's builds
  go with it on `opam_roots gc`; `olly/` itself is never collected.
- **The lock** (`olly-deps.opam.locked`, opam-monorepo format) is for `COMMIT`'s
  depends, snapshotted in `olly-depends`. A commit whose depends differ is
  re-locked into `olly/locks/` (installs `opam-monorepo.0.4.3` into the tools
  switch on first use; 0.5 needs dune >= 3.24). `dune` and `dune-configurator`
  are held < 3.23, a leftover from OxCaml roots having their own 3.22.2+ox;
  it can rise to the tools switch's dune at the next re-lock. Python fetches the
  archives itself, so a normal run needs no opam-monorepo.
- **To bump olly:** `python -m running.olly lock <sha>`, set `COMMIT`, check the
  patches still apply (`python -m running.olly prepare`), run a config with
  `perf_grp1` on stock and OxCaml.
- **Overlays:** jsont and bytesrw >= 0.4 have no dune port, so they come from
  their release tarballs (`OVERLAY_SOURCES`) with the dune files in
  `olly/overlays/`. A re-lock refuses an olly whose constraint on either changed.
- **Patches** (`olly/patches/`, all meant to go upstream, ocaml-bench/running-ng#36):
  hdr_histogram's ctypes stanza cannot find ctypes' headers when ctypes is
  vendored; ctypes needs an eta-expansion on OxCaml; olly's 5.3/5.4 counter
  shim names `EV_C_MAJOR_ALLOCATED_WORDS`, which OxCaml (reporting `5.4.0+ox`)
  calls `EV_C_MAJOR_SLICE_ALLOC_WORDS`, so the patch picks a shim on the `+ox`
  suffix; dune-configurator re-exports `result`, whose parameters OxCaml main
  made `any`, so the patch aliases `Stdlib.Result` instead, which compiles on
  both (dune main still has the re-export; macro-benches' patch 71 splits it per
  compiler instead). A patch that no
  longer applies is fatal; drop it once upstream.
- olly's allocation counters are emitted at minor GCs, so a run with none
  reports zero (OxCaml's almabench at -O3 allocates ~1100 words and never
  collects).

### Benchmark build contract

`OCamlBuiltBinaryBenchmark._run_build` activates the runtime's switch env,
overlays `build_env:` then `runtime.get_build_env_overrides()`, and runs the
build script with `cwd = benchmark_dir`, prefixed by
`runtime.get_command_prefix()` (`setarch <arch> -R` for MMTk, empty otherwise):

| Variable | Value |
|---|---|
| `RUNNING_OCAML_BENCH_DIR` | the benchmark's `path:` |
| `RUNNING_OCAML_OUTPUT` | `binary:` (with `{benchmark}`/`{runtime}` expanded, relative to `path:`) else `_build_status/<benchmark>-<runtime>` at the top of `path:`'s git repo (else under `path:`) |
| `RUNNING_OCAML_RUNTIME_NAME` | the runtime's config-file name |
| `RUNNING_OCAML_SWITCH` | switch name (`runtime`), when not in `executable:` mode |
| `RUNNING_OCAML_SWITCH_PREFIX` | that switch's prefix, likewise |
| `OPAMROOT` | the runtime's opam root, so `opam var --switch` in a build script resolves there |

Post-conditions and caching:
- The script **must** create `RUNNING_OCAML_OUTPUT`, or the build is an error.
- `_build_status/` holds the binaries, their stamps and `.build-failed`
  sentinels, and a `.gitignore` of `*` that running-ng writes, so no benchmark
  repo needs an entry and build outputs never show as changes. Build scripts put
  anything else they emit per runtime next to `RUNNING_OCAML_OUTPUT`.
- A successful build writes `<output>.build-stamp` (JSON): the runtime's
  `get_build_identity()` (opam root name, else compiler identity) and, when the
  benchmark dir is in a git repo, its top level, `HEAD` and a hash of the
  uncommitted changes under the benchmark dir and its build script (`git diff
  HEAD` + untracked non-ignored files; `""` when clean); outside git, `content`:
  a hash of every file under the benchmark dir and build script, skipping
  `_build*` dirs. Both are read once per process (`source_state`,
  `content_state`). An existing binary is reused only when its stamp
  equals the current one; otherwise it is deleted and rebuilt (warning
  `Rebuilding ...: <what changed>`), as is a binary with no stamp.
  `always_build: true` always rebuilds. Uncommitted edits outside the benchmark
  dir (shared scripts) count only once committed.
- Before building, `prebuild` runs `ensure_setup`: in each benchmark repo with
  `scripts/setup-stamp.sh` (macro-benches) it runs `--check`, and on failure
  `SKIP_TEST_BUILD=1 make setup` (log `setup-<repo>.log` in the build log dir);
  a failed setup stops the run.
- A failed build writes `<output>.build-failed`; **later runs with the same
  compiler refuse to retry** until the sentinel is deleted.
- `runbms` builds every (benchmark, runtime) pair before the first run and
  **exits 1 before any run** if one failed, listing each with its reason.
  `--skip-build-failures` runs the rest and never runs a failed one; either way
  the failures are also written to `build-failures.json` in the run dir (the bench
  service reads it);
  `--retry-failed-builds` (the bench service) rebuilds despite a sentinel,
  with a warning. `buildbms` exits 1 too.
- An invocation that ran and failed (exit other than `expected_exit`, timeout,
  output check, harness exception) prints `.`/`X` and is appended to
  `run-failures.json` in the run dir: suite, benchmark, runtime, config,
  invocation, `kind` (`error`/`oom`/`timeout`/`check`/`exception`, or `no_olly`
  when it exited 0 before olly could attach: unmeasured), `returncode`,
  `reason`, `log`. runbms still exits 0; the bench service counts a cell with
  any failure as failed. No file when nothing failed.
- **Builds run in parallel** when every benchmark's tree has `.parallel-builds`
  at its root (macro-benches does; micro-benches does not, as each program builds in
  a `_build/` shared across runtimes). `--build-jobs N` (runbms and buildbms)
  caps it; the default is min(16, cores), and 1 builds one at a time. A build
  script's programs for one runtime still run in turn in one worker (rungs share
  that runtime's caches and prefixes). Compiler roots build concurrently
  whatever the tree, unless `--build-jobs 1`. With more than one job each
  build's output goes to `<log dir>/build-logs/<benchmark>.<runtime>.log`
  instead of the console. Measured on monolith (32 cores, cold, dune cache off,
  2 runtimes x 94 programs): 836 s sequential, 431 s at 16 jobs; infer's chain
  bounds it, so more jobs do not help. Peak memory is set by the largest single
  build (OxCaml jsoo, ~20 GB), not by the job count.
- The sentinel holds the compiler's git SHA (`OCaml.get_compiler_identity()`,
  resolved before its root was built). A sentinel from another compiler,
  or an empty legacy one, is stale: the build reruns with a warning.
- In-memory binary cache is keyed on `runtime.get_cache_key()`, which includes
  the runtime's *config name* — so `ocaml-5.4.1` and `ocaml-5.4.1-flambda`
  never share a cache entry despite the same `version:`.

### Output naming

`<bm>.<hfac|0>.<size|0>.<config with "|"→".">.<suite>.log`, sidecars
`olly_<same base>.json` / `perf_<same base>.json`, `.gz` when
`compress_logs` is true (its default when unset is **true**; both OCaml bases
set it to `false`). Also written into the run dir: `runbms.yml` (merged config,
post-`RUNNING_TAG`), `runbms_args.yml`, and `builds.json` (`record_build`: per
(suite, benchmark, config string) that ran, its binary's build stamp, with the
repo as its origin URL, normalised and without credentials). The native emitter
turns it into the manifest's `builds` (config strings mapped to `config_id`,
only benchmarks and configs with measurements).

memtrace adds `memtrace_<same base>.<invocation>.trace` (raw) and
`memtrace_<same base>.<invocation>.json` (folded-stack summary). These are
**per invocation**, not per cell, because a trace covers one process lifetime —
so unlike the olly/perf sidecars they are not appended to.

## Platform support (Linux, FreeBSD, macOS)

The goal is "the same harness runs everywhere and emits contract-conformant
data", NOT numbers comparable across operating systems. Allocators, page
policy and schedulers differ too much for the latter to mean anything.

### Counter backends (`counters.py`)

| backend | tool | notes |
|---|---|---|
| `linux-perf` | `perf stat --json --inherit -p PID` | arms via the `--control` fifo handshake |
| `freebsd-pmc` | `pmcstat -C -d -t PID -p EVENT` | arms by waiting for pmcstat's `#` header |
| `macos-mperf` | `mperf -j -p PID` | perf's `--control` handshake and NDJSON; setuid-root install only |
| `none` | nothing | supported configuration, not a failure; olly and rusage still run |

All of them ATTACH to a PID the harness already owns. This is deliberate and
should not be "simplified" into letting the tool launch the benchmark:
attaching is what keeps the benchmark our own direct child, so its exit status
still tells a crash from a clean run and a timeout can still kill it.
FreeBSD's `pmc stat` would have been a far easier parse and always returns 0
(`cmd_pmc_stat.c:481`), so every SIGSEGV would have read as a good
measurement.

Backends normalise to `{event, counter-value}`, stored under `"perf"` for
backward compatibility, with `counter_backend` recording which tool ran.
On every backend, `page-faults` reads low against rusage on short runs
(0.47 on almabench under pmcstat): faults taken before the attach are a large
fraction of the run. Expected, not a defect.
`RUNNING_NG_COUNTER_BACKEND` forces one, which is how the FreeBSD path is
exercised on Linux (see `tests/fixtures/fake_pmcstat.py`, and
`fake_mperf.py` for macOS).

### CPU pinning (`CpuPin`, `osinfo.partition_cpus`)

The pinning MECHANISM is per-OS (`taskset -c`, `cpuset -l`, nothing on
macOS). The CPU LIST cannot be: on one Ryzen 9 9950X, Linux enumerates SMT
siblings as (0,16),(1,17)... so one-thread-per-core is `0-15`, while FreeBSD
on the same silicon enumerates (0,1),(2,3)... so it is `0,2,...,30`. So the
list is derived from the running machine, never written into a config.

`CpuPin` options:

- `val` (default `0`): whole physical cores handed to the observers instead
  of the benchmark. Raising it takes cores from the benchmark and so changes
  what is being measured. Not a mid-sweep decision.
- `one_node` (default false): confine the benchmark to one NUMA node and give
  the others to the observers. Exactly a no-op on a single-node machine, so it
  is safe to leave on in a shared config. `pin_lavyek` sets it.

**Observer placement.** olly and the counter tool are pinned to the complement
of the benchmark's set. olly is the one that matters: `perf stat` in counting
mode only reads counters at the ends, while olly continuously drains the
runtime_events ring alongside the benchmark.

Under `one_node` the benchmark's own SMT siblings are left IDLE rather than
given to the observers. With a whole spare node available the siblings buy
nothing and would contend for the same physical cores, so `one_node` genuinely
means no SMT contention. Without it, the siblings are the only spare CPUs
there are, so they go to the observers and the isolation is weaker than it
looks. Decided 2026-09-09 after measuring on a 2-socket Xeon that every one of
the benchmark's 10 cores had its sibling in the observer set.

Note `cpuset -l` sets CPU affinity but not the NUMA memory domain, so observer
allocations can still land on either node. `cpuset -n` is the knob if that
ever matters.

### FreeBSD specifics

- **PMCs need no root**, but `hwpmc` must be loaded (`kldload hwpmc`).
  `hwpmc(4)` requires root only for system-scope PMCs; process-scope ones need
  `p_candebug(9)`, and `security.bsd.unprivileged_proc_debug` defaults to 1.
- **Event names differ and are all-or-nothing.** `task-clock`, `cycles`,
  `branch-misses` and `cache-misses` do NOT resolve; one bad name
  makes pmcstat exit 71 and write nothing, so the whole group yields no
  counters. `perf_grp1/2/3` carry the FreeBSD names in `val_freebsd`.
  `pmc list-events` (not `pmc list`) enumerates what a CPU supports.
- **Page faults come from a SOFT PMC**, `PAGE_FAULT.ALL` (`pmc.soft(3)`),
  aliased onto perf's `page-faults`. Soft PMCs are a separate hwpmc class with
  their own 16 rows, so they cost no programmable counter. `PAGE_FAULT.READ`
  and `PAGE_FAULT.WRITE` also exist and have no Linux equivalent. `task-clock`
  has no usable equivalent (`CLOCK.STAT` is ~127 Hz), so a FreeBSD run is
  missing that one contract metric and no other; olly's `cpu_time` covers what
  it was wanted for.
- **Counter ceiling is 7**: 3 fixed-function plus 4 programmable (four, not
  eight, because SMT is on). `perf_grp3`'s `val_freebsd` is exactly at that ceiling.
  hwpmc never multiplexes, so it hard-fails where perf would silently
  time-slice and scale.
- **pmcstat's intermediate rows are stale, not sampled.** hwpmc saves a
  process-scope counter when the target is switched out, so only the final row
  written at exit is the true total. This is why a killed or unready pmcstat
  has its output discarded rather than parsed.
- **`install_deps_freebsd.sh` assumes no root.** opam goes in as a user-local
  static binary, sandboxing is off (bubblewrap is Linux-only), and `--check`
  reports what needs an administrator instead of failing halfway.
- No bash in the base system, so the FreeBSD script and the probe are POSIX
  `sh`. `/bin/true` is `/usr/bin/true`; python3 is in `/usr/local/bin`.
- **Macro runs 95 of 95** once the system libraries in macro-benches' README
  are installed; `make setup` applies its five FreeBSD source patches.
- **Untested on FreeBSD:** lavyek (private repo, disabled for everyone),
  OxCaml, and run-to-run variance (every run so far was one invocation).

### macOS

Counters come from mperf (github.com/tmcgilchrist/mperf), which speaks perf
stat's `-p`, `--delay -1 --control fifo:` and `--json` (perf 7.0's shape), so
`MperfBackend` is `PerfBackend` with a different command line and
`parse_perf_ndjson` reads its output unchanged. The binary is `mperf` (opam
package `macperf`); `install_deps_macos.sh` pins tmcgilchrist/mperf master.

- **Root, via setuid only.** Programming the PMU needs root
  (`kpc_force_all_ctrs_set` claims it globally; no entitlement avoids that).
  The backend is used only when `mperf` on PATH is setuid root (or the
  harness is root), and warns once with the fix otherwise. mperf runs the
  target, `-o` and `--control` as the invoking user, and a setuid install may
  only `-p` that user's processes. `install_deps_macos.sh` builds it at
  `MPERF_COMMIT` in `~/.cache/running-ng/mperf`; `--setuid-mperf` installs it
  to `/usr/local/bin` with one sudo, and without it the script prints the
  commands.
- **Event names are mperf's own** (`mperf -l`): only cycles, instructions,
  branches, branch-misses, task-clock and page-faults match perf. Each name
  means one PMU event per architecture; the Apple-only ones (map-stalls, the
  TLB events) do not exist on Intel Macs. `perf_grp2/3` carry a `val_macos`,
  which `MperfBackend` reads (its `VAL_KEY`); Apple silicon has no
  last-level-cache event, so grp3 uses L1 and TLB misses. mperf rejects the
  whole list over one unknown name; `tests/test_mperf_backend.py` pins the
  groups to the Apple silicon names.
- **task-clock and page-faults come from a kernel trace** (context switches
  and `vm_fault`), not the PMU. Through the harness, page-faults reads about
  1,700 below rusage: faults before the `-p` attach are missed, as with perf.
  Launched directly, it is about 95 below, as macOS counts some exec/dyld
  faults without tracing them.
- **One mperf at a time.** The PMU and kdebug trace are system-wide; runs are
  sequential, so this only matters if something else on the Mac is profiling.

macOS also has no API that binds a process to a core, so `pin_command` returns
`[]` and `CpuPin` contributes nothing there by design.
`time_stats` fails (BSD `time` has no `-f`) and `olly_gc` runs a bare `olly`,
which is not on PATH now that olly is built per runtime; `install_deps_macos.sh`
says so.

## Gotchas (hard-won — don't rediscover)

- **Config merge.** Including a base then redefining one of its **top-level
  scalars** (`invocations`, `schema_version`, `compress_logs`) at top level →
  `combine()` `TypeError`. Change them through `overrides:`. A top-level
  `benchmarks:` dict *merges/extends* the base's set rather than replacing it,
  so narrowing the suite must also go through `overrides:`.
- **Every modifier in a config string is part of the contract `config_id`
  unless its definition says `measurement_only: true`** (`NativeEmitter._descriptor`).
  The id hashes the runtime and those tokens (contract 1.1); dimensions are
  derived and not part of it. A token in `vocab.DIMENSION_OF_MODIFIER` keeps its canonical dimension
  (`s-32768` → `minor_heap`); any other becomes a dimension under its own name,
  `name=value` for `name-value` tokens and `name=true` for flags (a `ModifierSet`
  is one flag). The perf/olly/memtrace attach groups, the `pin_*` CpuPins,
  `time_stats`, `olly_gc` and `gc_verbose*` are marked. Leave the mark off
  anything that changes the measured program: before this rule, unregistered
  modifiers were dropped, so allocator `LD_PRELOAD`s, `oxgc` and `blas1` merged
  their configs (or shared ids across runs). The emitter warns about an
  attach/pin modifier without the mark. Replaying 22 older runs reproduced every
  stored id except those cases, and the 2026-08-19 owl sweep's 100 ids exactly.
- **No config needs a `_freebsd` variant.** Each backend names the
  `PerfAndOllyAttach` key it reads (`VAL_KEY`: `val_freebsd` for
  `freebsd-pmc`, `val_macos` for `macos-mperf`, `val` otherwise), and the harness takes that list once the
  backend is chosen, so one config runs on both hosts and forcing
  `RUNNING_NG_COUNTER_BACKEND=freebsd-pmc` on Linux picks up the hwpmc names
  too. `CpuPin` derives its CPU list from the machine. `PORTABLE_CONFIGS` in
  `tests/test_freebsd_event_groups.py` is what keeps this true: it fails if a
  listed config names a group with no `val_freebsd`.
- **`remote_host`, `minheap_multiplier`, `heap_range` and `spread_factor` do
  nothing for OCaml** and were dropped from the OCaml bases and configs on
  2026-09-23. The last three feed the JVM heap-factor sweep, reached only when
  `runbms` is given an `N` argument, and `OCaml*BenchmarkSuite.get_minheap()`
  returns 0 with a warning anyway; `remote_host: null` is just the default. Do
  not copy them back in from `base/upstream/runbms.yml`, where they are
  load-bearing.
  **`compress_logs: false` is not in that set:** absent, it defaults to `True`
  and every log and sidecar is gzipped.
- **`validate()` is strict about runtimes.** Declared-but-unused and
  compared-but-not-run are **errors**, not warnings. Comment out spare runtime
  declarations rather than leaving them in.
- **Logs carry the environment and process snapshots, redacted.** Every `.log`
  prologue lists the environment and the output of `w` and `top -c` (full
  command lines). Values of variables whose names contain TOKEN, SECRET,
  PASSWORD, CREDENTIAL, API_KEY, PRIVATE_KEY or AUTH become `<redacted>`, and
  `runbms.redact` masks credential-like `name=value` / `--name value` pairs,
  well-known token formats and `user:password@` URLs in all of it. Anything
  that matches none of these is recorded verbatim, and logs get published.
- **`--resume <run id>`** skips the cells listed in the run dir's `.cells-complete`
  (a cell is added once all its invocations ran and none failed). A cell that is
  not listed is rerun from invocation 0 after its leftover log, sidecars,
  memtrace files, contract rows and `run-failures.json` entries are deleted, so a session killed mid-cell leaves nothing half
  measured. The contract writer loads the measurements already in `contract/`
  and adds to them; only a fresh run starts them empty. A run dir from before
  the list existed is seeded from its logs on resume, which cannot tell a
  cut-off cell from a finished one (delete that cell's log to rerun it).
- **olly JSON sidecars are JSONL** — one line per invocation; don't infer
  invocation count from filenames.
- **Constructing an `OCaml` runtime builds its opam root.** `__init__` calls
  `opam_roots.ensure` eagerly, so `Configuration.resolve_class()` on a config
  that declares runtimes resolves refs over the network and builds any missing
  root. Parse YAML directly (`yaml.safe_load`) if you only want to inspect a
  config.
- **`opam compiler create` rejects a bare version.** `opam compiler create
  5.4.1` fails with `Invalid source: "5.4.1"`. It wants a source spec, which
  is what `runtime.py`'s `_opam_compiler_source` builds: `ocaml/ocaml:<sha>`.
  The harness is right; only hand-written probe commands get this wrong.
- **running-ng's own opam switches are declared in `switches.py`**, not
  discovered, and live in running-ng's own root (`python3 -m running.switches root`). `python3 -m running.switches status` says what exists and
  whether it matches what it was built from; `ensure` creates or rebuilds and
  puts the active switch back. Invalidation is by observed identity (package
  versions and pins). The state file is machine-local (`~/.cache/running-ng/`),
  deliberately not in the repo. There used to be a second, olly switch, because
  olly needs cmdliner >= 2.0 and opam-compiler pins < 2.0; olly is now built per
  runtime from vendored sources, so the conflict is gone.
- **Don't add a FreeBSD PMC event name you have not run on FreeBSD.** pmcstat
  allocates all-or-nothing, so one unresolvable name silently costs the whole
  group its counters. `tests/test_freebsd_event_groups.py` pins the verified
  set for this reason.
- **Sidecars are per tool now** (`olly_*.json`, `perf_*.json`). The old single
  combined `<base>.json` is still *read* by `analysis/json_sidecars.py` for
  backward compat, but nothing writes it. The combined object is still embedded
  in the `.log` after `*****`.
- **Empty olly/perf output across a run** → check `/tmp` free space first (a
  tmpdir leak filled the tmpfs; the per-invocation runtime_events ring then
  SIGBUSes). `_run_with_perf_and_olly` now warns below 1 GiB free and always
  removes its tmpdir.
- **macro-lavyek** suites need `|re_par-22|md_par-8|pin_lavyek` in the config
  string, else olly drops events and `wall_time` goes negative (≈ −4.7M s = the
  system uptime, because per-domain wall time falls back to `now - boot_time`).
  The `_par` modifiers **require explicit values** — the bare token `re_par`
  renders the literal `e={0}` into `OCAMLRUNPARAM`.
- **`ocamlrunparam:` (per-benchmark ring/domains, replaces global `re`/`md`).** A
  suite field — set on a suite (default for all its programs) or a single program
  (overrides the suite) — merged over the config-string `re`/`md` key-by-key with
  the benchmark's value winning (`Benchmark.attach_modifiers`). This let the macro
  `re-25|md-2` move **out of the config strings** and into the benchmarks that need
  it, so no global value shadows another. A default-ring probe of every heavy rung
  found most tools lose **no** olly events at the default runtime_events ring — they
  carry nothing. Seven suites overflow it and declare **`e=25,d=2`** at the suite
  level (`macro-{zarith,menhir-monorepo,eio,coq-monorepo,decompress,owl,ocamlc-self-compile}`;
  zarith drops ~290M events at default; owl and ocamlc-self-compile added 2026-10-09 after
  an aarch64 all_benches run showed owl_gc and ocamlc_compile_uucp_large overflowing). The
  `zarith_pi_huge` rung overflows even e=25, so it carries `e=26,d=2` per-program. `goblint_gen_default`, `goblint_gen_large` and `devkit_htmlstream_large` carry
  `e=25,d=2` per-program: they overflowed the default ring on a busy Apple M5
  (2026-10-19), though not on monolith, where e=25 left their wall time unchanged. The `d=2`
  is **required**, not just a domain cap: OCaml
  sizes the ring as `max_domains * 2^e`, so `e=25` alone at the default
  `max_domains=128` demands ~4GB and **aborts** (SIGABRT + "olly internal error") —
  `d=2` bounds it (~64MB). `e=25,d=2` is exactly the retired global `re-25|md-2`.
  `infer_*` instead set `"e=20,d=32"`: `--multicore` runs 13 domains, so `d` stays
  above that, and 32 * 2^20 words is the same 256MB the old `e=18,d=128` took, with
  a 4x larger ring per domain (e=18 lost events on infer_default, 2026-10-22). e>=22
  segfaulted it on 5.5.0.
  Configs now use a bare `perf_grp1` (lavyek still adds `re_par|md_par|pin_lavyek`);
  one specialised lab config still carries `re-25` but the suite values override it.
  Values are 5.5.0/32-core minimums — re-probe on a very different farm.
  An overflow makes olly write `stats_reliable: false`; the harness warns, and
  both producers mark every olly metric of that invocation `invalid` (contract
  1.1), so consumers exclude them. `perf_incomplete` does the same for perf.
- **`-d` (dry run) still builds compilers.** `opam_roots.ensure` is called from
  `OCaml.__init__`, which `Configuration.resolve_class()` runs before any
  dry-run check — so `-d` on a config with an unbuilt runtime compiles a
  compiler from source before printing anything. It *is* honoured for contract
  emission (`schema_version and not is_dry_run()`). Use a config whose roots
  already exist if you only want to expand the grid.
- **A benchmark whose success is a non-zero exit needs `expected_exit:`.** The
  runner classifies any `returncode != expected_exit` (default 0) as
  `SubprocessrExit.Error`, and `contract/native.py` drops crashed invocations
  wholesale — so without the declaration the cell's olly/perf data is silently
  absent from `contract/`, while the legacy adapter (which has no exit status)
  drops only what the run log shows as a crash (`Fatal error:`, or a
  non-positive olly wall time with under a tenth of the median CPU time) and
  keeps the rest. That divergence is invisible unless you diff the two paths. No
  benchmark needs it today: `alt_ergo_unsat_smt2` exited 142 under
  `--timelimit 15` until 2026-10-06, and now stops at `--steps-bound 12000`
  and exits 0 (a timeout raised from a signal handler is fatal on OxCaml). The
  field name and exact-equality semantics match macro-benches'
  `benchmarks/manifest.yml`, so keep the two in sync.
- **memtrace is opt-in per benchmark, and silently so.** `MemtraceAttach` only
  exports `MEMTRACE`/`MEMTRACE_RATE`; tracing happens only if the binary itself
  calls `Memtrace.trace_if_requested ()` (macro-benches patches this into
  `test_decompress` alone). `Modifier.excludes` is exclusion-only — there is no
  allowlist — so `memtrace_grp1` carries an `excludes:` map naming every *other*
  program, which means adding a benchmark to a **new** suite silently escapes the
  list. The real safety net is `runbms`'s warning when tracing was requested and
  no trace file appeared; trust that, not the excludes map. Sampling: memtrace's
  own default is `1e-6`, so `val:` is a multiplier on a very sparse baseline
  (`0.001` ≈ 950× more samples, 6.7 MB for a ~1.7 s run).
- **Never add an opam repo with `--set-default`.** It writes the repo into the
  opam *root's* default set at priority 1, not the switch's — so it reconfigures
  the user's whole opam installation and then shadows `opam.ocaml.org` for every
  switch they create later. `_ensure_switch` did this with dra27's relocatable
  fork, which silently substituted a 5.5 dev snapshot (`5.5.0+dev0-2025-04-28`,
  no `Ptyp_functor`) for released 5.5.0 and broke both a third party's unrelated
  merlin install (ocaml/merlin#2108) and this repo's own tools switch — ppxlib's
  `ast_505.ml` stopped type-checking, so a cold macro-benches setup failed at its
  test build. Now opt-in via `relocatable: true`, switch-scoped. To audit a
  machine: `opam repo list --all`, then
  `opam repo remove relocatable -a --set-default`.
- **opam-compiler is run as a binary, not as an opam plugin**: a runtime root has
  no `plugins/bin`, so `opam compiler create` would fail there with `unknown
  command 'compiler'`. `runtime.py` runs `<tools switch>/bin/opam-compiler` with
  the runtime root's `OPAMROOT`; opam-compiler shells out to `opam`, which
  inherits it. Both launch scripts check the binary exists.
- **`PerfAndOllyAttach` PID discovery.** The benchmark runs behind a
  `python3 -c` wrapper that blocks on a pipe so perf can attach pre-`exec`;
  olly then needs the *right* `.events` file. Wrapper scripts that run OCaml
  helpers in `$(...)` subshells leave decoy
  `.events` files, so discovery prefers the wrapper's own PID and otherwise
  filters on alive + `/proc/<pid>/exe` not in a build-tool blocklist, with a 10 s
  deadline. If olly silently doesn't attach, that deadline or the blocklist is
  where to look.
- **`minheap` output:** `o` = ran/passed (heap big enough → search **lower**),
  `x` = OOM (too small → higher), `t` = timeout (too small), `.` = crash/retry.
  It only runs for runtimes with a `get_heapsize_modifier` (**`OCamlMMTk`**, via
  `MMTK_HEAP_SIZE_MB`); plain `OCaml`/`NativeExecutable` raise
  `NotImplementedError` / are skipped. The live log interleaves the harmless
  `already exists; skipping build` WARNING, so each `o`/`x` prints at the *start
  of the next line* — read the RESULT yaml, not the live log.
- **Reading `minheap` numbers under MMTk.** Off-heap memory (Bigarray, GMP, other
  custom blocks) does not count against `MMTK_HEAP_SIZE_MB` and is not GC-paced,
  so off-heap-heavy benches (`owl_gc`, `zarith_pi`) bottom out at the search floor
  while their real RSS keeps growing with the budget: their "minimum heap" is an
  artefact, not a measurement. `alt_ergo_{fill,yyll,unsat_smt2}` crash with
  SIGSEGV (moving GC vs. C-held custom blocks) and `pplacer_testsuite` with
  SIGABRT (channel finaliser during GC); both are excluded from the shipped MMTk
  configs rather than being live failures.
- **MMTk runtime (`type: OCamlMMTk`)** is a drop-in. Default repo is
  `fplaunchpad/ocaml-mmtk` (`OCamlMMTk.DEFAULT_REPO`, moved there from
  `udesou/ocaml-mmtk` on 2026-09-23), so `mmtk_macro.yml` no longer overrides
  `repo:`. Three mechanisms make the stock scripts work:
  1. `get_command_prefix()` prepends `setarch <arch> -R` to every build/run
     command (MMTk's fixed-address metadata mmap flakes under ASLR).
  2. `get_build_env_overrides()` sets a build-time `MMTK_HEAP_SIZE_MB` (16384,
     `setdefault` semantics) and `LIBRARY_PATH=<switch>/lib/ocaml` — MMTk emits
     a bare `-lmmtk_ocaml` into `ocamlc -config`'s c_libraries, so third-party
     dune-configurator probes (lwt pthread, ctypes machdep, owl cblas) fail to
     link and mis-detect features without it. Proper fix belongs upstream.
  3. `_build_root` sets its root's `wrap-build-commands` /
     `wrap-install-commands` to `["setarch" "<arch>" "-R"]`: bubblewrap blocks
     cargo's network *and* resets the no-randomize personality, so the bit must
     be re-applied on the build command itself. The root is MMTk's alone, so the
     setting stays (it used to be swapped in and out of the user's root).
  `MMTK_PLAN`/`MMTK_THREADS` are run-time `EnvVar` modifiers (`plan-…`,
  `threads-…` in `macro_base.yml`), mapped to the `gc_plan` / `gc_threads`
  dimensions.
- **Relocatable compilers / satellite switches** exist
  (`OCamlMacroBenchmarkSuite`, dra27 relocatable overlay added to every
  `_ensure_switch`) but the *active* macro path is the `~/macro-benches`
  monorepo via plain `OCamlBenchmarkSuite` — no satellite switches.
- **olly has no `--version`**: the contract's `tool_versions.olly` is the commit
  it was built from (`olly.version()`), or `git describe` of the `OLLY_DIR`
  tree or of the checkout an `OLLY_BIN` lives in.

## Known-broken / inconsistent files (fix or avoid)

Verified 2026-07-30 by loading every shipped config through
`Configuration.from_file` + `validate()` + `validate_tags()`. Re-run that sweep
after touching `config.py` or any base config; it is the cheapest way to catch a
config-layering regression.

| File | Problem |
|---|---|
| `examples/upstream/{minheap,runbms}_example.yml` | Upstream's own JVM examples, isolated under `upstream/` and **not ours to fix**. Both fail `validate()`: `base/upstream/jvms.yml` declares `temurin-8/11/17`, each example runs one runtime of its own, and dead declarations are an error in this fork, which upstream predates. `minheap_example.yml` also names `adoptopenjdk-11`, dropped upstream in 2022 (#83) and never propagated. Their `$RUNNING_NG_PACKAGE_DATA/...` includes are **not** a problem: `__main__.main()` sets that variable before any subcommand runs. It is unset only for a harness that imports `Configuration` directly, which is why a bare `Configuration.from_file` cannot load them. |
| `src/running/command/genadvice.py` | Not in `__main__.MODULES`; unreachable. Either register it or delete it. |
| `experiments/mmtk_minheap.yml`, `mmtk_minheap_result.yml` | Referenced by older docs, but they exist only on the unmerged `mmtk-minheap` branch. `experiments/mmtk_minheap_findings.md` (the write-up) is here. |

**`validate()` is stricter than the configs it inherited.** "Runtime declared but
not referenced by any `configs:` entry" is an *error*, which rules out the
commented-menu style (declare several compilers, run one) that upstream's
`runbms_example.yml` was written in.
`resolve_class` already drops unreferenced runtimes, so nothing breaks if one is
left declared — the check is hygiene, not correctness. If that ergonomics cost
starts to bite, downgrading this one case to a warning (keeping
referenced-but-undeclared and compared-but-no-data as errors) is the fix; it was
left alone here deliberately rather than folded into a docs change.

## Per-session workflow

1. Read `README.md` (overview), `docs/ocaml/` (how a config is put together,
   how to add a benchmark/experiment), this file (internals + gotchas), and
   `~/.claude` memory for current project state.
2. An experiment config `includes:` a base; declare only experiment-specific
   bits, and change base scalars through `overrides:`.
3. Validate cheaply before a long run: `-d` (dry run) expands the whole config
   grid; `-i 1` plus a narrowed `overrides.benchmarks` gives an end-to-end check.
4. Don't commit run logs. Commit only when asked. No `Co-Authored-By: Claude`.
