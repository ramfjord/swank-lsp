# Plan: vendor-rename — drop-in CL package isolation for shippable libraries

**Status: ABANDONED (2026-07-18). Not deferred — dropped. Do not build this
without new evidence; see "Why this was dropped" below.**

The design below is kept for two salvageable ideas (the eclector
source-position rewriting approach, and the two-assertion fixture design:
golden-text plus behavioral-load). Everything else is superseded.

## Why this was dropped

**The motivating bug was misdiagnosed.** The plan's own statement of the
collision is that two projects both depending on `hu.dwim.walker` collide
"when their qlot envs cache the same source *at different paths*." That is a
two-qlot-trees-in-one-image problem, not a shared-package-name problem. A
consumer who qlot-installs swank-lsp normally gets one qlot tree, one
`hu.dwim.walker`, and no collision — there is nothing for renaming to fix.
The collision we actually hit was an artifact of how swank-lsp was being
loaded into home-media-server's dev image, and it was fixed by a qlfile
entry. The tool would have been a heavyweight fix for a problem caused by
the deployment method rather than by the dependency graph.

**"Vendor everything reachable" is unsound for our actual dep set.** The plan
asserts duplicating all transitives costs "tens of KB, sub-second compile."
That holds for `alexandria`. It does not hold for `cffi`, which `sqlite`
pulls in. Two renamed copies of cffi in one image means two foreign-type
registries, two callback tables, and two independent `load-foreign-library`
paths onto the same `libsqlite3`. Foreign state is process-global; renaming
Lisp packages does not duplicate it. The dep most worth isolating is the one
where isolation is least achievable, and the plan never mentions it.

**The core dep can never be vendored anyway.** `swank` must stay shared with
the host — that is the whole point of the project. So the artifact would be
"isolated from the host except for the single most important dep," which
undercuts the "zero shared deps = zero collision class" argument used to
justify the maximalist tree walk.

