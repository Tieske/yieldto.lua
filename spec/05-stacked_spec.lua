describe("yieldto", function()

  local yieldto
  local real_resume, real_wrap, real_yieldto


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

      H = coroutine.create(function()
        local ok, a = coroutine.resume(P)
        assert(ok, a)
        return a
      end)

      P = coroutine.create(function()
        return coroutine.resume(Q)
      end)

      Q = coroutine.create(function()
        coroutine.yieldto(H, "hello")
      end)

      local ok, a = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("hello", a)

      local ok_p, err_p = coroutine.resume(P, "hijack")
      assert.is_false(ok_p)
      assert.matches("active yieldto relay", err_p)

      local ok_q, err_q = coroutine.resume(Q, "hijack")
      assert.is_false(ok_q)
      assert.matches("active yieldto relay", err_q)
    end)


    it("raises a hard error from a wrap-function whose coroutine is mid-relay", function()
      local H, Q, p_fn

      Q = coroutine.create(function()
        coroutine.yieldto(H, "hello")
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

      assert.has_error(function()
        p_fn("hijack")
      end)
    end)


    it("does not block the legitimate continuation of the delivery target itself", function()
      -- H is suspended after delivery too, but it is NOT "stacked" -- it's
      -- the delivery target, legitimately resumable again by its own
      -- rightful owner (the same code that resumed it the first time).
      local H, P

      H = coroutine.create(function()
        local ok, a = coroutine.resume(P)
        assert(ok, a)
        return a
      end)

      P = coroutine.create(function()
        local reply = coroutine.yieldto(H, "hello")
        return reply
      end)

      local ok, a = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("hello", a)

      local ok2, a2 = coroutine.resume(H, "reply")
      assert.is_true(ok2)
      assert.equal("reply", a2)
    end)

  end)

end)
