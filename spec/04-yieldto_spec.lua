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


    it("lets the target continue driving its own descendants after delivery, unblocked", function()
      -- Q is two levels below H (H resumes P resumes Q). Reaching H as the
      -- target requires P to genuinely relay (suspend) once, but H itself
      -- never suspends to receive the delivery: it gets "hello" back as
      -- the ordinary return value of its OWN coroutine.resume(P) call --
      -- confirming H is never "stacked", and can immediately continue
      -- driving P (and, through it, Q) itself, with no help needed from
      -- whatever resumed H in the first place.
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
      assert.equal("dead", coroutine.status(H))
      assert.equal("dead", coroutine.status(P))
      assert.equal("dead", coroutine.status(Q))
    end)


    it("re-threads the resume value back down across repeated relayed calls", function()
      -- H's own code makes exactly ONE ordinary nested resume(P) call, with
      -- no awareness of the relay happening beneath it -- that single call
      -- transparently spans however many outer resume(me, ...) round trips
      -- P needs to reach its own coroutine.yieldto calls and back. Target
      -- is main (`me`), not H: H has no loop of its own, so only the
      -- outer driver -- whoever keeps resuming the chain from outside --
      -- can thread repeated replies back down to P.
      local H, P
      local me = coroutine.running()
      local received = {}

      H = coroutine.create(function()
        local ok, v = coroutine.resume(P)
        assert(ok, v)
        return v
      end)

      P = coroutine.create(function()
        local a = coroutine.yieldto(me, "first")
        table.insert(received, a)
        local b = coroutine.yieldto(me, "second")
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



    describe("relay depth, in a 4-level chain (main -> c1 -> c2 -> c3 -> c4)", function()

      local function build_chain(resolve_target)
        -- c4 always does the yieldto; `resolve_target` picks which of
        -- c1/c2/c3 (or main) it targets, once all four coroutines exist.
        local c1, c2, c3, c4

        c1 = coroutine.create(function()
          local ok, a = coroutine.resume(c2)
          assert(ok, a)
          return a
        end)

        c2 = coroutine.create(function()
          local ok, a = coroutine.resume(c3)
          assert(ok, a)
          return a
        end)

        c3 = coroutine.create(function()
          local ok, a = coroutine.resume(c4)
          assert(ok, a)
          return a
        end)

        c4 = coroutine.create(function()
          coroutine.yieldto(resolve_target(c1, c2, c3), "payload")
        end)

        return c1, c2, c3, c4
      end


      it("makes a 3-levels-removed ancestor (c1) continue, leaving c2-c4 stacked", function()
        local c1, c2, c3, c4 = build_chain(function(a) return a end)

        local ok, a = coroutine.resume(c1)
        assert.is_true(ok)
        assert.equal("payload", a)
        assert.equal("dead", coroutine.status(c1))
        -- c2 is directly below the target: genuinely suspended, and the
        -- only one of the three still actually resumable. c3 and c4 are
        -- "stacked" -- waiting mid-relay, not resumable by anyone -- so
        -- they report "normal", exactly like stock Lua would for a
        -- coroutine that resumed another and is waiting on it.
        assert.equal("suspended", coroutine.status(c2))
        assert.equal("normal", coroutine.status(c3))
        assert.equal("normal", coroutine.status(c4))
      end)


      it("makes a 2-levels-removed ancestor (c2) continue, cascading c1 too", function()
        local c1, c2, c3, c4 = build_chain(function(_, b) return b end)

        local ok, a = coroutine.resume(c1)
        assert.is_true(ok)
        assert.equal("payload", a)
        -- c2 receives the delivery and returns normally -- an ordinary,
        -- un-relayed coroutine completion -- which cascades straight
        -- through c1 too, since nothing further suspends between c2 and
        -- main.
        assert.equal("dead", coroutine.status(c1))
        assert.equal("dead", coroutine.status(c2))
        -- c3 is directly below the target: suspended, still resumable.
        -- c4 is stacked, waiting on the relay: reports "normal".
        assert.equal("suspended", coroutine.status(c3))
        assert.equal("normal", coroutine.status(c4))
      end)


      it("makes the direct parent (c3) continue, with no relay, like a plain yield", function()
        local c1, c2, c3, c4 = build_chain(function(_, _, c) return c end)

        local ok, a = coroutine.resume(c1)
        assert.is_true(ok)
        assert.equal("payload", a)
        -- c3 never has to suspend to receive it (same as an un-relayed
        -- yield would behave), and everything above it cascades to
        -- completion; only c4, the actual yielding coroutine, is left
        -- suspended.
        assert.equal("dead", coroutine.status(c1))
        assert.equal("dead", coroutine.status(c2))
        assert.equal("dead", coroutine.status(c3))
        assert.equal("suspended", coroutine.status(c4))
      end)


      it("makes main continue when it is the target, leaving the whole chain stacked", function()
        local me = coroutine.running()
        local c1, c2, c3, c4 = build_chain(function() return me end)

        local ok, a = coroutine.resume(c1)
        assert.is_true(ok)
        assert.equal("payload", a)
        -- c1 is directly below the target (main): suspended, still
        -- resumable (that's what lets main keep driving the chain). c2-c4
        -- are stacked, waiting on the relay: all report "normal".
        assert.equal("suspended", coroutine.status(c1))
        assert.equal("normal", coroutine.status(c2))
        assert.equal("normal", coroutine.status(c3))
        assert.equal("normal", coroutine.status(c4))

        -- Driving the relay onward by resuming c1 again threads the reply
        -- straight down to c4's own coroutine.yieldto call, which finishes
        -- with nothing further to say -- cascading all four coroutines to
        -- "dead" in this one call, since nothing along the way yields
        -- again.
        local ok2, b = coroutine.resume(c1, "reply")
        assert.is_true(ok2)
        assert.is_nil(b)
        assert.equal("dead", coroutine.status(c1))
        assert.equal("dead", coroutine.status(c2))
        assert.equal("dead", coroutine.status(c3))
        assert.equal("dead", coroutine.status(c4))
      end)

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
