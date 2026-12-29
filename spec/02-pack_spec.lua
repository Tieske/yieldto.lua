describe("yieldto", function()

  local yieldto


  before_each(function()
    _G._TEST = true
    package.loaded.yieldto = nil
    yieldto = require "yieldto"
  end)


  after_each(function()
    _G._TEST = nil
    package.loaded.yieldto = nil
  end)



  describe("_pack() and _unpack()", function()

    it("preserves a trailing nil", function()
      local t = yieldto._pack(1, 2, nil)
      assert.equals(3, t.n)
      local a, b, c = yieldto._unpack(t)
      assert.equals(1, a)
      assert.equals(2, b)
      assert.is_nil(c)
    end)


    it("preserves a nil in the middle", function()
      local t = yieldto._pack(1, nil, 3)
      assert.equals(3, t.n)
      local a, b, c = yieldto._unpack(t)
      assert.equals(1, a)
      assert.is_nil(b)
      assert.equals(3, c)
    end)


    it("round-trips zero arguments", function()
      local t = yieldto._pack()
      assert.equals(0, t.n)
      assert.equals(0, select("#", yieldto._unpack(t)))
    end)


    it("respects an unpack offset, counted from n rather than #t", function()
      local t = yieldto._pack(1, 2, 3, 4)
      local a, b = yieldto._unpack(t, 3)
      assert.equals(3, a)
      assert.equals(4, b)
      assert.equals(2, select("#", yieldto._unpack(t, 3)))
    end)


    it("falls back to # for a plain table without an n field", function()
      local t = { 1, 2, 3 }
      local a, b, c = yieldto._unpack(t)
      assert.equals(1, a)
      assert.equals(2, b)
      assert.equals(3, c)
      assert.equals(3, select("#", yieldto._unpack(t)))
    end)


    it("does not let n == 0 fall through to the #t fallback", function()
      local t = { n = 0, "leftover" }
      assert.equals(0, select("#", yieldto._unpack(t)))
    end)

  end)

end)
