--- A `coroutine.yieldto` implementation for nested coroutines.
--
-- Plain `coroutine.yield` only unwinds one level: it returns control to
-- whichever coroutine called `resume` on the yielding coroutine, not to
-- whoever resumed *that* one. If application code nests coroutines several
-- levels deep (a producer/consumer pattern, say) under something like an
-- async scheduler, and the innermost coroutine needs to reach the
-- scheduler, plain `yield` can't do it: the scheduler's own `resume`
-- call never returns, and the whole event loop stalls.
--
-- This module adds `coroutine.yieldto(target, ...)`: behaves like
-- `coroutine.yield`, except it can unwind *multiple* `resume` levels to
-- reach an explicit target ancestor coroutine. `coroutine.resume` and
-- `coroutine.wrap` are patched in place so the relay happens
-- transparently: application code that nests coroutines the ordinary
-- way, with no awareness of this module at all, keeps working unchanged.
-- No cooperation is required from that code; patching the globals is what
-- makes that possible.
--
-- See the `01-introduction` and `02-advanced` topics for the full
-- motivating example and the integration guide for scheduler authors.
--
-- @copyright Copyright (c) 2026-2026 Thijs Schreijer
-- @author Thijs Schreijer
-- @license MIT, see `LICENSE.md`.
-- @module yieldto

-- Packs varargs into a table, recording the true count in `.n` via
-- `select("#", ...)` (unlike `#t`, this is exact even with nil holes).
local function pack(...)
  return { n = select("#", ...), ... }
end



