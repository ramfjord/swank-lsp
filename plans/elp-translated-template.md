# Plan: adopt ELP's translated-template API

**Status:** in progress — milestones 1 and 2 done.

## Why

ELP's surface has moved on. The old `elp:extract-code-text` is gone;
the new entry point is `elp:translate-template`, which returns a
`translated-template` object whose `translated-template-text` is a
**full `(lambda (stream &key …) …)` form** — synthesized prefix +
body + suffix. Offsets between the source `.elp` file and the
translated text no longer coincide. ELP now exposes a paired
position protocol (`doc-offset->source-byte` and
`source-byte->doc-offset`) precisely because the mapping is
non-trivial.

This breaks an assumption baked into swank-lsp's translator hook
(see `src/document.lisp:42-47`): translators are byte-equivalent
— same length, same newlines, same byte at every Lisp-relevant
position — so the handlers and indexer never have to think about
position translation. That assumption is no longer true for `.elp`,
and won't be true for future embedded-language translators that
want to expose richer surface syntax.

Two things make this worth doing as a real refactor rather than a
compatibility shim:

1. **ELP's translated form is genuinely better for the LSP.** Free
   template variables surface as `&key` parameters on a real lambda,
   so hover, package resolution, "where is this bound" and arity all
   fall out of normal Lisp analysis. The translated form is the
   surface we want — we just have to deal with the position-map.
2. **The translator-hook codebase has been accumulating implicit
   assumptions.** The byte-equivalence rule is one example; the
   pull-based registration (`register-byte-stream-translator` /
   `use-default-package-for-extension`) is another loosely connected
   pair that touches several files. This is a natural moment to clean
   the seam between "embedded language" and "Lisp document".

## What changes

### `source-buffer`: in-memory presence of a source file

A `source-buffer` is the in-memory representation of a source file
the editor has open — analogous to a Vim buffer. Today it holds
text plus a doc↔source position map; the interface doesn't lock us
into that shape (a future rope/piece-table swap stays under the
same surface).

The minimal interface:

- `source-buffer-text buffer` → text bytes (string for now)
- `source-buffer-length buffer` → length
- `doc-offset->source-byte buffer offset` → source-byte or NIL
- `source-byte->doc-offset buffer offset` → doc-offset or NIL
- Constructor: `make-source-buffer text` builds an identity buffer
- `source-buffer-with-translator buffer translator` → composed buffer

NIL semantics:

- `doc-offset->source-byte` returns NIL for synthesized regions
  (e.g. ELP's lambda wrapper)
- `source-byte->doc-offset` returns NIL for source bytes that don't
  surface in the doc text (e.g. inside `<%# comments %>`)

### Translator protocol: composable source-buffer → source-buffer

A translator is a function `source-buffer → source-buffer`. The raw
file text becomes a base `source-buffer` (identity map); each
registered translator consumes and produces a `source-buffer`;
composition is function composition. The final `source-buffer` is
what the document store holds.

Identity is just a `source-buffer` with the identity map — no
special casing. Composition handles NIL by short-circuiting at any
layer.

### `use-default-package-for-extension` becomes another translator

The "default package for extension" hook collapses into the same
protocol: it's a translator that prepends `(in-package :foo)\n` and
shifts offsets by the prefix length, returning NIL doc→source for
the prefix bytes. Observationally equivalent to today's fallback —
if the file has its own `(in-package …)`, the reader's
last-one-wins rule gives identical semantics. With this in place,
the two loosely connected mechanisms in `document.lisp` collapse
into one uniform thing: the language-shape translator (ELP) and the
package-prefix translator are the same kind of object, just doing
different work.

The *public* registration API stays as two named hooks
(`register-byte-stream-translator` and
`use-default-package-for-extension`) so callers don't have to think
about stack order — that'd be a footgun (ELP-then-prefix is right;
prefix-then-ELP would have the prefix translator see raw template
text). Composition is the internal implementation; the public
surface keeps composition order well-defined.

### Position translation lands in one place