**Cost wildly exceeded the demonstrated need.** ~2000+ LoC across 9 modules,
an eclector client-protocol specialization, a 6-phase pipeline, 12 fixtures,
a second repo, a submodule release workflow, and an `.asd` rename breaking
every existing checkout — plus a conceded inability to handle dynamic package
designators, meaning output needs manual verification regardless. Against
that: the one dep that genuinely needed renaming (`jsonrpc` →
`jsonrpc-ramfjord`, since cxxxr/jsonrpc#44 is not expected to merge) was
renamed **by hand in an afternoon, in about 60 lines of mechanical edits**.
That is the real cost of the manual path, measured rather than estimated.

**Reconsider only if** a third party reports an actual dependency conflict
installing swank-lsp. That would be evidence the collision class is real for
consumers and not just for our dev image — and one such report identifies
*which* dep to hand-rename, which is a day of work, not a tool.

**If consumer-image pollution becomes the recurring problem**, the structural
answer is not vendoring: it is running swank-lsp as a separate process
speaking the swank protocol over a socket to the user's image, the way SLIME
does. Zero deps enter the consumer. That is a real rearchitecture with real
losses (latency, no direct in-image access), but it dissolves the problem
this plan only papered over.

---

*Original plan text follows, unedited.*

## Why this exists

CL has no per-project module isolation (Bundler / Cargo / npm-style). Two
projects sharing one image both `:depends-on ("hu.dwim.walker")` will collide
when their qlot envs cache the same source at different paths and ASDF tries
to compile both copies. We hit this trying to load swank-lsp into
home-media-server's dev image — see the long debug session that ended in a
load-order workaround in `script/dev-image.lisp`. The workaround is fragile
and project-specific.

The general fix the ecosystem doesn't have: **vendor a library's transitive
deps with renamed packages, so the library is drop-in importable into any
host project without conflict possibility.** Like Java's JAR shading, like
some Python apps' vendored renames. This plan ships that as a tool
(`vendor-rename`) and uses it on swank-lsp as the first consumer.

The motivating non-swank-lsp case: any CL library author who wants their
project to be installable alongside arbitrary other libraries gains a path
to publish without paranoid-minimal-deps as the only safe strategy. The
ecosystem norm of "single-file libraries to avoid conflicts" is a coping
mechanism for the missing tooling, not a virtue. This tool is a contribution
toward unblocking that.

## What this is not

- Not a constraint-solving package manager. CL libraries don't have version
  constraints in their .asd files; there's nothing to solve over. Building
  a real solver requires ecosystem-wide adoption of versioned constraints,
  which is years of coordination work. Out of scope.
- Not a replacement for qlot. Sits alongside qlot. qlot installs upstream
  source; vendor-rename produces renamed copies of selected systems for a
  consumer.
- Not aiming for 100% correctness on dynamic package access. Reflection
  patterns (`(find-package (concatenate ...))`) can't be statically rewritten
  without a Lisp evaluator. Documented as a known hole, surfaced via
  diagnostics, addressable case-by-case via manual config.

## Architecture: two repos

The dev experience and the published artifact have conflicting needs. Solve
by splitting into two repos:

**Dev repo (`swank-lsp`)** — what you edit:
- Real swank-lsp source under `src/`.
- ASDF system declared as `swank-lsp-dev` (not `swank-lsp`). This is a
  hard fence: `(ql:quickload :swank-lsp)` against this repo errors with
  "system not found." Consumers cannot accidentally import from the dev
  repo.
- `:depends-on` lists upstream names (`hu.dwim.walker`, etc.) — you load
  this repo against real upstream deps, M-. lands on real source, dev
  experience matches any other CL project.
- Contains `tools/vendor-rename/` (the tool) and `vendor-rename.lisp`
  (the consumer-side config).
- Contains `published/` as a git submodule pointing at the vendored repo.

**Published repo (`swank-lsp-vendored`)** — what consumers import:
- Fully generated. Has its own git history but no human edits.
- ASDF system declared as `swank-lsp` (the real name). Consumers
  `(ql:quickload :swank-lsp)` against this repo.
- Renamed transitive deps under `vendor/`, swank-lsp's own source rewritten
  under `src/`, generated `swank-lsp.asd` with prefixed `:depends-on`.
- README points back at the dev repo. CONTRIBUTING.md says "report bugs
  upstream at <dev repo URL>."

**Release workflow is manual** (no CI for the foreseeable future):

```
$ make publish              ; runs vendor-rename, writes everything into published/
$ cd published
$ git add -A && git commit -m "release 0.x.y" && git push
$ cd ..
$ git add published && git commit -m "bump published pointer to 0.x.y" && git push
```

Two commits, two pushes, both deliberate. Releases happen on major versions,
not every merge. The submodule-pointer commit in the dev repo is the audit
trail of when each release went out.

## Vendoring shape: tree, not graph

Each direct dep of swank-lsp gets its own **fully self-contained subtree**
of all its transitives. If `cl-scope-resolver` and `jsonrpc` both transitively
depend on `hu.dwim.walker`, the published repo contains two renamed copies:

```
published/vendor/
├── cl-scope-resolver/                  ; renamed copy of cl-scope-resolver
│   └── (its own transitives, nested)
│       └── hu.dwim.walker/             ; cl-scope-resolver's walker
├── jsonrpc/                            ; renamed copy of jsonrpc
│   └── hu.dwim.walker/                 ; jsonrpc's walker (separate copy)
└── hu.dwim.walker/                     ; only if swank-lsp uses walker directly
```

Renamed package names mirror the path: `swank-lsp/cl-scope-resolver/hu.dwim.walker`
for the walker nested under cl-scope-resolver, `swank-lsp/jsonrpc/hu.dwim.walker`
for jsonrpc's, and `swank-lsp/hu.dwim.walker` only if swank-lsp imports walker
directly at its top level.

**Cost:** a few MB of duplicate compiled FASLs per duplicated transitive.
Image-based dev pays it once per session. Cheap.

**Benefit:** vendor-rename's algorithm walks one root at a time and never
needs to merge subtrees. Each subtree's internal `:depends-on` only refers
to systems within its own subtree. Upstream graph changes can't cascade
across siblings.

**One thing to watch:** when a direct dep's public API returns objects
whose class lives in a transitive (e.g., cl-scope-resolver returning a
walker AST node), the consumer can't pass those objects through its own
copy of the transitive — classes from different vendored subtrees are
incompatible. v1 doesn't try to detect this; if it bites, the fix is
translation logic at the API boundary, written by hand. Most CL library
APIs return values defined in the direct dep itself, so this is a corner
case rather than a design driver.

## What gets rewritten

Three things get rewritten by the same rename map, in one rewrite pass over
the union of inputs:

1. **Transitive deps under `vendor/`** — upstream third-party source, copied
   from qlot's materialized tree, with packages renamed to nested-prefixed
   names.
2. **swank-lsp's own `src/`** — your code, rewritten so references like
   `hu.dwim.walker:foo` become `swank-lsp/hu.dwim.walker:foo` (or wherever
   it nests). Output goes to `published/src/`.
3. **The published `.asd`** — generated from `swank-lsp-dev.asd`:
   - System name: `swank-lsp` (not `swank-lsp-dev`).
   - `:depends-on`: rewritten with prefixed names.
   - Metadata (description, author, license, version): copied verbatim.
   - `:components`: copied, since the rewritten source files live at the
     same relative paths under `published/src/`.

The recursion is in **building the rename map** (walking each direct dep's
`:depends-on` graph down to leaves), not in the rewriter itself. The rewriter
applies the map flatly to each file.

## CLI / config

Config file at the dev repo root (`vendor-rename.lisp`):

```lisp
(:prefix "swank-lsp"
 :systems ("hu.dwim.walker" "cl-scope-resolver" "jsonrpc")
 :source-asd "swank-lsp-dev.asd"
 :output "published/")
```

- `:systems` — direct deps to vendor. Each gets its own subtree.
- `:source-asd` — the dev .asd to derive published .asd metadata from.
- `:output` — relative path to the submodule where output goes.

**The tree walk vendors everything reachable from `:systems`.** The whole
pitch is "zero shared deps with the host = zero collision class"; anything
left un-vendored re-opens the collision class for that system. Cost of
duplicating widely-used libs (alexandria et al.) is negligible (~tens of
KB of source per copy, sub-second compile).

The hard floor of the walk is `asdf` and `uiop`. ASDF *is* the loader; you
can't load a renamed ASDF inside the ASDF doing the loading. UIOP ships
with ASDF. These are baked into the tool. The rewriter also leaves
implementation-package references (`sb-*`, `ccl-*`, `cl-user`, etc.)
untouched in symbol positions; those aren't ASDF systems and won't appear
in dep walks anyway.

CLI:

```
vendor-rename publish [--config ./vendor-rename.lisp]   # full regen into output dir
vendor-rename test                                       # run fixture suite
vendor-rename diagnose                                   # print rename map + suspicious-string list
```

Flags:
- `--config <path>`: override default config location.
- `--dry-run`: print intended writes, do nothing.
- `--strict-strings`: fail on suspicious dynamic-pkg-name strings (warn by default).

## Internal algorithm

**Phase 1 — gather (recursive).** For each system in `:systems`, walk
`:depends-on` from qlot's materialized source. Recurse to leaves, stopping
only at the hard-floor exclusions `asdf` and `uiop`. Build a tree-shaped
rename map:

```
hu.dwim.walker  (under cl-scope-resolver)  → swank-lsp/cl-scope-resolver/hu.dwim.walker
hu.dwim.walker  (under jsonrpc)            → swank-lsp/jsonrpc/hu.dwim.walker
cl-scope-resolver                          → swank-lsp/cl-scope-resolver
jsonrpc                                    → swank-lsp/jsonrpc
```

A single upstream system can appear multiple times in the map under different
paths; each occurrence renames to a different prefixed name.

**Phase 2 — rewrite (flat).** Single pass over the union of:
- Every file in every gathered upstream source tree.
- Every file in the dev repo's `src/`.

For each file, read its forms with eclector configured to track source
positions for every form and atom. The reader has already resolved each
symbol's home-package, which gives us reliable identification — no regex
guessing about what's a symbol vs. what's inside a string or comment.

Walk the form tree. For each item, decide whether and how to rewrite:

1. Symbol with home-package in the rename map → record (old-position,
   new-text) for a surgical replacement of just that token.
2. Uninterned symbol (`#:foo`) whose print-name matches an old package
   name → same.
3. `(defpackage NAME …)`: NAME plus `:use` items and `:nicknames` need
   rewriting; the surrounding form structure is preserved.
4. `(in-package NAME)`: rewrite NAME.
5. `(asdf:defsystem NAME …)`: rewrite NAME plus each `:depends-on` item.
6. String literal that exactly matches a package name in the rename map →
   rewrite (`(find-package "FOO")` works). Strings that *look like*
   package designators but aren't exact matches → warn.

After the walk, apply all recorded edits to the original source text at
their recorded positions. Output to the corresponding path under
`published/`.

Every byte we don't touch survives byte-identical, which keeps golden
diffs reviewable. Reader-macro and `#.` (read-time eval) bodies are a
known risk during the read; eclector is configured to disable read-time
eval to minimize damage. The
file's path within its source tree determines its path in the output: a
file at `qlot-source/cl-scope-resolver/src/foo.lisp` maps to
`published/vendor/cl-scope-resolver/src/foo.lisp` (with renames applied);
a file at `src/server.lisp` maps to `published/src/server.lisp`.

**Phase 3 — generate published .asd.** Read `swank-lsp-dev.asd`. Emit
`published/swank-lsp.asd` with:
- System name `swank-lsp`.
- `:depends-on` items rewritten via the rename map.
- All other metadata copied verbatim.
- `:components` copied (file paths match because `published/src/` mirrors
  `src/`).
- An ASDF subsystem declaration per vendored direct-dep subtree (so
  `published/vendor/cl-scope-resolver/swank-lsp-cl-scope-resolver.asd` is
  emitted with the prefixed name and prefixed deps).

**Phase 4 — generate README + CONTRIBUTING in `published/`.** Boilerplate
pointing back at the dev repo URL, plus a per-subdir README under each
`vendor/<system>/` noting the upstream URL, git rev, and license.

**Phase 5 — manifest.** Write `published/vendor-rename.manifest` capturing
the full rename map, source git revisions, timestamp. Used to detect drift
on re-runs (warn when upstream has changed since last vendor) and to give
consumers visibility into what was vendored.

**Phase 6 — verify.** Load `published/swank-lsp.asd` into a fresh image and
run a smoke test. Surface load errors with file/line. The verify pass catches
"rewrote A but missed reference B" — purely textual checks would let those
through.

### Why eclector with source-position tracking

Pure regex over text can't tell a symbol token from text inside a string
literal or comment, and can't resolve qualified names (`walker:foo`) against
the actual package the reader would intern them in. Pure walker-style (read
forms, walk, re-print) gives perfect symbol identification but destroys
formatting — comments, whitespace, custom indentation all lost in the
round-trip, making golden diffs unreviewable.

Eclector splits the difference: it's a portable CL reader that, via its
client protocol, records source positions for every form and atom. We get
the reader's full semantic resolution (each symbol's home-package is known,
each string literal identified as a string) *and* the ability to do surgical
text edits at recorded positions, leaving every unchanged byte exactly as
the upstream wrote it.

