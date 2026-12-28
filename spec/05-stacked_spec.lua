describe("yieldto", function()

  local yieldto
  local real_resume, real_wrap, real_yieldto


  -- Derives this build's own "resume a normal coroutine" error message,
  -- the same way src/yieldto/init.lua itself does (via the unpatched
  -- `real_resume`), so the assertions below hold regardless of wording
  -- differences between Lua versions/builds.
  local function stock_resume_error()
    local err
    local outer
    outer = coroutine.create(function()
      real_resume(coroutine.create(function()
        local _
        _, err = real_resume(outer)
      end))
    end)
    real_resume(outer)
    return err
  end


  before_each(function()
    real_resume = coroutine.resume
    real_wrap = coroutine.wrap
    real_yieldto = coroutine.yieldto

    package.loaded.yieldto = nil
    yieldto = require "yieldto"
    yieldto.install()
  end)


  after_each(function()
    coroutine.resume = real_resume
    coroutine.wrap = real_wrap
    coroutine.yieldto = real_yieldto
  end)



  describe("the stacked-coroutine guard", function()

    it("returns false, err via resume for every intermediate coroutine mid-relay", function()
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

      local resume_err = stock_resume_error()

      local ok_p, err_p = coroutine.resume(P, "hijack")
      assert.is_false(ok_p)
      assert.equal(resume_err, err_p)

      local ok_q, err_q = coroutine.resume(Q, "hijack")
      assert.is_false(ok_q)
      assert.equal(resume_err, err_q)
    end)


    it("raises a hard error from a wrap-function whose coroutine is mid-relay", function()
      local H, Q, p_fn
      local me = coroutine.running()

      Q = coroutine.create(function()
        coroutine.yieldto(me, "hello")
      end)

      p_fn = coroutine.wrap(function()
        return coroutine.resume(Q)
      end)

      H = coroutine.create(function()
        local a = p_fn()
        return a
      end)

      local ok, a = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("hello", a)

      local resume_err = stock_resume_error()
      assert.has_error(function()
        p_fn("hijack")
      end, resume_err)
    end)


    it("does not block the legitimate continuation of the delivery target itself", function()
      -- H is the target, and an intermediate ancestor of P and Q (H
      -- resumes P resumes Q). It never suspends to receive the delivery
      -- -- it gets "hello" back as the ordinary return of its own
      -- coroutine.resume(P) call -- so it's never "stacked", and remains
      -- free to keep driving P (and, through it, Q) itself.
      local H, P, Q

      H = coroutine.create(function()
        local ok, a = coroutine.resume(P)
        assert(ok, a)
        local ok2, b = coroutine.resume(P, "reply")
        assert(ok2, b)
        return a, b
      end)

      P = coroutine.create(function()
        local ok, v = coroutine.resume(Q)
        assert(ok, v)
        return v
      end)

      Q = coroutine.create(function()
        local reply = coroutine.yieldto(H, "hello")
        return reply
      end)

      local ok, a, b = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("hello", a)
      assert.equal("reply", b)
    end)

  end)

end)
