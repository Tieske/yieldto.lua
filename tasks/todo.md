# yieldto.lua — implementation plan

## Context

Copas resumes coroutines directly (`coroutine.resume`). If application code
nests coroutines under a copas thread (e.g. a producer/consumer pattern) and
the *nested* coroutine calls a copas I/O op, `coroutine.yield` only unwinds
one level — back to whichever coroutine called `resume` on it — instead of
reaching copas's dispatcher. The dispatcher's own `resume` call never
returns, so `copas.step()` never gets back to `select()`, and the whole
event loop stalls.

We designed a fix in conversation: a small, standalone, general-purpose
library (`yieldto.lua`, new repo, not copas-specific) that adds a new
`coroutine.yieldto(target, ...)` primitive — like `coroutine.yield`, but able
to unwind *multiple* levels of nested `resume` calls to reach an explicit
target ancestor coroutine — and patches `coroutine.resume`/`coroutine.wrap`
so that relay happens transparently, with zero cooperation required from
whatever nested coroutines application code happens to create. That's the
whole point of doing this as a global (but idempotent, install-gated) patch
rather than an opt-in API: copas cannot control what nested coroutine code
its users write, so requiring those coroutines to be created any special way
is a non-starter.

The repo (`yieldto.lua/`, cloned from the user's Lua project template) is
already verified working: `busted` and `luacheck` both pass clean on the
placeholder content, dev tools (busted/luacheck/ldoc) are installed, CI
matrix covers Lua 5.1–5.5 + LuaJIT (two flavors), and LDoc/`config.ld`
already point at `src/`, `bin/`, and `doc_topics/`. This plan implements the
real library into that scaffold via TDD, per `spec/AGENTS.md` conventions,
and fills in the placeholder documentation.

## Requirements (as given)

- `coroutine.yieldto(target, ...)` — behaves like `coroutine.yield(...)`
  except it can move up multiple `resume` levels to reach `target`.
- Patch the existing global `coroutine` functions (`resume`, `wrap`) as
  needed to make the relay actually happen — this is a global, in-place
  patch of the standard `coroutine` table, not a parallel/replacement module.
- Keep the "stacked coroutine" guard: a coroutine that's currently mid-relay
  must not be resumable directly by unrelated code.
- If `target` is not actually a pending ancestor in the current resume
  chain, `yieldto` must fail clearly — soft or hard, whichever matches how
  the stock `coroutine` library already signals that class of error — and
  detecting this must not cost a traversal on every call, only on the actual
  failure path.
- All existing, unmodified user code must keep working exactly as before
  once the patch is installed — nesting coroutines the ordinary way, with no
  awareness of `yieldto`, must be unaffected.
- Any relayed payload must survive intact even when it contains `nil` in a
  non-trailing position (e.g. `nil, "closed", true`) — a routine case for
  copas, since Lua I/O functions commonly return `nil, err`. Capturing and
  re-spreading varargs via a plain `{ ... }` / `table.unpack(t)` pair is
  unsafe for this (undefined behavior on tables with holes); must use
  count-tracking `pack`/`unpack` helpers throughout instead.

## Mechanism (derived and hand-traced in conversation)

One piece of persistent state, keyed by coroutine identity in a weak-keyed
table so entries are GC'd naturally:

- `stacked[co]` — set while `co` is genuinely suspended mid-relay (waiting
  for the chain above it to resolve); guards against unrelated code
  resuming it out of turn.

Two private, unforgeable **marker tables** (module-local, never exposed):
`MARKER` tags a `yieldto(target, ...)` call's payload so relaying is 100%
unambiguous (no value-shape heuristics, zero risk of colliding with a
library's own legitimate nested `coroutine.yield(x, y)` protocol, which is
left completely untouched); `ABORT` tags the "target was never found"
failure signal on its way back down (see below).

There's no separate "which coroutine resumed which" bookkeeping table (no
`source_of`) — see "No `root()` helper" below for why that turned out to be
unnecessary.

### Nil-safe `pack`/`unpack` (sequences-with-holes correctness)

The relay engine constantly captures and re-spreads variable argument lists
(`{ ... }` then `table.unpack(t)`) — resume args, yield results, the
eventual IO value. Those payloads are exactly the kind of values copas
routinely passes around (`nil, "closed"` on a failed read is completely
normal), so a `nil` can legitimately land anywhere in the list, including
the middle. Lua's `#t` (and therefore plain `table.unpack(t)`, which uses
`#t` when not given explicit bounds) is **undefined** for a table with holes
— this is the well-known Lua "sequence with holes" footgun, and it would
silently corrupt or truncate a relayed payload the first time a copas read
error flowed through `yieldto`.

