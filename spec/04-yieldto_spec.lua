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



  describe("coroutine.yieldto()", function()

    it("delivers the payload when target is the direct resumer", function()
      local H, P

      H = coroutine.create(function()
        local ok, a = coroutine.resume(P)
        assert(ok, a)
        return a
      end)

      P = coroutine.create(function()
        coroutine.yieldto(H, "hello")
      end)

      local ok, a = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("hello", a)
    end)


    it("delivers the payload to the main coroutine", function()
      -- `me` here IS the right sentinel on every supported Lua version:
      -- a real thread object on 5.2+, or a bare nil on 5.1 (which has no
      -- thread object for main at all) -- coroutine_context() in init.lua
      -- resolves either one correctly, so this needs no version check.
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
    end)


    it("delivers the payload when target is a multi-level ancestor", function()
      -- This is the actual fix for the motivating copas bug: H's own
      -- resume(P) call must NOT just receive the payload as an ordinary
      -- return value (that would leave H running, never yielding control
      -- back to whoever resumed H) -- H itself must suspend, so that ITS
      -- resumer (here: the test, standing in for copas's dispatcher) is
      -- the one that actually receives the delivery.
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
        coroutine.yieldto(H, "deep-hello")
      end)

      local ok, a = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("deep-hello", a)
      assert.equal("suspended", coroutine.status(H))
      assert.equal("suspended", coroutine.status(P))
      assert.equal("suspended", coroutine.status(Q))
    end)


    it("re-threads the resume value back down across repeated relayed calls", function()
      -- H's own code makes exactly ONE ordinary nested resume(P) call, with
      -- no awareness of the relay happening beneath it -- that single call
      -- transparently spans however many outer resume(H, ...) round trips
      -- P needs to reach its own coroutine.yieldto calls and back.
      local H, P
      local received = {}

      H = coroutine.create(function()
        local ok, v = coroutine.resume(P)
        assert(ok, v)
        return v
      end)

      P = coroutine.create(function()
        local a = coroutine.yieldto(H, "first")
        table.insert(received, a)
        local b = coroutine.yieldto(H, "second")
        table.insert(received, b)
        return "third"
      end)

      local ok, v1 = coroutine.resume(H)
      assert.is_true(ok)
      assert.equal("first", v1)

      local ok2, v2 = coroutine.resume(H, "reply-a")
      assert.is_true(ok2)
      assert.equal("second", v2)

      local ok3, v3 = coroutine.resume(H, "reply-b")
      assert.is_true(ok3)
      assert.equal("third", v3)

      assert.same({ "reply-a", "reply-b" }, received)
    end)


    it("raises when called from outside any coroutine", function()
      local target = coroutine.create(function() end)

      assert.has_error(function()
        coroutine.yieldto(target, "x")
      end)
    end)


    it("raises eagerly for a self-target, unlike the not-a-pending-ancestor case", function()
      -- co == target legitimately matches at co's own level for any other
      -- ancestor (that's the whole point of the mechanism) -- so a
      -- self-target would otherwise be indistinguishable from an ordinary,
      -- un-relayed yield and silently "succeed" instead of erroring. This
      -- is the one case genuinely worth an eager, O(1) check.
      local H, Q

      H = coroutine.create(function()
        local ok, err = coroutine.resume(Q)
        if not ok then
          error(err, 0)
        end
        return ok, err
      end)

      Q = coroutine.create(function()
        coroutine.yieldto(coroutine.running(), "x")
      end)

      local ok, errmsg = coroutine.resume(H)
      assert.is_false(ok)
      assert.matches("cannot yield to self", errmsg)
    end)


    it("relays a payload containing a non-trailing nil intact", function()
      local H, P, Q

      H = coroutine.create(function()
        local ok, a, b, c = coroutine.resume(P)
        assert(ok, a)
        return a, b, c
      end)

      P = coroutine.create(function()
        return coroutine.resume(Q)
      end)

      Q = coroutine.create(function()
        coroutine.yieldto(H, nil, "closed", true)
      end)

      local ok, a, b, c = coroutine.resume(H)
      assert.is_true(ok)
      assert.is_nil(a)
      assert.equal("closed", b)
      assert.is_true(c)
    end)



    describe("target validation (via the ABORT cascade, not an upfront walk)", function()

      it("raises when target is not a pending ancestor in the chain", function()
        local H, P, Q, unrelated

        unrelated = coroutine.create(function() end)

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
          coroutine.yieldto(unrelated, "x")
        end)

        local ok, errmsg = coroutine.resume(H)
        assert.is_false(ok)
        assert.matches("not in the current coroutine stack", errmsg)
        assert.equal("dead", coroutine.status(H))
        assert.equal("dead", coroutine.status(P))
        assert.equal("dead", coroutine.status(Q))
      end)


      it("raises the same way for a non-thread target", function()
        local H, Q

        H = coroutine.create(function()
          local ok, err = coroutine.resume(Q)
          if not ok then
            error(err, 0)
          end
          return ok, err
        end)

        Q = coroutine.create(function()
          coroutine.yieldto(42, "x")
        end)

        local ok, errmsg = coroutine.resume(H)
        assert.is_false(ok)
        assert.matches("not in the current coroutine stack", errmsg)
      end)


      it("treats a bare nil as invalid on 5.2+, but as the main sentinel on 5.1", function()
        -- Feature-detected, not a `_VERSION` string check: this is exactly
        -- the same test coroutine_context() itself uses to decide what
        -- identifies "main" -- see init.lua. On 5.1, coroutine.running()
        -- returns a bare nil for main (no thread object exists for it at
        -- all), which is why nil is accepted there and nowhere else.
        local _, is_main_returns_boolean = coroutine.running()
        local is_51_style = is_main_returns_boolean == nil

        local H, Q

        H = coroutine.create(function()
          local ok, err = coroutine.resume(Q)
          if not ok then
            error(err, 0)
          end
          return ok, err
        end)

        Q = coroutine.create(function()
          coroutine.yieldto(nil, "x")
        end)

        local ok, result = coroutine.resume(H)
        if is_51_style then
          assert.is_true(ok)
          assert.equal("x", result)
        else
          assert.is_false(ok)
          assert.matches("not in the current coroutine stack", result)
        end
      end)

    end)

  end)

end)
