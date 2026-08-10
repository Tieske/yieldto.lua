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



  describe("integration: a minimal fake scheduler", function()

    it("delivers I/O requests from a 3-level nested chain back to the scheduler", function()
      -- Mirrors copas's own dispatcher shape: it creates and directly
      -- resumes exactly one coroutine ("H"), tracking that reference as
      -- the yieldto target -- it never sees P or Q, which application code
      -- nests underneath H as an ordinary producer/consumer pattern,
      -- exactly the original bug scenario this library exists to fix.
      -- Before this library, H's own coroutine.resume(P) call would just
      -- receive Q's yielded value as ordinary data and keep running,
      -- leaving the scheduler's coroutine.resume(H) call blocked forever.
      local H, P, Q
      local log = {}

      local function fake_io(request)
        table.insert(log, "io:" .. request)
        return "result-for-" .. request
      end

      H = coroutine.create(function()
        local ok, err = coroutine.resume(P)
        if not ok then
          error(err, 0)
        end
        return err
      end)

      P = coroutine.create(function()
        local ok, err = coroutine.resume(Q)
        if not ok then
          error(err, 0)
        end
        return err
      end)

      Q = coroutine.create(function()
        local r1 = coroutine.yieldto(H, "request-1")
        table.insert(log, "got:" .. r1)
        local r2 = coroutine.yieldto(H, "request-2")
        table.insert(log, "got:" .. r2)
        return "done"
      end)

      -- The scheduler loop: resume H, and whenever it "yields" a request
      -- (delivered here transparently by yieldto, exactly as if H itself
      -- had produced it directly -- no awareness of P or Q needed at all),
      -- do the "I/O" and resume again with the result.
      local ok, value = coroutine.resume(H)
      while ok and coroutine.status(H) ~= "dead" do
        value = fake_io(value)
        ok, value = coroutine.resume(H, value)
      end

      assert.is_true(ok)
      assert.equal("done", value)
      assert.same(
        { "io:request-1", "got:result-for-request-1", "io:request-2", "got:result-for-request-2" },
        log
      )
      assert.equal("dead", coroutine.status(H))
      assert.equal("dead", coroutine.status(P))
      assert.equal("dead", coroutine.status(Q))
    end)

  end)

end)
