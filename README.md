# Fallout.jl

[![CI](https://github.com/ParadaCarleton/Fallout.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/ParadaCarleton/Fallout.jl/actions/workflows/CI.yml)
[![Docs](https://img.shields.io/badge/docs-stable-blue.svg)](https://paradacarleton.github.io/Fallout.jl/stable)

Test impact analysis (regression test selection) for Julia packages: after an edit, run
only the testsets the edit can affect. The selector never loads the package under test,
so it runs from any environment (`julia >= 1.12`).

For long tests, units cache the expensive parts of a testset and reuse them while the
code they ran is unchanged:

```julia
const CACHE = unit_cache()   # under --code-coverage=@. or Pkg.test(coverage = true)
replicates = [unit(simulate_replicate, CACHE, (; seed)) for seed in 1:200]
```

See [docs/src/units.md](docs/src/units.md) for how to write tests that use them.

It expects a test entry file (default `test/runtests.jl`) that holds top-level `@testset`s
with literal names, and a runner script (default `test/runtests.jl`) that runs the testsets
whose name matches a regex given as its first argument, as ReTest does.

Alternatively, with `--suites DIR`, every file under `DIR` whose name matches
`--suite-pattern` (default `^test_.*\.jl$`) is one testset, named by its path from `DIR`
(`systems/test_loop.jl`). The runner then gets the selected paths as its arguments, one
each, and a change to the runner selects every suite. A suite owns the files it includes:
a code change in one selects the suite, and a testset in one is part of the suite.

A suite of `@testitem`s (TestItems, ReTestItems) works too: pass its directory as `--tests`.

- Every `@testitem` in a `.jl` file of the directory is a testset, known by its name.
- Each function of a shared setup (`@testsetup module`, `@testmodule`, `@testsnippet`) is a test
  helper. A change to one selects the test items that use it.
- The setup's other code runs for every test item that names the setup, so a change to it
  selects them all.
- The runner gets one regex that matches the bare names of the selected items, as
  `ReTestItems.runtests(; name)` takes it. A change to the runner selects every test item.
- The directory may not overlap a source directory, and a static build needs an entry file.

## Usage

Install it into an environment of its own, so it never touches the package under test:

```
julia --project=tia -e 'using Pkg; Pkg.add(url = "https://github.com/ParadaCarleton/Fallout.jl")'
```

Then run a command from the root of the package whose tests you want to select:

```
julia --startup-file=no --project=tia -e 'using Fallout; main(ARGS)' COMMAND [options]
```

From a clone, `julia --startup-file=no bin/fallout.jl COMMAND [options]` does the same.
A typical session maps the suite once from a committed tree, then selects for each change:

```
fallout build --source src --jobs 8        # writes test-impact-map.toml
fallout select                             # testsets the change since the map can affect
fallout run                                # select, then run them
```

(`fallout` standing for either command line above.)

| Command | What it does |
| --- | --- |
| `build` | Runs every top-level testset in its own Julia process under `--code-coverage` and writes the map |
| `merge` | Joins the maps of a sharded build |
| `select` | Prints the testsets a change can affect, each with the rule that chose it, and a regex for the runner |
| `run` | `select`, then runs the selected testsets through the runner |

Options (`--root` defaults to the current directory, `--map` to `ROOT/test-impact-map.toml`):

| Option | Commands | Meaning |
| --- | --- | --- |
| `--tests PATH` | build | Test entry file, searched for testsets and followed through literal `include`s; or a directory, whose `.jl` files are all searched |
| `--suites DIR` | build | Treat each matching file under `DIR` as one testset, run by its path (see above) |
| `--suite-pattern REGEX` | build | File names that are suites under `--suites` (default `^test_.*\.jl$`) |
| `--source DIR` | build | Source directory to cover; repeatable (default `src`) |
| `--runner FILE` | build, run | Runner script (default `test/runtests.jl`) |
| `--project DIR` | build | Julia project the runner runs in, relative to `--root` (default `.`); recorded in the map, so `run` uses it too |
| `--jobs N` | build | Testsets run at once |
| `--timeout SECONDS` | build | Per-testset limit; on timeout the process gets SIGINT, so it still writes its coverage, and SIGKILL if it still runs after another `SECONDS` (at most 120) |
| `--only SUBSTRING` | build | Map only matching testsets, for a smoke run |
| `--shard K/N` | build | Map shard K of N |
| `--commit REV` | build | Commit recorded in the map (default `git rev-parse HEAD`); `build` stops if a `.jl` file, environment file or test file differs from it |
| `--env NAME=VALUE` | build | Environment variable for each testset process; repeatable |
| `--in MAP` | merge | A shard map, relative to `--root` like `--map`; repeatable |
| `--base REV`, `--to REV` | select, run | Compare `--base` (default the map's commit) with `--to` (default the working tree, untracked files included) |

## Build the map

Every top-level testset runs in its own process under `--code-coverage=@<source dir>`.
The map records the tree's commit, every source file's function list, and which functions
each testset executed. A runner that starts distributed workers would start them
without the coverage flags: use `--env` to keep each testset in the coverage-flagged process
(for ReTest-style runners, a variable the runner reads).

A build can be split into shards, dealt round-robin by source length and run from one tree
so they share a commit, then joined:

```
for k in 1 2 3 4; do
  fallout.jl build --source src --jobs 8 --shard $k/4 --map shard-$k-map.toml
done
fallout.jl merge --map map.toml --in shard-1-map.toml --in shard-2-map.toml ...
```

- In each shard the smallest testset runs alone first, so the coverage-flagged
  precompile is built once. The rest then run `--jobs` at a time, longest first.
- `merge` refuses shards from different commits or files, and a testset mapped twice.
- A testset's status is `ok`, `failed`, `timeout` or `no-coverage`. Only `ok` coverage is
  trusted in full; `select` selects every other status after a Julia source edit.

## Static maps

Use `fallout build --static` to infer testset reach without running each testset. Fallout
compiles top-level testset bodies as functions, follows optimized IR calls, and writes the
same map format used by `select`. The build runs in the package project in a child process.
The current tree must match `--commit` in Julia, environment, and test files.

```
fallout build --static [--unresolved approximate|follow-known|drop] [--cache DIR|none]
    [--workers N] [--setup-file FILE] [--test-module NAME]
    [--extra-testset-macro NAME[=PREFIX]]... [--progress-interval SECONDS]
```

`approximate` is the default. It follows known callees and maps every source function for a
testset with an unknown callee. `follow-known` drops unknown callees; `drop` drops all dynamic
sites. The build prints completed testsets and elapsed time every ten seconds by default,
including work done in child processes.

The default loader reads test definitions without executing `@testset` bodies. Use
`--setup-file test/static_setup.jl --test-module PackageTests` when a suite has its own
loader. Use `--extra-testset-macro 'custom_testset=custom: '` to name an additional
macro's testsets with a prefix matching the runner. The cache defaults to
`.scratch/static-map-cache` under the root and holds serialized Salsa query storage.
Its key includes Julia, the Manifest, Fallout's walker, and source definition identities.
Salsa re-infers frames whose source changes and retains a testset reach result when the
frame's reached methods and callees stay the same.

`select` and `run` build an absent map statically, at `HEAD`. A static map stays at its commit
when `HEAD` moves, as a coverage map does, so `select` still diffs from that commit and sees the
commits since. A static map built by another walker or Julia is rebuilt at its own commit with its
recorded options. Both builds run in a temporary checkout of the commit, so uncommitted edits
neither block them nor reach the map; an untracked Manifest is copied in.

## Maps from compiled code

A process that has just run the suite holds the compiled code of every testset, with the
edges that Julia keeps to invalidate it. `CompiledMap.build` walks those edges and writes the
same map, so a suite that runs in one warm process needs no coverage run:

```julia
Fallout.CompiledMap.build(root, "test-impact-map.toml", bodies;
    package = MyPackage, setups, milliseconds, world, tests = "test", sources = ["src"],
    runner = "test/runtests.jl", project = "test", commit)
```

`bodies` holds the function without arguments that ran each testset, by name, and `milliseconds`
its time. `setups` are the modules of the shared test setups, and `world` is
`Base.get_world_counter()` as the run started. Leave out a testset that failed: `select` then picks it after every Julia edit.

- A call that Julia looks up as it runs leaves no edge. The walk follows each function in a
  compiled signature, and each function that a reached source names.
- It enters a method through its callable's type only once the code reached so far names every
  function type in the method's signature.
- Code at the top level of a file runs as its module loads. A source that names a constant
  reaches the functions named where the constant is assigned or filled
  (`HANDLERS[:default] = handler`). A testset that names a shared setup reaches those named in
  the setup's own code, and those that the scripts which it includes call as they load.
- Every testset reaches what the package and its extensions run as they load: the `__init__`
  functions, and the functions that a top-level statement calls (`register_defaults!()`), also
  inside a macro such as `@static`. Precompile workloads do not count. An assignment counts here
  for the calls whose results it discards and for calls of a function named `f!`.
- A function that no reached source names, for instance one read from a file, can be missed. Run
  the whole suite at intervals, and compare its failures with the selection.
- With Revise, build the map after the run and before the next edit.

## Select

`select` diffs the map's commit against the working tree (untracked files included) or
`--to REV`. The map's coverage describes the code at its commit, so a diff from any other
commit can miss a testset: a call added on the trunk after the map was built is invisible
to a diff from the branch's merge-base. `--base REV` replaces the map's commit; use it only
when REV holds the same code. In a jj workspace that is not colocated, pass
`--to <commit of @>`. Each selected testset is printed with the rule that chose it, followed
by a regex for the runner.

| Change | Selected |
| --- | --- |
| `Project.toml` / `Manifest*.toml` (root or a source dir) | the full suite |
| a function's body | testsets that executed a line of it |
| an `__init__` function, also in a block (`@static if`) | the full suite: it runs when the package loads |
| a function's signature, or a method added or removed | testsets that executed any method of that name |
| a struct, abstract/primitive type, const, global, macro, `@enum`, rule macro… | testsets that executed a function mentioning one of its names, or a method that a macro or a statement of that name wrote, or whose own code mentions it. Names spread through definitions that mention them (`const V = Vector{S}`). |
| a `using` or `import` | as above, for each name it no longer imports. A name it starts importing selects nothing by itself: code that starts using it is a change of its own. |
| a testset | that testset |
| a test helper, test constant or shared test setup | testsets that mention it, transitively |
| any other file (a fixture, a data file, a script) | testsets whose code or helpers name the file, or that executed a function that names it; the full suite when the sources include the file. A script that names a changed file counts as changed too. A compiled map follows the functions of the scripts that a shared setup includes: if only bodies of functions change in them, the setup's other users stay out. |
| a file beside the tests other than a `.jl` file | as above, and static-analysis testsets. Code names a data file also by a folder that it can read whole (`joinpath(@__DIR__, "fixtures")`). The full suite when no code names the file. |
| any `.jl` file | static-analysis testsets: JET, Aqua, `readdir`/`walkdir`/`pkgdir` scans and `names(mod; all = true)` introspection, and testsets using their helpers. An `include(joinpath(pkgdir(P), "scripts", "a.jl"))` of one named file is no scan. A test name counts as such a helper only if every definition of it reads or analyzes code or uses such a helper, and it is not one of Base's names: a struct whose constructor method reports through a scanning helper does not make every testset that builds the struct a static-analysis testset. |

- Blank lines, comments and docstrings are ignored. A change counts if the code tokens
  change, or if the items around it parse differently: a blank that changes the code
  (`[1 -x]` against `[1 - x]`, `return\nx` against `return x`) counts.
- An operator method (`Base.:(==)(a::S, b::S)`) is known by its operator, `==`.
- A changed function that no testset executed is printed as `UNCOVERED`. So is a new
  function that no testset runs or names.
- A file that does not parse stops the selector with the parser's message.
- The map lacks the functions added, renamed or re-signed since it was built; `select`
  prints how many of the changed functions that is (`map lacks 2 of 9 changed functions`)
  and lists them. Those are selected by name only (see "What a map knows"). As the map
  ages, the diff from its commit grows and selects more. The count says when to rebuild.

## One edit at a time (mutation testing)

A mutation tester makes thousands of small edits and wants each one's testsets. `select`
diffs git trees and parses every file on each call; `EditSelector` parses the working tree
once and then selects for one in-memory edit of a source file at a time:

```julia
using Fallout
selector = Fallout.EditSelector(root; map = "test-impact-map.toml")   # builds an absent map, as `select` does
selection = Fallout.select_edit(selector, "src/P.jl", edited_text)     # as if src/P.jl held edited_text
names = Fallout.testset_names(selection)                               # sorted testset names
arguments = Fallout.runner_arguments(selector.map.layout, names)
```

A map describes its commit, so a long session of edits drifts away from it. To keep it
current, record the working tree as a commit (through a throwaway index, so no ref or index
changes) and refresh the map to it before selecting:

```julia
ran = Fallout.refresh_map(root, snapshot; map = "test-impact-map.toml")
```

A coverage map re-runs, under coverage, only the testsets the change since its commit reaches
(`Fallout.affected_testsets`) and the testsets it lacks, and keeps the rest. A change to the
environment files, tracked or ignored, re-runs every testset. A static map is rebuilt at the
snapshot, and its cache re-infers only what changed; one another walker, Julia or Fallout built
is rebuilt even when no code changed. Nothing runs when nothing changed. Gremlins refreshes the
map this way before every run.

`select_edit` is the selection `select` makes from the map's commit to the working tree with the
edit applied: git diffs the texts with the same flags, and the same item delta, context builder
and rules follow. So with a map that is behind the working tree, every edit's selection also
holds what the working tree already changes; refresh the map to keep selections narrow. A map
whose commit git no longer has raises an error. [Gremlins.jl](https://github.com/ParadaCarleton/Gremlins.jl) uses it to run each
mutant against only the testsets that can detect it. The public names (`public`, not
exported) are `EditSelector`, `select_edit`, `select_testsets`, `testset_names`,
`affected_testsets`, `refresh_map`, `read_map`, `runner_arguments`, `retest_pattern`,
`Selection` and `CoverageMap`.

## What a map knows

Coverage is keyed by definition, not by line. The map lists each source file's functions
by signature header (the signature with its whitespace removed: `g(x::Int)`,
`(s::S)(y)`), in file order, and a testset's entry names the functions it executed by
position in that list (`functions = { "src/P.jl" = "1-3,9" }`). A function counts as
executed when any line from its signature to its `end` ran. Edits elsewhere in a file
move line numbers but not headers, so a map stays valid while the code around it changes.

- Methods sharing a name are told apart by their headers. If two definitions in one file
  have the same header (for instance under `@static if`), their coverage is joined.
- A function that moves to another file is still found, when that header is defined in
  exactly one other file of the map.
- A renamed or re-signed function has a new header, so the map lacks it. It is selected
  like a new function: by the testsets that executed another method of its name and the
  testsets that mention the name, and printed as `UNCOVERED` when neither exists.
- Only a rebuild refreshes coverage for new, renamed and rewritten code.

## Blind spots

- Coverage comes from one run. A branch taken only on some seeds or thread schedules
  is missed by the testsets that did not take it that time.
- Coverage counts lines, not specializations. A `@generated` body, or code run only at
  compile time, is covered when it is generated. Code inlined into a dependency's
  precompiled image is not covered at all.
- From Julia 1.14, evaluating a definition counts its line as executed. A runner that
  `include`s the package's files, instead of loading the package with `using`, marks every
  function it defines as executed by every testset.
- Names are matched as identifiers, with no scope. A local variable that shares a
  changed global's name selects too much. A name written as `:TOL`, `var"TOL"` or
  `Symbol("TOL")` counts as a mention; a name built at run time (`Symbol(prefix, "TOL")`,
  a loop over `names(M)`) selects too little.
- Testsets are run by name. A testset with an interpolated name, or one inside a
  loop, cannot be mapped: `build` stops on the first and warns on the second.
- Code outside the mapped source directories (`scripts/`, `benchmarks/`) is not covered, except
  that `CompiledMap.build` also covers the scripts and test helpers that its run loaded. A
  change there selects by the file's name alone: a path built at run time selects too little.
- A file's name in a comment counts as a use of the file.
- A static-analysis testset cannot say which files it reads, so any `.jl` change
  selects all of them, a test-only edit included (JET then runs for a test edit).

## Tests

From the package's directory:

```
julia --startup-file=no --project=. -e 'using Pkg; Pkg.test()'
```
