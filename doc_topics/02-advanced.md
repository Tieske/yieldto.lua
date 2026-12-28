# 2. Advanced topics

## 2.1 How the relay works

`coroutine.resume` is patched to loop: it resumes the coroutine as normal,
and if that coroutine yielded a `yieldto` request rather than an ordinary
value, it checks whether *it itself* (the code currently running this
relay step) *is* the target. If so, it delivers the payload as its own
normal return value, exactly as if the resumed coroutine had called plain
`coroutine.yield`: the target coroutine keeps running from there,
completely unsuspended. If not, it relays the request one level further up
by yielding itself, and waits to be resumed again before continuing the
loop.

The match has to be "am I the target", not "is the coroutine I just
resumed the target": a coroutine's `yield` only ever returns control to
its *direct* resumer as an ordinary function return; it never suspends
that resumer. Checking the resumed coroutine instead of the one currently
running the relay would keep relaying straight past the real target the
first time it isn't also the thing it directly resumed, delivering one
level too high, to whoever resumed *it*, rather than to the target.

Two private, unforgeable marker tables drive this, so relaying is always
unambiguous: never a value-shape guess, and never at risk of colliding
with an ordinary application-level `coroutine.yield(x, y)` between two
coroutines that have nothing to do with `yieldto`:

* One tags a `yieldto(target, ...)` call's payload on its way up.
* The other tags a "target is not in the current coroutine stack" failure
  on its way back down, so it can raise a hard error at the
  original `yieldto` call site, rather than erroring at the wrong
  coroutine, or leaking the coroutines in between as permanently-suspended
  zombies nobody will ever resume again. This costs nothing on the success
  path: finding out "not found" only happens by the relay itself running
  out of coroutines to relay through, not from any separate check.

A coroutine currently relaying someone else's `yieldto` call upward is
called "stacked". From Lua's own point of view it's genuinely suspended:
it really did call `coroutine.yield` to relay the request up. But
`coroutine.status()` is patched to report it as `"normal"` instead, the
same status stock Lua itself gives a coroutine that resumed another and is
waiting on it: not currently resumable by anyone. This keeps `"suspended"`
meaning exactly one thing, resumable right now, which matters because
the coroutine directly below the `target` (the one the relay reaches
*first*, one level down) is genuinely, normally suspended and *is*
resumable: it's how the `target` continues driving the relay back down.
Only that one reports `"suspended"`; every other coroutine between it and
the original `yieldto` call reports `"normal"`.

A stacked coroutine **cannot be resumed at all, by anyone, other than by
continuing to drive it down from the top of the chain that suspended it**
(i.e. the scheduler resuming its own tracked `target` again, which
transparently threads back down through every level in between). It does
not matter who's asking or why: `coroutine.resume`, `coroutine.wrap`, and
`coroutine.close` all refuse it unconditionally while it's stacked, even
from code that "owns" it in some other sense, the same way stock Lua
itself refuses to resume or close a `"normal"` coroutine, and with the
same error. The coroutine that is the actual `target` of a `yieldto` call
is *not* stacked once delivery happens, by contrast: it's left an ordinary
suspended coroutine, resumable as normal by whatever legitimately resumed
it the first time, which is what lets a scheduler continue the conversation
(see below).

Closing a coroutine also closes every coroutine stacked below it, innermost
first. If `co` is itself relaying a `yieldto` call for a stacked child when
`coroutine.close(co)` is called, that child is closed first, recursively,
so the entire chain below `co` closes in the same order it was built,
deepest coroutine first, before `co` itself is. Stock Lua's own `close`
leaves a closed coroutine's *resumees* alone: they merely yielded, and stay
independently resumable or closable by anyone still holding a reference.
A stacked coroutine is different: it never yielded on its own behalf. It's
paused *inside* its resumer's own `resume` call, with only that resumer able
to continue it. Once that resumer is closed, nobody ever could again, so
leaving it behind would strand it, permanently reporting `"normal"` and
refusing to resume *or* close. This cascade is what avoids that. If a
`__close` handler errors, every other coroutine in the chain is still
closed; `coroutine.close` then returns `false` and the error from whichever
one is closest to `co` among those that failed (mirroring how stock Lua
itself prefers the *first* of several errors raised closing one coroutine's
own to-be-closed variables). While a child is closing, `co`, and every
coroutine between it and that child, is temporarily treated as stacked
too, even though it isn't from the relay's own point of view: letting a
`__close` handler resume or close any of them from inside the cascade would
corrupt the close already in progress.

