--- A `coroutine.yieldto` implementation for nested coroutines.
--
-- Plain `coroutine.yield` only unwinds one level: it returns control to
-- whichever coroutine called `resume` on the yielding coroutine, not to
-- whoever resumed *that* one. If application code nests coroutines several
-- levels deep (a producer/consumer pattern, say) under something like an
-- async scheduler, and the innermost coroutine needs to reach the
-- scheduler, plain `yield` can't do it -- the scheduler's own `resume`
-- call never returns, and the whole event loop stalls.
--
-- This module adds `coroutine.yieldto(target, ...)`: behaves like
-- `coroutine.yield`, except it can unwind *multiple* `resume` levels to
-- reach an explicit target ancestor coroutine. `coroutine.resume` and
-- `coroutine.wrap` are patched in place so the relay happens
-- transparently -- application code that nests coroutines the ordinary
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

local raw_unpack = table.unpack or unpack -- luacheck: ignore



-- Packs varargs into a table, recording the true count in `.n` via
-- `select("#", ...)` (unlike `#t`, this is exact even with nil holes).
local function pack(...)
  return { n = select("#", ...), ... }
end



-- Unpacks a table, preferring the `.n` count `pack()` recorded (safe with
-- nil holes) and falling back to `#t` for a plain table without one.
local function unpack(t, i)
  return raw_unpack(t, i or 1, t.n or #t)
end



local real_resume = coroutine.resume
local real_yield = coroutine.yield
local real_close = coroutine.close -- may be nil before Lua 5.4
local coroutine_running = coroutine.running

-- Normalizes `coroutine_running()` to always return `thread, is_main` --
-- 5.2+ (and most LuaJIT builds) already return that shape, so this is a
-- no-op there: paid once, here, rather than on every relayed call. Lua
-- 5.1 (and any LuaJIT built without 5.2 compat) returns a single value,
-- itself `nil` from the main thread -- there is no thread object it can
-- hand back -- so `nil` becomes the only value that can stand in for
-- "main" on those. Detected by return count, not `_VERSION`: LuaJIT's
-- shape depends on how it was built, not which Lua it claims to be.
if select("#", coroutine_running()) == 1 then
  local running_51 = coroutine_running
  coroutine_running = function()
    local co = running_51()
    return co, co == nil
  end
end

local installed = false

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



-- Shared by the patched coroutine.resume and coroutine.wrap: resumes `co`,
-- and if it yields a yieldto marker, relays it one level further up by
-- yielding here too -- unless `co` itself *is* the intended target, in
-- which case it delivers the payload as a normal return instead (to
-- whoever just resumed `co` -- exactly like an ordinary, un-relayed yield
-- would). If there's nowhere further to relay to -- this call was itself
-- made directly from the real main thread/chunk, not from within another
-- coroutine -- the target can only ever be main itself: deliver here if it
-- matches, or cascade an ABORT back down the same chain the marker came up
-- (see coroutine.yieldto) if it doesn't.
--
-- The match must be `co == target`, not "is the current coroutine the
-- target" -- a nested coroutine's yield returns control to its *direct*
-- resumer as an ordinary function return, it does not suspend the
-- resumer. So the only way to make an intermediate resumer (H, say)
-- itself suspend -- which is required for H's own resumer to see the
-- delivery -- is for relaying to keep going past every level that isn't
-- literally the resumed coroutine equalling target, all the way up.
local function relay_resume(co, ...)
  local args = pack(...)
  while true do
    local results = pack(real_resume(co, unpack(args)))
    if not (results[1] and results[2] == MARKER) then
      return unpack(results) -- normal return, or an ordinary error
    end
    local target = results[3]
    if co == target then
      return true, unpack(results, 4) -- co IS the recipient: stop, deliver
    end
    local running_co, is_main = coroutine_running()
    if not is_main then
      stacked[co] = true
      args = pack(real_yield(unpack(results, 2))) -- relay one level up, block
      stacked[co] = nil
    elseif target == running_co then
      return true, unpack(results, 4) -- main IS the recipient: stop, deliver
    else
      args = pack(ABORT, "yieldto: target is not in the current coroutine stack")
    end
  end
end



local M = {}
M._VERSION = "0.0.1"
M._COPYRIGHT = "Copyright (c) 2026-2026 Thijs Schreijer"
M._DESCRIPTION = "yield past intermediate coroutines directly to a specific ancestor"

M._pack = pack
M._unpack = unpack



--- Yields (like `coroutine.yield`), but multiple levels, targeting an ancestor.
-- Behaves like
-- `coroutine.yield(...)`, except `target` (a coroutine) may be any ancestor
-- in the current chain of nested `resume` calls, not just the immediate
-- one -- including the real main thread/chunk, if that's what ultimately
-- resumed the chain. Raises a hard error, exactly like plain `yield` does
-- for its own misuse cases, if `target` is not in the current coroutine
-- stack, or if `target` is the coroutine calling `yieldto` itself.
-- @tparam thread|nil target the ancestor coroutine to deliver to --
-- ordinarily a `thread`, obtained the same way for main as for any other
-- coroutine: `coroutine.running()`. On Lua 5.1 specifically, that call
-- returns `nil` for main (5.1 has no thread object for it at all), so
-- `nil` is accepted there as the sentinel for "the main thread/chunk" --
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
-- suspended mid-relay ("stacked").
--
-- A coroutine that is currently relaying a `yieldto` call up through it
-- ("stacked") cannot be resumed, wrapped-called, or closed at all, by
-- anyone, other than by continuing to drive it down from the top of the
-- chain that suspended it (doing anything else would corrupt the
-- pending relay). `coroutine.status()` does not distinguish a stacked
-- coroutine from an ordinary suspended one; the guards in `resume`,
-- `wrap` and `close` are the only signal. The coroutine actually holding
-- the `target` of a `yieldto` call is not affected by any of this: it
-- remains resumable as normal by whatever legitimately resumed it in the
-- first place.
-- @tparam thread co the coroutine to resume
-- @param ... arguments passed on to `co`, exactly as with stock
-- `coroutine.resume`
-- @treturn[1] boolean `true` on success,
-- `false` if `co` errored, or if `co` is currently "stacked"
-- @treturn[1] any on success, whatever `co` itself yielded or returned; on
-- failure, the error object (or the "stacked" guard's error string)
function M.resume(co, ...)
  if stacked[co] then
    return false, "cannot resume a coroutine that is part of an active yieldto relay"
  end
  return relay_resume(co, ...)
end



--- Replacement for `coroutine.wrap`. Same relaying as `resume` (see
-- `resume` above for the "stacked" guard), but raises a hard error
-- instead of returning `false, err` for the same "stacked" case, matching
-- stock `wrap`'s own error-propagation convention.
-- @tparam function f the function to run in the new coroutine, exactly as
-- with stock `coroutine.wrap`
-- @treturn function a function that, when called, resumes the wrapped
-- coroutine and returns its results (or raises, on an ordinary error or
-- on the "stacked" guard, exactly like stock `wrap`)
function M.wrap(f)
  local co = coroutine.create(f)
  return function(...)
    if stacked[co] then
      error("cannot resume a coroutine that is part of an active yieldto relay", 2)
    end
    local results = pack(relay_resume(co, ...))
    if not results[1] then
      error(results[2], 2)
    end
    return unpack(results, 2)
  end
end



if real_close then
  --- Replacement for `coroutine.close`, only defined where it exists
  -- (Lua 5.4+). Same `false, err` "stacked" guard as `resume` above.
  -- @tparam thread co the coroutine to close
  -- @treturn[1] boolean `true` on success, `false` if `co` errored while
  -- closing, or if `co` is currently "stacked"
  -- @treturn[1] any nil on success, or the error object (or the "stacked" guard's error
  -- string) on failure
  function M.close(co)
    if stacked[co] then
      return false, "cannot close a coroutine that is part of an active yieldto relay"
    end
    return real_close(co)
  end
end



--- Installs the patch. Idempotent: safe to call more than once (including
-- from separate `require`s of this module), only the first call has any
-- effect. Does nothing on `require` by itself -- call this explicitly once,
-- at application startup, before any coroutine that might use `yieldto`
-- is created.
--
-- This is a shortcut: it assigns `yieldto`, `resume`, `wrap` and (on
-- Lua 5.4+) `close` onto the global `coroutine` table, replacing the stock Lua
-- versions.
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
  if M.close then
    coroutine.close = M.close
  end
end



return M
