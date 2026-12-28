describe("yieldto", function()

  local yieldto
  local real_resume, real_wrap, real_yieldto, real_close


  -- Derives this build's own "resume/close a normal coroutine" error
  -- messages, the same way src/yieldto/init.lua itself does (via the
  -- unpatched `real_resume`/`real_close`), so the assertions below hold
  -- regardless of wording differences between Lua versions/builds.
  local function stock_errors()
    local resume_err, close_err
    local outer
    outer = coroutine.create(function()
      real_resume(coroutine.create(function()
        local _
        _, resume_err = real_resume(outer)
        if real_close then
          _, close_err = pcall(real_close, outer)
        end
      end))
    end)
    real_resume(outer)
    return resume_err, close_err
  end


  before_each(function()
    real_resume = coroutine.resume
    real_wrap = coroutine.wrap
    real_yieldto = coroutine.yieldto
    real_close = coroutine.close

    package.loaded.yieldto = nil
    yieldto = require "yieldto"
    yieldto.install()
  end)


  after_each(function()
    coroutine.resume = real_resume
    coroutine.wrap = real_wrap
    coroutine.yieldto = real_yieldto
    coroutine.close = real_close
  end)



  describe("error propagation", function()

    it("propagates an ordinary error, unrelated to yieldto, as false/err at every level", function()
      local H, P, Q

      H = coroutine.create(function()
        local ok, err = coroutine.resume(P)
        if not ok then
          error(err, 0)
        end
        return ok, err
      end)

      P = coroutine.create(function()
        local ok, err = coroutine.resume(Q)
        if not ok then
          error(err, 0)
        end
        return ok, err
      end)

      Q = coroutine.create(function()
        error("boom")
      end)

      local ok, errmsg = coroutine.resume(H)
      assert.is_false(ok)
      assert.matches("boom", errmsg)
      assert.equal("dead", coroutine.status(H))
      assert.equal("dead", coroutine.status(P))
      assert.equal("dead", coroutine.status(Q))
    end)


    it("propagates an error raised after a successful relay delivery", function()
      -- The error happens in P's own code, *after* it already received a
      -- reply from its coroutine.yieldto call -- exercising the case where
      -- the relay machinery itself is no longer involved at all by the
      -- time the error is raised. H's own coroutine.resume(P) call doesn't
      -- return until P is fully done (errored, here) -- it spans both
      -- outer resume(H, ...) round trips below, it isn't called twice.
      -- Target is main (`me`): H has no loop of its own to drive a second
      -- round itself, so only the outer driver can thread the reply down.
      local H, P
      local me = coroutine.running()

      H = coroutine.create(function()
        local ok, a = coroutine.resume(P)
        if not ok then
          error(a, 0)
        end
        return a
      end)

      P = coroutine.create(function()
        local reply = coroutine.yieldto(me, "hello")
        error("boom: " .. tostring(reply))
      end)

      local ok, a = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("hello", a)

      local ok2, errmsg = coroutine.resume(H, "go")
      assert.is_false(ok2)
      assert.matches("boom: go", errmsg)
    end)

  end)



  describe("coroutine.close()", function()

    it("guards a stacked coroutine the same way as resume (both raise)", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      local H, P, Q
      local me = coroutine.running()

      H = coroutine.create(function()
        local ok, a = coroutine.resume(P)
        assert(ok, a)
        return a
      end)

      P = coroutine.create(function()
        return coroutine.resume(Q)
      end)

      Q = coroutine.create(function()
        coroutine.yieldto(me, "hello")
      end)

      local ok, a = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("hello", a)

      local _, close_err = stock_errors()
      assert.has_error(function()
        coroutine.close(P)
      end, close_err)
    end)


    it("closes a merely-suspended, non-stacked coroutine exactly like stock Lua", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      -- Target is main (`me`), so H genuinely suspends to relay P's
      -- yieldto upward -- but only P is "stacked"; H itself isn't, so it
      -- stays closeable like any ordinary suspended coroutine.
      local H, P
      local me = coroutine.running()

      H = coroutine.create(function()
        local ok, a = coroutine.resume(P)
        assert(ok, a)
        return a
      end)

      P = coroutine.create(function()
        coroutine.yieldto(me, "hello")
      end)

      local ok, a = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("hello", a)
      assert.equal("suspended", coroutine.status(H))

      local closed_ok = coroutine.close(H)
      assert.is_true(closed_ok)
      assert.equal("dead", coroutine.status(H))
    end)

  end)



  describe("coroutine.close() cascading to stacked children", function()

    -- Builds a coroutine whose body declares a `<close>` variable (via
    -- `load`, so that syntax -- Lua 5.4+ only -- never reaches this
    -- file's own parser on older Lua; every caller here is already behind
    -- a `coroutine.close` guard) recording `name` into `log` when closed,
    -- then runs `action`. Kept in a single loaded chunk, with `action`
    -- called from the *same* function that declares the `<close>`
    -- variable, so it stays in scope for as long as `action` (and
    -- whatever it resumes or yields through) is still running or
    -- suspended -- closing only when this coroutine itself finally does.
    local function make_closer(name, log, should_fail, action)
      local chunk = assert(load([[
        local name, log, should_fail, action = ...
        local _ <close> = setmetatable({}, { __close = function()
          log[#log + 1] = name
          if should_fail then
            error(name .. " failed to close")
          end
        end })
        return action()
      ]]))
      return coroutine.create(function()
        return chunk(name, log, should_fail, action)
      end)
    end


    it("closes a chain cascading innermost-first, closing every stacked level", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      local me = coroutine.running()
      local log = {}
      local co1, co2, co3

      co3 = make_closer("co3", log, false, function() return coroutine.yieldto(me, "hi") end)
      co2 = make_closer("co2", log, false, function() return coroutine.resume(co3) end)
      co1 = make_closer("co1", log, false, function() return coroutine.resume(co2) end)

      local ok, a = coroutine.resume(co1)
      assert.is_true(ok)
      assert.equal("hi", a)

      assert.is_true(coroutine.close(co1))
      assert.same({ "co3", "co2", "co1" }, log)
      assert.equal("dead", coroutine.status(co1))
      assert.equal("dead", coroutine.status(co2))
      assert.equal("dead", coroutine.status(co3))
    end)


    it("cascades the same way when the target is another coroutine, not main", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      -- Z, not main, is the yieldto target: it is itself resumed by
      -- main, and resumes co1 -- co1 ends up "stacked" (relaying for
      -- co2) exactly as in the main-is-target case above, so closing co1
      -- must cascade through co2 and co3 the same way.
      local log = {}
      local Z, co1, co2, co3

      co3 = make_closer("co3", log, false, function() return coroutine.yieldto(Z, "hi") end)
      co2 = make_closer("co2", log, false, function() return coroutine.resume(co3) end)
      co1 = make_closer("co1", log, false, function() return coroutine.resume(co2) end)
      Z = coroutine.create(function() return coroutine.resume(co1) end)

      local ok, a, b = coroutine.resume(Z)
      assert.is_true(ok)
      assert.is_true(a)
      assert.equal("hi", b)

      assert.is_true(coroutine.close(co1))
      assert.same({ "co3", "co2", "co1" }, log)
      assert.equal("dead", coroutine.status(co1))
      assert.equal("dead", coroutine.status(co2))
      assert.equal("dead", coroutine.status(co3))
    end)


    it("still closes every level, reporting it, when only the innermost handler fails", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      local me = coroutine.running()
      local log = {}
      local co1, co2, co3

      co3 = make_closer("co3", log, true, function() return coroutine.yieldto(me, "hi") end)
      co2 = make_closer("co2", log, false, function() return coroutine.resume(co3) end)
      co1 = make_closer("co1", log, false, function() return coroutine.resume(co2) end)

      coroutine.resume(co1)
      local ok, err = coroutine.close(co1)
      assert.is_false(ok)
      assert.matches("co3 failed to close", err)
      assert.same({ "co3", "co2", "co1" }, log)
      assert.equal("dead", coroutine.status(co1))
      assert.equal("dead", coroutine.status(co2))
      assert.equal("dead", coroutine.status(co3))
    end)


    it("reports the outermost of several failing handlers' errors", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      local me = coroutine.running()
      local log = {}
      local co1, co2, co3

      co3 = make_closer("co3", log, true, function() return coroutine.yieldto(me, "hi") end)
      co2 = make_closer("co2", log, true, function() return coroutine.resume(co3) end)
      co1 = make_closer("co1", log, false, function() return coroutine.resume(co2) end)

      coroutine.resume(co1)
      local ok, err = coroutine.close(co1)
      assert.is_false(ok)
      assert.matches("co2 failed to close", err)
      assert.same({ "co3", "co2", "co1" }, log)
      assert.equal("dead", coroutine.status(co1))
      assert.equal("dead", coroutine.status(co2))
      assert.equal("dead", coroutine.status(co3))
    end)


    it("guards the coroutine being closed against its own child's handler", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      -- Deep in the cascade, co1 (the one `coroutine.close` was actually
      -- called with) is temporarily marked "stacked" too -- see
      -- `close_stack` -- so its own grandchild's `__close` handler can't
      -- corrupt the close already in progress by resuming or closing it.
      local main_co = coroutine.running()
      local resume_err, close_err = stock_errors()
      local co1, co2, co3
      local resume_box, close_box = {}, {}

      local chunk = assert(load([[
        local co1, main_co, resume_box, close_box = ...
        local _ <close> = setmetatable({}, { __close = function()
          resume_box[1] = { coroutine.resume(co1) }
          close_box[1], close_box[2] = pcall(coroutine.close, co1)
        end })
        return coroutine.yieldto(main_co, "hi")
      ]]))

      co3 = coroutine.create(function()
        return chunk(co1, main_co, resume_box, close_box)
      end)
      co2 = coroutine.create(function() return coroutine.resume(co3) end)
      co1 = coroutine.create(function() return coroutine.resume(co2) end)

      coroutine.resume(co1)
      assert.is_true(coroutine.close(co1))

      assert.is_false(resume_box[1][1])
      assert.equal(resume_err, resume_box[1][2])
      assert.is_false(close_box[1])
      assert.equal(close_err, close_box[2])
    end)


    it("lets a handler close its own already-closed child without error", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      -- co2's own `__close` handler closes co3 again: co3 is already
      -- "dead" by then (innermost closes first), so this is just an
      -- ordinary already-dead `coroutine.close` call -- a harmless
      -- no-op, exactly like stock Lua's.
      local me = coroutine.running()
      local co1, co2, co3
      local result_box = {}

      local chunk = assert(load([[
        local co3, result_box = ...
        local _ <close> = setmetatable({}, { __close = function()
          result_box[1] = coroutine.close(co3)
          result_box[2] = coroutine.status(co3)
        end })
        return coroutine.resume(co3)
      ]]))

      co3 = coroutine.create(function() return coroutine.yieldto(me, "hi") end)
      co2 = coroutine.create(function()
        return chunk(co3, result_box)
      end)
      co1 = coroutine.create(function() return coroutine.resume(co2) end)

      coroutine.resume(co1)
      assert.is_true(coroutine.close(co1))
      assert.is_true(result_box[1])
      assert.equal("dead", result_box[2])
    end)

  end)



  describe("coroutine.wrap() closes the coroutine on error", function()

    -- Builds (via `load`, so `<close>` -- Lua 5.4+ only -- never reaches
    -- this file's own parser on older Lua; every caller here is already
    -- behind a `coroutine.close` guard) a `coroutine.wrap`'d function
    -- whose body declares a `<close>` variable, recording into `box`
    -- when closed, then raises `raise` -- a string or any other error
    -- value. If `close_fails` is true, the handler itself raises instead.
    local function wrap_closing(box, raise, close_fails)
      local chunk = assert(load([[
        local box, raise, close_fails = ...
        local _ <close> = setmetatable({}, { __close = function()
          box.closed = true
          if close_fails then
            error("close failed", 0)
          end
        end })
        error(raise, 0)
      ]]))
      return coroutine.wrap(function()
        return chunk(box, raise, close_fails)
      end)
    end


    it("runs the <close> handler on a string error, exactly like stock wrap", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      local box = {}
      local f = wrap_closing(box, "boom", false)

      local ok, err = pcall(f)
      assert.is_false(ok)
      assert.equal("boom", err)
      assert.is_true(box.closed)
    end)


    it("runs the <close> handler on a non-string error too", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      local box = {}
      local payload = { code = 42 }
      local f = wrap_closing(box, payload, false)

      local ok, err = pcall(f)
      assert.is_false(ok)
      assert.equal(payload, err)
      assert.is_true(box.closed)
    end)


    it("lets an error raised by the <close> handler itself replace the original", function()
      if not coroutine.close then
        pending("coroutine.close is not available before Lua 5.4")
        return
      end

      local box = {}
      local f = wrap_closing(box, "boom", true)

      local ok, err = pcall(f)
      assert.is_false(ok)
      assert.equal("close failed", err)
      assert.is_true(box.closed)
    end)


    it("fails a second call the same way stock does: cannot resume a dead coroutine", function()
      -- General `wrap` behaviour, not specific to Lua 5.4+ `close` --
      -- runs on every supported Lua.
      local function stock_dead_error()
        local co = coroutine.create(function() error("boom", 0) end)
        real_resume(co)
        local _, err = real_resume(co)
        return err
      end

      local dead_err = stock_dead_error()
      local f = coroutine.wrap(function() error("boom", 0) end)

      assert.is_false((pcall(f)))
      local ok2, err2 = pcall(f)
      assert.is_false(ok2)
      assert.equal(dead_err, err2)
    end)

  end)



  describe("coroutine.close() with no arguments", function()

    -- Lua 5.5+ lets `close()` take no arguments at all to close the
    -- coroutine currently running; on 5.4, the same call just raises a
    -- "bad argument" error instead -- feature-detected here (not a
    -- `_VERSION` check) by actually trying it, from inside a real,
    -- unpatched coroutine, the same way `04-yieldto_spec.lua` detects
    -- other version-dependent behaviour.
    local function close_supports_no_args()
      if not real_close then
        return false
      end
      local co = coroutine.create(function() real_close() end)
      local ok = real_resume(co)
      return ok
    end


    it("closes the running coroutine and runs its __close handlers, on 5.5+", function()
      if not close_supports_no_args() then
        pending("coroutine.close() with no arguments needs Lua 5.5+")
        return
      end

      -- `box` has to be visible from outside the coroutine: the
      -- `coroutine.close()` call below never returns control to its own
      -- caller (it tears the coroutine down right there), so there's no
      -- way to hand its result back as an ordinary return value.
      local box = { closed = false }
      local chunk = assert(load([[
        local box = ...
        local _ <close> = setmetatable({}, { __close = function()
          box.closed = true
        end })
        coroutine.close()
      ]]))

      local ok = coroutine.resume(coroutine.create(function()
        return chunk(box)
      end))

      assert.is_true(ok)
      assert.is_true(box.closed)
    end)


    it("raises the same way stock does when called from the main thread, on 5.5+", function()
      if not close_supports_no_args() then
        pending("coroutine.close() with no arguments needs Lua 5.5+")
        return
      end

      local _, stock_err = pcall(real_close)
      local ok, err = pcall(coroutine.close)
      assert.is_false(ok)
      assert.matches("main thread", err)
      assert.matches("main thread", stock_err)
    end)


    it("raises the same \"bad argument\" error stock does, on 5.4", function()
      if not coroutine.close or close_supports_no_args() then
        pending("needs Lua 5.4 specifically (not 5.1-5.3, and not 5.5+)")
        return
      end

      local _, stock_err = pcall(real_close)
      local ok, err = pcall(coroutine.close)
      assert.is_false(ok)
      assert.matches("bad argument", err)
      assert.matches("bad argument", stock_err)
    end)

  end)

end)