Eclector also lets us disable read-time evaluation (`#.`) and configure
reader-macro handling, which keeps the read pass from side-effecting on
hostile source.

## Test approach: tiny fixtures with golden output

Each fixture is a minimal CL package focused on one rewrite case.

```
tests/fixtures/
├── 01-defpackage-rename/
│   ├── README.md             ; one-line description for failure messages
│   ├── config.lisp           ; (:prefix "pfx" :systems ("foo") :smoke-test 'foo:hello)
│   ├── input/
│   │   ├── foo.asd
│   │   └── foo/package.lisp
│   └── golden/
│       ├── pfx-foo.asd
│       └── pfx-foo/package.lisp
├── 02-in-package-and-qualified-syms/
├── 03-defpackage-use-clause/
├── 04-defpackage-nicknames/
├── 05-find-package-string-literal/
├── 06-asd-depends-on-rewrite/
├── 07-cross-file-symbol-references/
├── 08-reader-conditional-sbcl/
├── 09-package-with-shadow-clause/
├── 10-nested-string-literals/
├── 11-tree-shaped-rename-shared-transitive/  ; A and B both use C → two renamed Cs
└── 99-real-mini-walker/         ; multi-file, mimics walker shape
```

**Two assertions per fixture**:

1. **Textual**: rewriter on `input/` must produce byte-identical `golden/`.
   Catches accidental output drift; reviewable as a diff in PRs.