## 2.2 Integrating a scheduler

A scheduler (an async dispatcher, an event loop, anything that creates and
directly `resume`s its own coroutines) integrates `yieldto` in two steps:

1. Call `yieldto.install()` once, at startup, before creating any
   coroutines that might use it.
2. Wherever application code needs to reach the scheduler, call
   `coroutine.yieldto(target, ...)` instead of a plain `coroutine.yield(...)`,
   which only ever reaches whatever coroutine directly resumed it. `target`
   is the coroutine *the scheduler itself runs in*, not the one it resumes.
   Get it with `coroutine.running()`, called from the scheduler's own code
   (the equivalent of where `H` is resumed in the introduction), and track
   it however fits naturally (a value threaded through the handler's own
   state, for instance). This library does not discover that coroutine for
   you: the scheduler is the only thing that knows which one it is.

Everything downstream of that is transparent: nested coroutines created by
application code, with no awareness of `yieldto` at all, keep working
exactly as stock Lua coroutines do. Code running directly in the
scheduler's own tracked task, without any further nesting, can call
`coroutine.yieldto(target, ...)` too, exactly like nested code does: there
is no special case to handle. The only time `yieldto` rejects a call
outright (`"cannot yield to self"`) is when `target` is literally the
coroutine making the call, which is never true for any genuine relay: a
coroutine's own direct resumer, at minimum, is always some other coroutine.

`target` doesn't have to be a coroutine the scheduler created with
`coroutine.create`/`coroutine.wrap`: it can also be the real main
thread/chunk itself, for a simple script that creates and resumes
coroutines directly from main with no dedicated dispatcher coroutine in
between. Get it the same way as any other target: `coroutine.running()`.
On Lua 5.1 that call returns a bare `nil` when made from main (5.1 has no
thread object representing it at all); `yieldto` accepts that `nil` as the
main-thread sentinel there, and nowhere else. This needs no version check
on your part: `coroutine.running()` already returns the right value for
whichever Lua you're running on.

## 2.3 Caveats

* Both `coroutine.resume` **and** `coroutine.wrap` need to be patched for
  this to be genuinely transparent — a coroutine created via `wrap` alone
  wouldn't participate in relaying otherwise. `install()` patches both.
* The bookkeeping (a marker-check and, when relaying, a table lookup on
  every relayed `resume`/`wrap` call) is small, but it is paid on every
  call to the patched globals in the whole process once installed — not
  just calls that actually use `yieldto`.
* `coroutine.resume`'s "stacked" guard returns `false, err`, matching
  stock `resume`'s own convention of never raising for state-precondition
  failures (e.g. "cannot resume non-suspended coroutine"). `coroutine.wrap`
  and `coroutine.close`'s guards both raise a hard error instead, matching
  *their* own convention — stock `close` raises for a state-precondition
  failure too (e.g. "cannot close a normal coroutine"), unlike `resume`.
  Check `ok`/`pcall`, not error text, to detect this case in calling code:
  the message itself is whatever stock Lua would say for a `"normal"`
  coroutine on that particular build (wording varies; LuaJIT, for
  instance, says "cannot resume running coroutine"). It's captured once at
  load time, not hardcoded, so it's never `yieldto`-specific and doesn't
  mention the relay. That makes the cause less obvious from the message
  alone; `coroutine.status()` (see above) is how to confirm it.
* `coroutine.status()` *is* the dedicated signal for "this coroutine is
  currently stacked": it reports `"normal"` for one, instead of the
  `"suspended"` stock Lua's own introspection would show. This is the only
  one of the patched functions that can disagree with what the coroutine
  itself would report if asked directly, by design — see above.
* On Lua 5.4+, a `coroutine.wrap`'d function that errors also closes its
  coroutine before raising, exactly like stock `wrap` does: a caller never
  gets a handle to that coroutine any other way, so this is the only chance
  for its own `<close>` variables to run. If closing itself raises, that
  error replaces the original, again matching stock. This holds whether or
  not the error has anything to do with `yieldto`.
* On Lua 5.5+, `coroutine.close()`, called with no arguments at all (not
  even an explicit `nil`), closes whichever coroutine is currently
  running: a distinct stock feature `yieldto` has nothing to add to. The
  running coroutine is never "stacked", nor itself relaying for a child
  (both only ever apply to a suspended coroutine), so this goes straight to
  the real, unpatched `close`. An explicit `coroutine.close(nil)` is a
  different call ("close this nonexistent thread"), and stock Lua itself
  rejects it; so does this library's own `close`.
