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

end)