Fix: two small local helpers built once, used everywhere instead of the raw
table-constructor-plus-unpack pattern:

```lua
local raw_unpack = table.unpack or unpack   -- 5.2+ vs 5.1/plain LuaJIT compat

local function pack(...)
  return { n = select("#", ...), ... }
end

local function unpack(t, i)
  return raw_unpack(t, i or 1, t.n or #t)
end
```

`pack` records the true count via `select("#", ...)` (which, unlike `#`, is
always exact regardless of holes) instead of relying on the table's
inferred length. `unpack` prefers that stored `.n` (so every table this
library actually produces — always via `pack` — is hole-safe), but falls
back to `#t` when `.n` is absent, so `unpack` stays a safe drop-in for a
plain, ordinary sequence table too, not just ones this library built itself.
`0 or #t` isn't a concern here (`n == 0` is truthy in Lua, so a genuinely
empty pack still short-circuits correctly and never falls through to `#t`).
The pseudocode below uses these two helpers directly, not the raw stdlib
`{ ... }` / `table.unpack(t)`. `table.pack` (5.2+) isn't used directly since
it's not available on 5.1/plain LuaJIT and this library must stand alone
across the whole compat matrix.

### `coroutine.yieldto(target, ...)`

```lua
function coroutine.yieldto(target, ...)
  -- Cheap, O(1) — unlike the ancestor check, `co == target` (below) would
  -- otherwise match immediately at this very level for a self-target,
  -- indistinguishable from an ordinary un-relayed yield, and silently
  -- "succeed" instead of erroring. This is the one case actually worth an
  -- eager check.
  if target == coroutine_running() then
    error("yieldto: cannot yield to self", 2)
  end
  local results = pack(real_yield(MARKER, target, ...))
  if results[1] == ABORT then
    error(results[2], 2)
  end
  return unpack(results)
end
```

Everything else about `target` (wrong type, `nil`) is still not validated
eagerly — those cases can never spuriously match (see the relay engine
below) and fail naturally via the `ABORT` cascade. Calling `yieldto` from
outside any coroutine needs no special case either — `real_yield` itself
already raises Lua's own native "attempt to yield from outside a coroutine"
for that, for free. Errors are **hard** (`error()`, not a `nil`/`false`
return) because `coroutine.yieldto` is yield-shaped, and stock
`coroutine.yield` already uses hard errors for its own misuse cases —
there's no soft-error convention for yield to be consistent with.

### Patched `coroutine.resume` — the relay engine

```lua
function coroutine.resume(co, ...)
  if stacked[co] then
    return false, "cannot resume a coroutine that is part of an active yieldto relay"
  end
  local args = pack(...)
  while true do
    local results = pack(real_resume(co, unpack(args)))
    if not results[1] or results[2] ~= MARKER then
      return unpack(results)                          -- normal return, or error
    end
    local target = results[3]
    if co == target then
      return true, unpack(results, 4)                 -- co IS the recipient: stop, deliver
    elseif not is_in_coroutine() then
      -- ran out of ancestors: target was never pending anywhere in this
      -- chain. Don't error here (wrong coroutine, and it would leak co and
      -- everything below it as permanently-suspended zombies) — instead
      -- feed a synthetic ABORT pair back into the very next loop iteration,
      -- exactly as if that's what we'd been resumed with. That resumes co,
      -- which (being itself mid-relay) immediately does the same to
      -- *its* child, cascading the failure all the way back down through
      -- the same chain the marker went up, until it reaches the original
      -- `coroutine.yieldto` call, which raises there.
      args = pack(ABORT, "yieldto: target is not a pending resume in the current call chain")
    else
      stacked[co] = true
      args = pack(real_yield(unpack(results, 2)))       -- relay one level up, block
      stacked[co] = nil
    end
  end
end
```