Inbound (client cursor → document offset for analysis) and outbound
(analysis range → client range for responses) translations need a
single home. The position conversion sites are already
concentrated: `src/position.lisp`, `src/path-util.lisp`, and
`src/index-query.lisp` are the main hubs; handlers call into them.
The translation through the buffer's map plugs in at those hubs so
individual handlers stay untouched. Handlers calling
`lsp-position->char-offset` and `char-range->lsp-range` shouldn't
need to know whether a document is `.lisp` or `.elp`.

### SQLite stores source offsets, never doc offsets

The persistent index records only source coordinates. At index
time we generate the `source-buffer`, walk the doc text, translate
each symbol's doc-offset through `doc-offset->source-byte`, and
store the source-byte. The `source-buffer` is discarded after
indexing; the map is never persisted.

Consequence: goto-definition to a file that isn't open doesn't
need to materialize a `source-buffer` for the target. SQLite has
the source-byte; we build an LSP Location with the source URI and
source offset; the editor opens the file (which it sees as source
bytes) and jumps. Source coordinates flow end-to-end.

A `source-buffer` exists only for files the editor has did-Open'd,
where the bidirectional map is needed because the user's cursor
arrives in source coordinates and analysis needs doc coordinates.

### NIL policy: no source position → no reference

Confirmed with Thomas: when a symbol's range can't be mapped back to
the source (it lives entirely in a stripped comment or synthesized
wrapper), it doesn't surface as a reference. This is consistent with
how LSPs treat comments anyway. No special handling needed beyond
"if `source-byte->doc-offset` returns NIL, drop the entry."

### `source-buffer` generation failure: keep the last good one

ELP's new translator can throw `elp-template-error` mid-edit
(mismatched `<% %>`, reader errors on embedded code). Confirmed:
fallback is to keep the previously stored `source-buffer` rather
than blowing up or clearing the doc. didChange that fails to
generate a fresh `source-buffer` is a no-op against the store; the
editor's view of the file diverges from our analysis until the
next successful generation. That's the right shape — the LSP
keeps working on stale-but-coherent data rather than going dark.

### dev-image.lisp rewiring (downstream)

The `home-media-server` side becomes a thin glue call into the new
translator API — building a `string-source` from the buffer text
and returning the translated-template-derived object. The exact
shape depends on what swank-lsp's new translator protocol expects.
This change is small but lives in a different repo and lands after
the swank-lsp side is in place.

## Order

The dependency chain is: translator protocol → position-translation
hubs → indexer/handlers consumption → downstream wiring. Each
milestone leaves the tree in a working state.

