describe("yieldto", function()

  local yieldto


  before_each(function()
    yieldto = require "yieldto"
  end)


  it("loads the module", function()
    assert.is.table(yieldto)
  end)


  it("exposes version metadata", function()
    assert.is.string(yieldto._VERSION)
    assert.is.string(yieldto._COPYRIGHT)
    assert.is.string(yieldto._DESCRIPTION)
  end)


  it("exposes an install function", function()
    assert.is_function(yieldto.install)
  end)

end)
