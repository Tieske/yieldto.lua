# 1. Introduction

## 1.1 The problem

`coroutine.yield` only unwinds one level. It returns control to whichever
coroutine called `coroutine.resume` on the yielding coroutine — not to
whoever resumed *that* coroutine, however many levels further up that
might be.

That's fine as long as coroutines aren't nested. It breaks down the moment
application code nests coroutines under something that manages its own
coroutines too — an async scheduler, say, that resumes a coroutine per
connection and expects any I/O call inside it to yield all the way back to
its own dispatch loop.

Consider a handler coroutine `H`, created and resumed by a scheduler. If
`H`'s own code nests a second coroutine `P` underneath it — a common
pattern for e.g. a producer/consumer split — and `P` calls the scheduler's
I/O function, expecting it to reach the scheduler:

```lua
-- scheduler code, drives H:
local ok, request = coroutine.resume(H)  -- blocks forever


-- H's own application code:
H = coroutine.create(function()
  local ok, result = coroutine.resume(P)
  -- ... do something with result ...
end)

P = coroutine.create(function()
  local result = scheduler.do_io("GET /")  -- internally calls coroutine.yield
  -- ...
end)
```

`P`'s `coroutine.yield` call only reaches `H`'s own `coroutine.resume(P)`
call — as an ordinary return value, not a suspension. `H` keeps running; it
never yields anything back to the scheduler. The scheduler's own
`coroutine.resume(H)` call is left blocked, forever, and the whole event
loop stalls. `H`'s application code has no way to know it's supposed to
propagate this manually — that's exactly the kind of coupling nesting
coroutines is supposed to avoid, and the scheduler has no way to require it
from code it doesn't control.

## 1.2 The fix

`coroutine.yieldto(target, ...)` behaves like `coroutine.yield(...)`, except
it can unwind through as many nested `resume` calls as needed to reach an
explicit `target` coroutine — any ancestor in the current chain, not just
the immediate one. `coroutine.resume` and `coroutine.wrap` are patched (via
`yieldto.install()`) so that relay happens automatically, for every
coroutine in the process, without any of the intervening application code
needing to know it's happening.

With `yieldto` installed, `P` above targets the scheduler directly — not
`H`. `target` is whoever's *own* `coroutine.resume` call should continue
running with the delivered values; here that's the scheduler's own
`resume(H)` call, not `H` itself (the scheduler resumes `H` directly, with
no dispatcher coroutine of its own in between — so the scheduler's own
identity, `coroutine.running()`, is the target to reach):

```lua
local scheduler = coroutine.running() -- captured in the scheduler itself

P = coroutine.create(function()
  local result = coroutine.yieldto(scheduler, "GET /")
  -- ...
end)
```

`H`'s own `coroutine.resume(P)` call is where the relay actually needs to
act: since `P` isn't `H`'s own target, that call itself yields (rather than
returning normally), which in turn is exactly what makes the *scheduler's*
`coroutine.resume(H)` call receive the delivery — precisely as if `H` had
called `coroutine.yield("GET /")` directly, with no nesting at all. `H`'s
own code is completely unaware any of this happened.

See the [advanced topics](02-advanced.md.html) for how the relay mechanism
works internally, and how a scheduler should integrate this.