-- Unpacks a table, preferring the `.n` count `pack()` recorded (safe with
-- nil holes) and falling back to `#t` for a plain table without one.
local unpack
do
  local raw_unpack = table.unpack or _G.unpack

  function unpack(t, i)
    return raw_unpack(t, i or 1, t.n or #t)
  end
end



local real_resume = coroutine.resume
local real_yield = coroutine.yield
local real_close = coroutine.close -- may be nil before Lua 5.4
local real_status = coroutine.status
local coroutine_running = coroutine.running

-- Normalizes `coroutine_running()` to always return `thread, is_main`:
-- 5.2+ (and most LuaJIT builds) already return that shape, so this is a
-- no-op there: paid once, here, rather than on every relayed call. Lua
-- 5.1 (and any LuaJIT built without 5.2 compat) returns a single value,
-- itself `nil` from the main thread (there is no thread object it can
-- hand back), so `nil` becomes the only value that can stand in for
-- "main" on those. Detected by return count, not `_VERSION`: LuaJIT's
-- shape depends on how it was built, not which Lua it claims to be.
if select("#", coroutine_running()) == 1 then
  local running_51 = coroutine_running
  coroutine_running = function()
    local co = running_51()
    return co, co == nil
  end
end

-- The stock messages for resuming/closing a "normal" coroutine (one that
-- resumed another and is waiting on it), wording varies by build (see
-- the `stacked` coroutines below, which must fail the same way), so these
-- are captured from a real "normal" coroutine instead of hardcoded. `outer`
-- is "normal" by the time `inner` tries to resume/close it: `outer`
-- resumed `inner`, so it's neither running nor suspended.
local ERR_RESUME, ERR_CLOSE
do
  local outer
  outer = coroutine.create(function()
    real_resume(coroutine.create(function()
      local _
      _, ERR_RESUME = real_resume(outer)
      if real_close then
        _, ERR_CLOSE = pcall(real_close, outer)
      end
    end))
  end)
  real_resume(outer)
end

-- Tags a yieldto(target, ...) payload so relaying is unambiguous: only
-- coroutine.yieldto ever yields with this exact (unforgeable) table first,
-- so an ordinary nested `coroutine.yield(x, y)` can never be mistaken for
-- one, and vice versa.
local MARKER = {}

-- Tags the "target is not in the current coroutine stack" failure signal
-- on its way back down through the same chain the marker went up, so it
-- surfaces as a hard error at the original yieldto call.
local ABORT = {}

-- co -> true while co is genuinely suspended mid-relay (waiting for the
-- chain above it to resolve); resuming it directly, out of turn, is
-- guarded against below. Weak-keyed so entries are GC'd naturally.
local stacked = setmetatable({}, { __mode = "k" })

-- parent -> the child it is currently relaying for, while relaying
-- (stacked[child] is true). Lets `coroutine.close` walk down the stack it
-- is about to close, innermost first, instead of leaving the children
-- stuck: once a stacked coroutine's own resumer is closed, nobody can
-- ever drive the relay back down to resume or close it again. Weak on
-- both sides so entries are GC'd naturally.
local relaying = setmetatable({}, { __mode = "kv" })



-- Shared by the patched coroutine.resume and coroutine.wrap: resumes `co`,
-- and if it yields a yieldto marker, checks whether the coroutine *running
-- this very relay frame* is the intended target: if so, it delivers the
-- payload as a normal return instead (to whoever just resumed `co`, which
-- is exactly who's running this frame; the target itself continues,
-- exactly as `coroutine.yieldto`'s contract promises). Otherwise it relays
-- the request one level further up by yielding here too, unless this frame
-- is itself running directly in the real main thread/chunk, with nowhere
-- further to relay to; then it cascades an ABORT back down the same
-- chain the marker came up (see coroutine.yieldto) instead.
--
-- The match must be "is the coroutine running this relay frame the
-- target", not "is `co` (the coroutine just resumed) the target": a
-- nested coroutine's yield returns control to its *direct* resumer as an
-- ordinary function return, it does not suspend the resumer. `co` names
-- who was resumed, one level below whoever is actually running right now;
-- checking it instead of `coroutine_running()` would keep relaying straight
-- past the real target the first time it isn't also the thing it directly
-- resumed, delivering one level too high.
local function relay_resume(co, ...)
  local args = pack(...)
  while true do
    local results = pack(real_resume(co, unpack(args)))
    if not (results[1] and results[2] == MARKER) then
      return unpack(results) -- normal return, or an ordinary error
    end
    local target = results[3]
    local running_co, is_main = coroutine_running()
    if running_co == target then
      return true, unpack(results, 4) -- we are the target: stop, deliver
    elseif is_main then
      args = pack(ABORT, "yieldto: target is not in the current coroutine stack")
    else
      stacked[co] = true
      relaying[running_co] = co
      args = pack(real_yield(unpack(results, 2))) -- relay one level up, block
      relaying[running_co] = nil
      stacked[co] = nil
    end
  end
end



local M = {}
M._VERSION = "0.0.1"
M._COPYRIGHT = "Copyright (c) 2026-2026 Thijs Schreijer"
M._DESCRIPTION = "yield past intermediate coroutines directly to a specific ancestor"



--- Yields (like `coroutine.yield`), but multiple levels, targeting an ancestor.
-- Behaves like
-- `coroutine.yield(...)`, except `target` (a coroutine) may be any ancestor
-- in the current chain of nested `resume` calls, not just the immediate
-- one, including the real main thread/chunk, if that's what ultimately
-- resumed the chain. Raises a hard error, exactly like plain `yield` does
-- for its own misuse cases, if `target` is not in the current coroutine
-- stack, or if `target` is the coroutine calling `yieldto` itself.
-- @tparam thread|nil target the ancestor coroutine to deliver to:
-- ordinarily a `thread`, obtained the same way for main as for any other
-- coroutine: `coroutine.running()`. On Lua 5.1 specifically, that call
-- returns `nil` for main (5.1 has no thread object for it at all), so
-- `nil` is accepted there as the sentinel for "the main thread/chunk";
-- everywhere else, `nil` is simply an invalid target.
-- @param ... values to relay to whatever resumes `target`, exactly like a
-- plain `coroutine.yield(...)` call
-- @return whatever the eventual `resume` call (the one that continues
-- execution past this `yieldto`) passes back, exactly like plain
-- `coroutine.yield` would return
-- @raise if a coroutine is trying to yield to itself, or if `target` is not in the
-- current coroutine stack
-- @usage
-- local target = coroutine.running() -- or wherever the caller's scheduler
--                                    -- tracks its own top-level coroutine
-- coroutine.yieldto(target, "some", "payload")
function M.yieldto(target, ...)
  -- Cheap, O(1), unlike the target-is-a-pending-ancestor check: co == target
  -- would otherwise match immediately at this very level (indistinguishable
  -- from a normal, un-relayed yield), silently "succeeding" instead of
  -- raising.
  if target == coroutine_running() then
    error("yieldto: cannot yield to self", 2)
  end
  local results = pack(real_yield(MARKER, target, ...))
  if results[1] == ABORT then
    error(results[2], 2)
  end
  return unpack(results)
end



--- Replacement for `coroutine.resume`. Behaves exactly like stock `resume`
-- for ordinary coroutines. Additionally carries any pending `yieldto`
-- relay through `co` to its target, and returns `false, err` (not a hard
-- error, matching `resume`'s own convention) if `co` is currently
-- suspended mid-relay ("stacked"), the same `err` stock `resume` itself
-- gives for a non-suspended coroutine, since `coroutine.status(co)`
-- reports it as `"normal"` too (see `status` below).
--
-- A coroutine that is currently relaying a `yieldto` call up through it
-- ("stacked") cannot be resumed, wrapped-called, or closed at all, by
-- anyone, other than by continuing to drive it down from the top of the
-- chain that suspended it (doing anything else would corrupt the
-- pending relay). The coroutine actually holding the `target` of a
-- `yieldto` call is not affected by any of this: it remains resumable as
-- normal by whatever legitimately resumed it in the first place.
-- @tparam thread co the coroutine to resume
-- @param ... arguments passed on to `co`, exactly as with stock
-- `coroutine.resume`
-- @treturn[1] boolean `true` on success,
-- `false` if `co` errored, or if `co` is currently "stacked"
-- @treturn[1] any on success, whatever `co` itself yielded or returned; on
-- failure, the error object (or stock's own "normal coroutine" error, if
-- `co` is "stacked")
function M.resume(co, ...)
  if stacked[co] then
    return false, ERR_RESUME
  end
  return relay_resume(co, ...)
end



--- Replacement for `coroutine.wrap`. Same relaying as `resume` (see
-- `resume` above for the "stacked" guard), but raises a hard error
-- instead of returning `false, err` for the same "stacked" case, matching
-- stock `wrap`'s own error-propagation convention. On Lua 5.4+, also
-- closes the wrapped coroutine when it errors, exactly like stock `wrap`
-- does: the caller never gets a handle to it, so this is the only
-- chance for its own `<close>` variables to run. If closing itself
-- raises (or itself returns a different error), that error is what
-- propagates, replacing the original, again matching stock `wrap`.
-- @tparam function f the function to run in the new coroutine, exactly as
-- with stock `coroutine.wrap`
-- @treturn function a function that, when called, resumes the wrapped
-- coroutine and returns its results (or raises, on an ordinary error or
-- on the "stacked" guard, exactly like stock `wrap`)
function M.wrap(f)
  local co = coroutine.create(f)
  return function(...)
    if stacked[co] then
      error(ERR_RESUME, 2)
    end
    local results = pack(relay_resume(co, ...))
    if not results[1] then
      local err = results[2]
      if real_close and real_status(co) == "dead" then
        local ok, close_err = real_close(co)
        if not ok then
          err = close_err
        end
      end
      error(err, 2)
    end
    return unpack(results, 2)
  end
end



if real_close then
  -- Closes `co` and, if it is relaying for a child (`relaying[co]`),
  -- closes that child first, recursively, so the whole stack below `co`
  -- closes innermost first, like normal stack unwinding. Stock Lua leaves
  -- a closed coroutine's own resumees alone, because those merely
  -- *yielded* and stay independently resumable/closable by anyone holding
  -- a reference. A stacked child never yielded on its own behalf: it is
  -- paused *inside* its resumer's own `resume` call, with only that
  -- resumer able to continue it; once that resumer is gone, nobody can.
  --
  -- While a child closes, `co` itself is marked "stacked" too (even
  -- though it isn't, from the relay's point of view): closing or
  -- resuming it from within the child's own `__close` handler would
  -- corrupt the close still in progress, so it must fail the same way an
  -- actually-stacked coroutine's would.
  local function close_stack(co)
    local child = relaying[co]
    local ok, err = true, nil
    if child then
      relaying[co] = nil
      stacked[co] = true -- not resumable/closable while its own child closes
      ok, err = close_stack(child)
    end
    -- `co` itself may already have been "stacked" before this call too
    -- (the leaf being closed first, say): `real_close` below tears it
    -- down directly, without ever returning through the suspended
    -- `real_yield` in its own relay_resume frame, so that frame's usual
    -- cleanup never runs; clear it here instead, or `coroutine.status`
    -- would keep reporting "normal" for an already-closed coroutine.
    stacked[co] = nil
    local co_ok, co_err = real_close(co)
    if not co_ok then
      return false, co_err
    end
    if not ok then
      return false, err
    end
    return true
  end



  --- Replacement for `coroutine.close`, only defined where it exists
  -- (Lua 5.4+). Raises a hard error, exactly like stock `close` does for
  -- a `"normal"` coroutine, if `co` is currently "stacked": matching
  -- `close`'s own convention of raising (not returning `false, err`) for
  -- state-precondition failures. Otherwise, closes `co` and, if `co` is
  -- itself relaying someone else's `yieldto` call for a stacked child,
  -- closes that whole stack first, innermost first; see `close_stack`.
  --
  -- Called with no arguments at all (not even an explicit `nil`), on Lua
  -- 5.5+, closes the coroutine currently running instead: a distinct
  -- stock feature with its own argument-count check, and not something
  -- `yieldto` has anything to add. The running coroutine is, by
  -- definition, never "stacked" or itself relaying for a child (both
  -- only ever apply to a coroutine while it is suspended, not while it
  -- is the one actually executing), so this goes straight to `real_close`
  -- rather than through the checks above, which an explicit `nil` would
  -- fail anyway. Passing an explicit `nil` is not the same call on 5.5:
  -- it still means "close this specific (nonexistent) thread", which
  -- stock itself rejects; `close_stack` below does too.
  -- @tparam[opt] thread co the coroutine to close; omit entirely (Lua
  -- 5.5+) to close the one currently running
  -- @treturn[1] boolean `true` on success, `false` if `co`, or any child
  -- closed ahead of it, errored while closing
  -- @treturn[1] any nil on success, or the first error object
  -- encountered, innermost first, on failure
  -- @raise stock's own "normal coroutine" error, if `co` is "stacked"
  function M.close(...)
    if select("#", ...) == 0 then
      return real_close() -- 5.5+: closes the running coroutine; 5.4: raises
    end
    local co = ...
    if stacked[co] then
      error(ERR_CLOSE, 2)
    end
    return close_stack(co)
  end
end



--- Replacement for `coroutine.status`. Behaves exactly like stock
-- `status` for every coroutine except a "stacked" one, for which it
-- reports `"normal"` instead of `"suspended"`, matching how stock Lua
-- itself reports a coroutine that resumed another and is waiting on it,
-- not currently resumable by anyone. This keeps `"suspended"` meaning
-- exactly one thing: resumable right now. Without this, code such as
-- `if coroutine.status(co) == "suspended" then coroutine.resume(co) end`
-- would wrongly pass for a "stacked" coroutine that `resume` then
-- refuses.
-- @tparam thread co the coroutine to query
-- @treturn string the coroutine's status, exactly as stock
-- `coroutine.status` reports it, except `"normal"` in place of
-- `"suspended"` while `co` is "stacked"
function M.status(co)
  if stacked[co] then
    return "normal"
  end
  return real_status(co)
end



do
  local installed = false

  --- Installs the patch. Idempotent: safe to call more than once (including
  -- from separate `require`s of this module), only the first call has any
  -- effect. Does nothing on `require` by itself; call this explicitly once,
  -- at application startup, before any coroutine that might use `yieldto`
  -- is created.
  --
  -- This is a shortcut: it assigns `yieldto`, `resume`, `wrap`, `status` and
  -- (on Lua 5.4+) `close` onto the global `coroutine` table, replacing the
  -- stock Lua versions.
  -- @usage
  -- require("yieldto").install()       -- load and patch the globals
  --
  -- local target = coroutine.running() -- or wherever the caller's scheduler
  --                                    -- tracks its own top-level coroutine
  -- coroutine.yieldto(target, "some", "payload")
  function M.install()
    if installed then
      return
    end
    installed = true

    coroutine.yieldto = M.yieldto
    coroutine.resume = M.resume
    coroutine.wrap = M.wrap
    coroutine.status = M.status
    if M.close then
      coroutine.close = M.close
    end
  end
end



if _G._TEST then
  M._pack = pack
  M._unpack = unpack
end

return M
