# 2. Advanced topics

## 2.1 How the relay works

`coroutine.resume` is patched to loop: it resumes the coroutine as normal,
and if that coroutine yielded a `yieldto` request rather than an ordinary
value, it checks whether *it itself* (the code currently running this
relay step) *is* the target. If so, it delivers the payload as its own
normal return value — exactly as if the resumed coroutine had called plain
`coroutine.yield`, and the target coroutine keeps running from there,
completely unsuspended. If not, it relays the request one level further up
by yielding itself, and waits to be resumed again before continuing the
loop.

The match has to be "am I the target", not "is the coroutine I just
resumed the target" — a coroutine's `yield` only ever returns control to
its *direct* resumer as an ordinary function return; it never suspends
that resumer. So checking the resumed coroutine instead of the one
currently running the relay would keep relaying straight past the real
target the first time it isn't also the thing it directly resumed itself
— delivering one level too high, to whoever resumed *it*, rather than to
the target.

Two private, unforgeable marker tables drive this, so relaying is always
unambiguous — never a value-shape guess, and never at risk of colliding
with an ordinary application-level `coroutine.yield(x, y)` between two
coroutines that have nothing to do with `yieldto`:

* One tags a `yieldto(target, ...)` call's payload on its way up.
* The other tags a "target is not in the current coroutine stack" failure
  on its way back down, so it can raise a hard error at the
  original `yieldto` call site — rather than erroring at the wrong
  coroutine, or leaking the coroutines in between as permanently-suspended
  zombies nobody will ever resume again. This costs nothing on the success
  path: finding out "not found" only happens by the relay itself running
  out of coroutines to relay through, not from any separate check.

A coroutine currently relaying someone else's `yieldto` call upward is
called "stacked". It is genuinely, correctly suspended (from Lua's own
point of view) — `coroutine.status()` reports it as an ordinary
`"suspended"` coroutine, the same as it would for any other suspended
coroutine, or for the legitimate `target` below. There is no way to tell
a stacked coroutine apart from any other suspended one just by inspecting
it; the distinction only matters, and only shows up, at the point
something tries to resume it.

A stacked coroutine **cannot be resumed at all — by anyone — other than by
continuing to drive it down from the top of the chain that suspended it**
(i.e. the scheduler resuming its own tracked `target` again, which
transparently threads back down through every level in between). It does
not matter who's asking or why: `coroutine.resume`, `coroutine.wrap`, and
`coroutine.close` all refuse it unconditionally while it's stacked, even
from code that "owns" it in some other sense. The coroutine that is the
actual `target` of a `yieldto` call is *not* stacked once delivery happens,
by contrast: it's left an ordinary suspended coroutine, resumable as normal
by whatever legitimately resumed it the first time — that's what lets a
scheduler continue the conversation (see below).

## 2.2 Integrating a scheduler

A scheduler (an async dispatcher, an event loop, anything that creates and
directly `resume`s its own coroutines) integrates `yieldto` in two steps:

1. Call `yieldto.install()` once, at startup, before creating any
   coroutines that might use it.
2. At the point where application code used to call `coroutine.yield(...)`
   to reach the scheduler, call `coroutine.yieldto(target, ...)` instead —
   where `target` is the coroutine *the scheduler itself runs in*, not the
   one it resumes. Get it with `coroutine.running()`, called from the
   scheduler's own code (the equivalent of where `H` is resumed in the
   introduction), and track it however fits naturally (a value threaded
   through the handler's own state, for instance). This library does not
   discover that coroutine for you: the scheduler is the only thing that
   knows which one it is.

Everything downstream of that is transparent: nested coroutines created by
application code, with no awareness of `yieldto` at all, keep working
exactly as before. Code running directly in the scheduler's own tracked
task, without any further nesting, can call `coroutine.yieldto(target, ...)`
too, exactly like nested code does — it's no longer a special case. The
only time `yieldto` rejects a call outright (`"cannot yield to self"`) is
when `target` is literally the coroutine making the call, which is never
true for any genuine relay: a coroutine's own direct resumer, at minimum,
is always some other coroutine.

`target` doesn't have to be a coroutine the scheduler created with
`coroutine.create`/`coroutine.wrap` — it can also be the real main
thread/chunk itself, for a simple script that creates and resumes
coroutines directly from main with no dedicated dispatcher coroutine in
between. Get it the same way as any other target: `coroutine.running()`.
On Lua 5.1 that call returns a bare `nil` when made from main (5.1 has no
thread object representing it at all); `yieldto` accepts that `nil` as the
main-thread sentinel there, and nowhere else. This needs no version check
on your part — `coroutine.running()` already returns the right value for
whichever Lua you're running on.

## 2.3 Caveats

* Both `coroutine.resume` **and** `coroutine.wrap` need to be patched for
  this to be genuinely transparent — a coroutine created via `wrap` alone
  wouldn't participate in relaying otherwise. `install()` patches both.
* The bookkeeping (a marker-check and, when relaying, a table lookup on
  every relayed `resume`/`wrap` call) is small, but it is paid on every
  call to the patched globals in the whole process once installed — not
  just calls that actually use `yieldto`.
* `coroutine.resume`'s and `coroutine.close`'s "stacked" guards return
  `false, err`, matching each function's own convention of never raising
  for state-precondition failures (`resume` already does this for e.g.
  "cannot resume non-suspended coroutine"; `close` already does it for
  "cannot close a running coroutine"). `coroutine.wrap`'s guard raises a
  hard error instead, matching `wrap`'s own error-propagation convention.
  Check `ok`/`pcall`, not error text, to detect this case in calling code.
* There is no dedicated status or flag for "this coroutine is currently
  stacked" — `coroutine.status()` doesn't distinguish it (see above), and
  this library doesn't add an equivalent. The only signal is the guard
  itself refusing the resume/wrap-call/close attempt.