2. **Behavioral**: load the `golden/` tree as a fresh ASDF system; call
   the `:smoke-test` function specified in the fixture's config; expect
   it to return T or signal on failure. Catches "I rewrote A but forgot
   to update reference B" — the gold-output diff matched but the
   renamed system doesn't actually load/work.

Adding a case: drop a directory, write input + intended golden + smoke
test, commit. Run all fixtures: should be sub-second.

## What it can't catch (documented holes)

1. **Dynamically constructed package designators**:
   `(find-package (concatenate 'string "HU.DWIM." "WALKER"))`. Detect
   `find-package` / `intern` calls with non-literal args inside renamed
   systems and emit a warning at scan time.
2. **Macro-built package designators at expansion time**, when the macro
   uses host package names dynamically. These usually break loudly at
   compile time of the renamed copy — surface clearly so user can
   address case-by-case.
3. **Reader macros that build package names at read time** (rare in
   libraries; common in DSLs). Same diagnostic-not-fix posture.

In all cases: report via the manifest's "potential issues" section,
keep building, document as known limitations. The point is to catch
the 95% mechanically; 5% are still better than 0%.

## Project layout

```
swank-lsp/                              ; dev repo
├── swank-lsp-dev.asd                   ; system name: swank-lsp-dev, deps: upstream
├── vendor-rename.lisp                  ; consumer config for the tool
├── Makefile                            ; `make publish` target
├── src/                                ; your real code, upstream package refs
├── tools/
│   └── vendor-rename/
│       ├── vendor-rename.asd
│       ├── README.md
│       ├── src/
│       │   ├── package.lisp
│       │   ├── config.lisp             ; parse --config and CLI
│       │   ├── deps.lisp               ; walk asd :depends-on graphs
│       │   ├── rename-map.lisp         ; tree-shaped OLD-path → PFX/path/OLD map
│       │   ├── rewriter.lisp           ; eclector-with-positions + surgical text edits
│       │   ├── asd-gen.lisp            ; generate published .asd from dev .asd
│       │   ├── publish.lisp            ; orchestrate phases 1–6
│       │   ├── verify.lisp             ; load-test the output
│       │   └── main.lisp               ; CLI entry point
│       ├── tests/
│       │   ├── package.lisp
│       │   ├── suite.lisp
│       │   ├── runner.lisp             ; fixture-driver
│       │   └── fixtures/ …
│       └── bin/
│           └── vendor-rename           ; thin qlot-exec shell wrapper
└── published/                          ; git submodule → swank-lsp-vendored
    ├── swank-lsp.asd                   ; GENERATED: system name swank-lsp
    ├── src/                            ; GENERATED: rewritten swank-lsp source
    ├── vendor/                         ; GENERATED: renamed transitive trees
    ├── vendor-rename.manifest          ; GENERATED: rename map + provenance
    ├── README.md                       ; GENERATED: pointer to dev repo
    └── CONTRIBUTING.md                 ; GENERATED: "file bugs upstream"
```