**Important correction, found empirically while implementing (verified with
a standalone `lua -e` repro before touching the code): the match must be
`co == target`, not "is the coroutine currently running (i.e. whoever just
resumed `co`) the target."** A nested coroutine's `yield` returns control to
its *direct* resumer as an ordinary function return — it does **not**
suspend that resumer. So checking "am I (the resumer) the target" and
delivering immediately, without relaying further, would leave every
intermediate resumer still running, never yielding control back up its own
chain — which is exactly the original bug, reintroduced one level up. The
only way to make an intermediate resumer (H, say) itself suspend — required
for *H's own* resumer to ever see the delivery — is to keep relaying past
every level that isn't literally `co == target`, all the way up. This also
turned out to fix, as a side effect and with no extra bookkeeping, an
earlier gap where an intermediate coroutine could be left genuinely
suspended without its `stacked` flag ever being set (since the flawed match
condition could "deliver" at a level whose own `real_yield` was never
reached) — `co == target` no longer has that gap, because a level only
avoids setting `stacked[co]` when it is itself the delivery target, which is
exactly when the coroutine is legitimately resumable by its rightful owner
again.

`co == target` also sidesteps the Lua 5.1 nil-target concern entirely: `co`
is always a genuine `thread` (bad-type arguments to `resume` fail before
yieldto's logic ever runs), so it can never accidentally equal `nil`,
`42`, or any other garbage `target` — no `is_in_coroutine()` guard is
needed on this comparison the way the old (wrong) one required.

`coroutine.wrap` builds on the same loop (`coroutine.create` + a closure
that calls the relay logic above and converts `ok, ...` into `return ...` /
a **hard** `error(...)` on failure) — matching stock `wrap`'s own
error-propagation convention, which is why the "stacked" guard is soft
(`false, err`) on the `resume` path but hard (`error()`) on the `wrap` path:
each mirrors the convention of the function it's patching, per the
requirement above. It uses the same `pack`/`unpack` helpers for its own
call/return capture, for the same reason.

Hand-traced through 3 levels of nesting (H resumes P, P resumes Q, Q calls
`coroutine.yieldto(H, payload)`) confirms this is uniform and needs no
special-casing for "the root": relaying simply stops at whichever `resume`
call site is executing as `target`. Q and P really do suspend for real
(`real_yield` is called at each relaying level), so **both** get marked
`stacked` — each level's own closure instance owns exactly one `co`, so the
flag is set/cleared correctly per level with no extra bookkeeping. No
explicit "stack to resume" data structure is needed either: each
coroutine's own suspended Lua call stack already remembers exactly which
nested `resume` call it was blocked in, so downward re-threading of the
eventual resume value happens automatically by looping through each level's
own stack — and the *same* mechanism handles the not-found cascade, since
"loop back and call `real_resume(co, args)` again" doesn't care whether
`args` is a genuine continuation value or the synthesized `ABORT` pair. The
O(depth) cost of confirming "not found" is only ever paid once, on the
actual failure path, via calls the mechanism needs to make anyway — never
on the success path, and never as a separate traversal of any bookkeeping
table.

`is_in_coroutine()` cannot use `coroutine.isyieldable()` (Lua 5.2+ only) —
needs a version-portable shim based on `coroutine.running()`'s differing
return shape across 5.1 vs 5.2+, mirroring the kind of compat shim copas
itself already has in `src/copas.lua` (5.1 vs `coxpcall` handling around
line 69), but implemented independently since `yieldto.lua` must stand alone
and be testable without copas.

### No `root()` helper — dropped after review

Earlier drafts of this plan had the library track `source_of[co]` (who
resumed whom) purely so a `yieldto.root([co])` helper could walk it and tell
a deeply-nested coroutine which top-level coroutine to target. That's
unnecessary: the scheduler *already knows* which coroutine it created and is
about to resume — it's sitting right there at the call site
(`coroutine.resume(H, ...)`) — so it can track "the current target" itself
(e.g. a single upvalue set immediately before each top-level resume, correct
because a cooperative single-threaded dispatcher only ever has one top-level
resume in flight at a time; or captured explicitly per-handler if that's a
better fit), and pass `H` straight into `coroutine.yieldto(H, ...)` from
inside `copas.receive` et al. — no library-side chain-walk needed at all.

Once `root()` was removed, nothing in the relay/`ABORT` mechanism turned out
to depend on `source_of` either (that bookkeeping was already dead for the
relay logic itself once target-not-found detection became lazy) — so the
whole table drops out of the library, along with the weak-table GC concerns
and the tests that would've covered it. Net effect: smaller library, one
less piece of state to reason about, and the responsibility sits where the
information already lives (the scheduler), not duplicated into a generic
mechanism nothing else needs yet.

Integration note for whoever later wires this into copas: at each yield
point, if the operation is already running directly as the tracked target
(not nested), it must call plain `coroutine.yield(...)` instead —
`coroutine.yieldto(self, ...)` is a self-target and is rejected — so
schedulers need that one-line conditional themselves; it's not something
`yieldto.lua` can paper over regardless of this decision.

### `install()`

Adds `coroutine.yieldto` and patches `coroutine.resume`/`coroutine.wrap` in
place, keeping references to the original functions as upvalues (`real_yield`,
`real_resume`, `real_wrap`) — same pattern copas itself already uses at the
top of `src/copas.lua` (lines 53–57). Idempotent (a marker prevents
double-patching, safe if required twice via different paths). Does **not**
run automatically on `require` — side-effect-free to require, explicit to
activate; the consumer (copas) calls it once at load time.

Also patches `coroutine.close` (Lua 5.4+ only — guarded by `if real_close
then ... end`, since the function doesn't exist before then) with the same
`stacked` guard as `resume` (soft `false, err`), since closing a coroutine
that's genuinely mid-relay would silently corrupt the chain above it exactly
like resuming it out of turn would. No relay/`MARKER` logic is needed here —
closing isn't a resume/yield operation, it's purely the same guard check.

### Why not just depend on `taggedcoro` instead of building this?

It solves almost exactly this problem (tag-targeted yield through a `resume`
chain, including a `stacked` guard) and is worth reading as prior art, but
isn't usable here: it's been dormant since 2016 (no commits since, no
LICENSE file — confirmed via the GitHub API), predates Lua 5.4/5.5 entirely,
and its README explicitly states the C implementation won't work with
LuaJIT 2 and the pure-Lua fallback only targets LuaJIT2/5.2/5.3 — a real
mismatch against copas's 5.1–5.5 + LuaJIT matrix. It's also architecturally
a *replacement* module (`taggedcoro.create/resume/yield(tag, ...)`), not a
patch of the global `coroutine` table, so a nested coroutine created via
plain stock `coroutine.create` (the exact case we must handle) wouldn't
participate in relay at all — getting true transparency would still require
building our own global-patch shim around it, which is the actual hard
part. Its `stacked`-status idea is the one thing carried over directly.

### Verified properties from the hand-trace (become explicit tests, not just claims)

- A plain, non-`yieldto` nested `coroutine.yield(x, y)` between two ordinary
  app coroutines is completely unaffected — the marker check fails on the
  very first comparison and the value is returned as-is. This is the
  transparency guarantee the whole design hinges on.
- `coroutine.yieldto(target, ...)` where `target` is not a pending ancestor
  still raises hard, with a clear message, at the original `yieldto` call
  site — via the `ABORT` cascade, not an upfront walk. Every coroutine in
  the chain is resumed to completion (or its own further error) as part of
  that cascade; none of them are left dangling as permanently-suspended
  zombies.
- Errors raised anywhere in the chain propagate as an ordinary `false, err`
  at every `resume` level — no special-casing needed, it falls out of the
  same "not `results[1]`" branch as a non-relay return.
- Independent resume chains (two unrelated top-level threads each with their
  own nested children) never cross-contaminate, since everything is keyed by
  coroutine object identity.

## Implementation plan (TDD, per `spec/AGENTS.md`)

Work proceeds spec-first: write the failing spec for a slice, implement just
enough in `src/yieldto/init.lua` to pass it, run `busted --output=utfTerminal`
and `luacheck .` directly (not via `make`, per `spec/AGENTS.md`), then move
to the next slice. All spec files follow the existing template's structure
rules (numbered `NN-topic_spec.lua`, `describe`/`before_each` init-only,
blank-line conventions already shown in `spec/AGENTS.md`).

Replace the placeholder `spec/01-first-test_spec.lua` content and add:

- [x] **`01-module_spec.lua`** — module loads, exposes `_VERSION`/
      `_COPYRIGHT`/`_DESCRIPTION` and the public `install` function. (Adapts
      the existing placeholder test.)
- [x] **`02-pack_spec.lua`** — the internal `pack`/`unpack` helpers, tested
      standalone before anything else depends on them: a trailing `nil` is
      preserved (`pack(1, 2, nil).n == 3`), a `nil` in the *middle* survives
      an unpack round-trip intact (this is the case plain `{ ... }` /
      `table.unpack(t)` gets wrong via `#t`), zero-argument pack/unpack
      round-trips to nothing (and confirm `n == 0` doesn't trip the `#t`
      fallback), unpacking from an offset (`unpack(t, i)`) still respects
      `.n` rather than `#t`, and `unpack` on a plain table with no `.n`
      field falls back to `#t` and behaves like stock `table.unpack`.
- [x] **`03-install_spec.lua`** — `install()` adds `coroutine.yieldto` and
      patches `coroutine.resume`/`coroutine.wrap` in place; calling it
      twice is a no-op the second time; after install, ordinary/unrelated
      nested `coroutine.resume`/`yield` usage that never touches `yieldto`
      at all behaves identically to stock Lua (the regression test for
      transparency — the actual proof of the "unmodified user code"
      requirement).
- [x] **`04-yieldto_spec.lua`** — `coroutine.yieldto(target, ...)` end to
      end (after `install()`): single-hop (target = direct resumer),
      multi-hop (target = grandparent+ ancestor, 3+ levels deep), correct
      downward re-threading of the resume value back to the calling
      coroutine across *repeated* relayed calls (a loop doing several I/O
      ops in sequence — the scenario that actually maps to copas), calling
      `yieldto` outside any coroutine (hard error, relying on `real_yield`'s
      own native "attempt to yield from outside a coroutine" message), a
      self-target (`coroutine.yieldto(coroutine.running(), ...)`) — this
      *is* validated eagerly (the one exception — see Mechanism), since
      `co == target` would otherwise match immediately and silently
      "succeed" like an ordinary yield rather than error — and a garbage
      non-thread `target` (e.g. a number), which is *not* validated eagerly
      and must still fail hard via the cascade below, since it can never
      spuriously match.
      **Target-not-found via the `ABORT` cascade** (the lazy-detection
      mechanism, added specifically so the common/success path pays no
      upfront traversal cost — see Mechanism section): a `target` that is
      not a pending ancestor still raises a hard, clear error, but only at
      the point the top of the chain is reached with no match; assert every
      intermediate coroutine involved is actually resumed as part of the
      cascade (not left "suspended" forever — check `coroutine.status()` on
      each afterward) and that the error surfaces at the original
      `coroutine.yieldto` call site, not misattributed further up the chain.
      `target == nil` is covered by the same garbage-target case above (it
      can never equal `co`, a genuine `thread`, so no dedicated Lua 5.1
      concern applies — this was a real risk under an earlier, incorrect
      version of the match check, kept in mind as a regression case even
      though the current `co == target` design isn't susceptible to it).
      **Nil-in-payload survives end-to-end**: a multi-hop relay carrying a
      payload with `nil` in a non-trailing position (e.g. `nil, "closed",
      true`) round-trips intact through `coroutine.yieldto` and every
      relaying `coroutine.resume` level — the integration-level counterpart
      to the unit-level `pack`/`unpack` coverage in `02-pack_spec.lua`.
- [x] **`05-stacked_spec.lua`** — the "stacked" guard: while a relay is in
      flight, every intermediate coroutine in the chain is genuinely
      suspended; resuming one directly via `coroutine.resume` must return
      `false, err` (soft, matching `resume`'s own convention for state
      preconditions like "cannot resume non-suspended coroutine"); doing the
      same via a `coroutine.wrap`-created function must instead raise a
      hard `error()` (matching `wrap`'s own convention). Cover both
      `resume` and `wrap` as the *outer* driver too, not just as the thing
      being misused.
- [x] **`06-errors_spec.lua`** — error raised at various nesting depths
      surfaces as `false, err` correctly at every `resume` level in the
      chain, not just the top; `coroutine.close` (version-gated, 5.4+) on a
      coroutine that is currently "stacked" is guarded the same way as
      `resume` (soft `false, err`), and closing a coroutine that is
      merely suspended-but-not-stacked works exactly as stock Lua.
- [x] **`07-integration_spec.lua`** — end-to-end: a minimal fake "scheduler"
      loop (mirrors copas's dispatcher shape: tracks the top-level
      coroutine it just created/is about to resume itself, calls
      `coroutine.resume` on it, gets back a relayed value via `yieldto`,
      "does I/O", resumes again) driving a 3-level nested chain that calls
      `coroutine.yieldto(tracked_target, ...)`, proving the original
      motivating copas bug class is fixed without any library-side
      root-finding.

Implementation lands in `src/yieldto/init.lua` (replacing the placeholder
`do_something` body), building up `pack`/`unpack`, `stacked`, the two
markers, `is_in_coroutine`, the resume relay loop, `coroutine.yieldto`,
`coroutine.wrap`'s patch, and `install` in the order the specs above
introduce them — `pack`/`unpack` first, since everything else calls them.

- [x] Implement `src/yieldto/init.lua` incrementally alongside the specs
      above, keeping `busted` and `luacheck` green after each slice.

## Documentation pass (after implementation is green)

- [x] `src/yieldto/init.lua` doc-comments: replace the placeholder module
      header and `do_something` example with real LDoc coverage of every
      public function (`@tparam`/`@treturn`/`@usage`), following the exact
      style already present in the placeholder.
- [x] `doc_topics/01-introduction.md`: replace placeholder — explain the
      nested-coroutine yield problem and why plain `coroutine.yield` can't
      solve it (the producer/consumer-under-a-scheduler scenario from this
      conversation).
- [x] `doc_topics/02-advanced.md`: replace placeholder — internals (the two
      markers, `stacked`, the `ABORT` cascade), and an integration guide for
      scheduler authors: call `install()` once, use `coroutine.yieldto(target,
      ...)` at I/O/sleep points instead of `coroutine.yield`, track your own
      top-level coroutine to pass as `target` (no library-provided
      root-finding — that's the scheduler's job, see "No `root()` helper"),
      fall back to plain `coroutine.yield` when already running as the
      target (self-target is rejected), and the caveats (must patch `wrap`
      too for transparency; small bookkeeping cost on every global
      `resume`/`wrap` call in the process, not just yieldto's own; `resume`
      vs `wrap` error-convention difference for the `stacked` guard).
- [x] `examples/example1.lua`: replace the current unrelated `_G` dump with
      a runnable version of the 3-level integration scenario.
- [x] `bin/yieldto.lua`: this library has no CLI use case — remove the file
      and the corresponding `install.bin` entry in
      `yieldto-scm-1.rockspec`, rather than ship a fake "echoing arguments"
      stub.
- [x] `CHANGELOG.md`: add a real bullet under "Version X.Y.Z, unreleased"
      describing the initial implementation (not a full release — that's
      the user's separate, manual release workflow already documented
      there).
- [x] Docs are generated (`make docs`) only to sanity-check LDoc parses the
      new comments without errors — this actually caught two real bugs,
      confirmed pre-existing in the template's own placeholder content (the
      original committed `docs/modules/yieldto.html` never rendered
      `do_something` either): (1) LDoc 1.5.0 needs an explicit `@module
      yieldto` tag or it silently fails to associate any function
      doc-comments with the module at all (no error, just empty output);
      (2) that `@module` tag must be the *last* tag in the module doc
      block, after all descriptive prose — placed earlier, LDoc's strict
      LuaDoc-mode parser hard-errors ("id tag: 'name" has trailing text").
      Per `CONTRIBUTING.md`, the rendered `docs/` output must **not** be
      committed during this work — revert with `git checkout docs` (or
      `make clean`) afterward if generated
      locally.

## Verification

- [x] `busted --output=utfTerminal` — full suite green after each slice.
- [x] `luacheck .` — zero warnings (matches current clean baseline).
- [x] `luarocks lint yieldto-scm-1.rockspec` — passes after the `bin`
      removal edit.
- [x] Manually re-run the 3-level hand-traced scenario from this
      conversation as the integration spec (item 7 above) — this is the
      actual proof the original copas bug class is fixed, independent of
      copas itself.
- [x] `Makefile` and `.busted` needed no changes. `.luacheckrc` and
      `config.ld` *did* need small, flagged changes (not silent): `.luacheckrc`
      gained `coroutine.resume`/`.wrap`/`.close`/`.yieldto` in `globals` (this
      library's whole purpose is mutating those fields, which luacheck
      otherwise treats as read-only stdlib); `config.ld`'s `file` list lost
      `./bin/` once `bin/yieldto.lua` was removed as unnecessary boilerplate.

Not in scope for this plan: actually wiring `copas.lua` itself up to depend
on and use `yieldto.lua` — that's a follow-up once this library is solid and
released.
