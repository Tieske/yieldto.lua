describe("yieldto", function()

  local yieldto
  local real_resume, real_wrap, real_yieldto


  before_each(function()
    real_resume = coroutine.resume
    real_wrap = coroutine.wrap
    real_yieldto = coroutine.yieldto

    package.loaded.yieldto = nil
    yieldto = require "yieldto"
  end)


  after_each(function()
    coroutine.resume = real_resume
    coroutine.wrap = real_wrap
    coroutine.yieldto = real_yieldto
  end)



  describe("install()", function()

    it("adds coroutine.yieldto", function()
      yieldto.install()
      assert.is_function(coroutine.yieldto)
    end)


    it("patches coroutine.resume and coroutine.wrap", function()
      yieldto.install()
      assert.is_not.equal(real_resume, coroutine.resume)
      assert.is_not.equal(real_wrap, coroutine.wrap)
    end)


    it("is idempotent: a second call does not repatch", function()
      yieldto.install()
      local resume_after_first = coroutine.resume
      local wrap_after_first = coroutine.wrap
      local yieldto_after_first = coroutine.yieldto

      yieldto.install()

      assert.equal(resume_after_first, coroutine.resume)
      assert.equal(wrap_after_first, coroutine.wrap)
      assert.equal(yieldto_after_first, coroutine.yieldto)
    end)


    it("leaves ordinary nested coroutine.resume/yield usage unaffected", function()
      yieldto.install()

      local inner = coroutine.create(function()
        local a, b = coroutine.yield("inner-yield-1", "inner-yield-2")
        return "inner-done", a, b
      end)

      local outer = coroutine.create(function()
        local ok1, y1, y2 = coroutine.resume(inner)
        assert.is_true(ok1)
        assert.equal("inner-yield-1", y1)
        assert.equal("inner-yield-2", y2)

        local ok2, done, a, b = coroutine.resume(inner, "resumed-a", "resumed-b")
        return ok2, done, a, b
      end)

      local ok, ok2, done, a, b = coroutine.resume(outer)
      assert.is_true(ok)
      assert.is_true(ok2)
      assert.equal("inner-done", done)
      assert.equal("resumed-a", a)
      assert.equal("resumed-b", b)
    end)


    it("leaves ordinary coroutine.wrap usage unaffected", function()
      yieldto.install()

      local gen = coroutine.wrap(function()
        local x = coroutine.yield(1)
        coroutine.yield(x + 1)
      end)

      assert.equal(1, gen())
      assert.equal(11, gen(10))
    end)


    it("leaves an unrelated coroutine.wrap error propagating as a hard error", function()
      yieldto.install()

      local gen = coroutine.wrap(function()
        error("boom")
      end)

      assert.has_error(function()
        gen()
      end)
    end)

  end)

end)