Tool's deps stay small so the tool itself doesn't have the same vendoring
problem at install time: uiop (ships with ASDF), eclector, alexandria —
stable, low-conflict-risk libraries.

## Milestones

Roughly in order; specifics shake out during execution.

1. **Tool scaffolded with passing fixture harness.** A minimal end-to-end
   slice (single defpackage rewrite) proves the eclector + golden-fixture
   approach before tackling harder cases.
2. **Rewriter handles the common cases.** Defpackage / in-package / defsystem
   forms, qualified symbol references, string-literal package names,
   tree-shaped rename map for shared transitives. Each case lands with its
   own fixture.
3. **Publish pipeline produces a loadable artifact.** Generates the
   published `.asd`, README, CONTRIBUTING, manifest. Verify pass loads the
   output and runs a smoke test.
4. **Swank-lsp switches over.** Dev repo's `.asd` renamed to
   `swank-lsp-dev.asd`. `published/` submodule wired up. First real publish
   produces a quickload-able artifact at the vendored repo URL.
5. **Verified against the original problem.** swank-lsp loads cleanly into
   home-media-server's image alongside its existing deps.

## Open questions to resolve when starting

1. **First fixture to write**: 01-defpackage-rename, the simplest case. Use
   it to wire up the test harness before tackling harder cases.