1. **Protocol shape and document storage.** Define the
   `source-buffer` type and the `source-buffer → source-buffer`
   translator contract. Reshape `register-byte-stream-translator` to register
   into the new protocol; reimplement
   `use-default-package-for-extension` as a built-in prefix
   translator that composes into the same stack. Document store
   holds the final `source-buffer`. `.lisp` files get the base
   `source-buffer` (identity); existing tests keep passing. No
   behavior change yet for `.elp` (still no real translator
   registered in this repo's tests).

2. **Position-translation hubs.** Push doc↔source translation
   through the small set of conversion helpers in `position.lisp`,
   `path-util.lisp`, `index-query.lisp`. Handlers stay untouched.
   At this milestone an `.elp` document with the new translator
   round-trips cursors and ranges correctly.

3. **Translation-failure fallback.** didChange that fails to
   translate becomes a no-op against the store. Cheap once the
   storage shape from (1) is settled; deliberately separated so
   it's not entangled with the protocol change.

4. **Test-side ELP fake + tests.** A minimal in-repo fake
   translator that mimics the new ELP shape (prefix + body +
   suffix, non-identity map) so swank-lsp's tests can exercise the
   translated `source-buffer` path without depending on actual ELP. Covers
   the NIL policy (symbol in synthesized region drops), translation
   failure rollback, and basic hover/definition through an `.elp`
   doc.

5. **Downstream: dev-image.lisp.** Rewrite the
   `register-byte-stream-translator` call in
   `home-media-server/script/dev-image.lisp` against the new
   protocol. This is the moment the home-media-server side can bump
   its ELP version.

Milestones 1–4 land in swank-lsp without breaking anything (no
caller has switched yet). Milestone 5 is the cutover in
home-media-server and requires the new ELP to be present.

## Decisions made during milestone 2

- **Doc-aware position helpers live in document.lisp, not position.lisp.**
  `position.lisp` is loaded before `source-buffer.lisp` and
  `document.lisp` (because `document.lisp` uses `compute-line-starts`
  at definition time), so the buffer-aware variants live next to the
  rest of the doc surface. Names: `lsp-position->doc-offset doc line
  character` and `doc-range->lsp-range doc start end`.
- **Line-starts cache flipped to source-text.** The `document.line-starts`
  slot was never read; renamed to `source-line-starts` with intent
  spelled out (LSP coordinates live in source space, so this is what
  the helpers consult). One usage site in `did-change-handler` updated.
- **`defn-ctx-line-starts` removed.** The cache lives on the doc now;
  carrying it through the strategy context was redundant. `defn-ctx`
  also keeps `text` since handlers still do string ops on doc-text.
- **Indexer write-path translates at the SQL boundary, not at analysis
  time.** `analyze-file-source` keeps producing doc-offsets;
  `write-analyzed-form` translates form/occurrence offsets through
  the buffer's `doc->source` map before insert. Forms whose endpoints
  are NIL (fully synthesized) are dropped; occurrences likewise.
- **LOCAL provenance with an unmappable binder degrades to NONE**
  rather than dropping the whole occurrence row. Keeps the
  symbol-name/package row useful for cross-file references while
  acknowledging the binder doesn't live in source. Unlikely to fire
  in practice but worth being explicit.
- **`index-file`'s call to the removed `apply-byte-stream-translator`
  was a milestone-1 regression caught here.** Tests had passed only
  because the running image still held the stale binding from before
  the function's removal — a fresh load would have errored. Replaced
  with `build-source-buffer-for` and threaded the buffer through
  `write-analyzed-form`.

## Decisions made during milestone 1

- **Struct, not CLOS.** Translators are plain functions composed by
  funcall; no dispatch on `source-buffer` type is needed. Struct is
  lighter and fine.
- **Map slots are functions, not arrays.** Identity uses `#'identity`;
  the prefix translator uses closures that shift by prefix length.
  ELP-style translators with synthesized regions will close over
  precomputed arrays. Avoids unconditional per-byte allocations.
- **Prefix translator is conditional.** The plan said the prefix
  translator's "observational equivalence" came from the reader's
  last-in-package-wins rule, but `parse-in-package` is a heuristic
  that finds the *first* in-package form, not the last. To preserve
  the existing semantics without rewriting `parse-in-package`,
  `build-source-buffer-for` prepends `(in-package :FOO)` only when
  the post-lang-translator doc-text has no own in-package form.
  "Explicit beats default" is enforced at translator-construction
  time rather than at lookup time. `current-package-for-document`
  simplified accordingly — its old fallback hash branch is dead.
- **`make-document :text` kept as sugar.** Wraps in an identity
  `source-buffer`; `(setf document-text)` continues to work as a
  transitional setter that wraps. Lets the codebase migrate to
  `:buffer` gradually instead of churning every test in this commit.

## Estimate

Order-of-magnitude: 300–500 LoC across `document.lisp`,
`position.lisp`, `path-util.lisp`, `index-query.lisp`, `indexer.lisp`,
plus test updates. Three subsystems touched. The home-media-server
change is ~10 lines.

The prefix-translator collapse (folding
`use-default-package-for-extension` into the same protocol) is
included in milestone (1)'s scope rather than a follow-up — it fell
out of doing the work properly. Roughly +30 LoC of new code that
replaces ~30 LoC of fallback logic, so net-neutral.

If milestone (1) lands cleanly the rest is mechanical; if (1)
fights us, that's a signal the `source-buffer` abstraction needs
more thought before pushing further.