2. **Eclector usage shape**: settled on full read with source-position
   tracking + surgical text edits at recorded positions (see "Why eclector
   with source-position tracking" section). Open sub-question: which
   eclector client-protocol methods to specialize, and how to handle the
   handful of reader-macro forms (`#+`, `#-`, `#.`, `#:`) — `#.` disabled
   outright, the others need to record positions but skip rewriting bodies
   they shouldn't touch (e.g., feature expressions in `#+`).
3. **Tree-rename map encoding**: how to identify "this `hu.dwim.walker`
   under the cl-scope-resolver subtree" vs "that `hu.dwim.walker` under
   jsonrpc"? Probably: walk-context is a path-prefix; the map key is
   the (path-prefix, system-name) pair, value is the prefixed renamed
   name. Confirm shape with fixture 11 (shared transitive duplicated).
4. **Config file format**: S-expressions match the rest of the ecosystem.
5. **Error-on-warnings during verify**: loosen `*compile-file-warnings-behaviour*`
   for verify — upstream cosmetic warnings aren't ours to fix.
6. **Submodule UX for contributors**: dev repo's CONTRIBUTING.md should
   mention `git clone --recursive` and that `published/` is generated
   (don't hand-edit). Probably also a `make verify-clean-publish` that
   checks the working tree is clean before publishing, to avoid
   committing a half-done regen.

## The longer-term vision

If this works for swank-lsp, the same mechanism unlocks:

- Other CL libraries adopting "ship with vendored renames" as a
  publishing pattern — relevant especially for libraries that pull
  in the hu.dwim.* family or other broad transitives.
- A `vendor-rename` Quicklisp/qlot publication so others can use it
  by name, not by cloning swank-lsp.
- An eventual blog post / writeup positioning this as a real
  ecosystem contribution (and a portfolio-visible artifact for
  CL ecosystem work).

Not chasing those in 0.1. The discipline is: ship the tool with
swank-lsp as its first user, then react to actual second-user feedback
before generalizing.
