-- Same nested H -> P -> Q coroutine chain as example1.lua, but with a
-- real Copas scheduler: H is now a Copas task, and Q needs to reach it
-- (not just its own direct resumer P) to deliver its request.
--
-- Requires Copas: `luarocks install copas`.
--
-- `require("yieldto")` is wrapped in a pcall: application code that
-- only benefits from yieldto, rather than depending on it outright,
-- can install it when available and fall back when it isn't. Run this
-- example as-is to see the relay work; comment out the `pcall` call
-- below (or otherwise make yieldto unavailable) to see Q's request
-- never reach H at all.

pcall(function()
  require("yieldto").install()
end)

local copas = require "copas"

copas.addthread(function()
  -- H itself, the task Copas resumes directly: the ancestor Q needs to
  -- reach, two levels down, to deliver its request as if it had come
  -- straight from P.
  local target = coroutine.running()
  local P, Q

  P = coroutine.create(function()
    local ok, err = coroutine.resume(Q)
    if not ok then
      error(err, 0)
    end
    return err
  end)

  Q = coroutine.create(function()
    if coroutine.yieldto then
      return coroutine.yieldto(target, "GET /")
    end
    -- No yieldto: an ordinary yield only ever reaches P's own
    -- coroutine.resume(Q) call above, never H. P mistakes the request
    -- for Q's final answer and returns it immediately, so H never
    -- gets a request to respond to at all.
    return coroutine.yield("GET /")
  end)

  local ok, value = coroutine.resume(P)
  while ok and coroutine.status(P) ~= "dead" do
    print("H got request:", value)
    copas.pause() -- a real, scheduler-driven pause between request and response
    value = "200 OK"
    ok, value = coroutine.resume(P, value)
  end

  print("H finished with:", ok, value)
  assert(ok and value == "200 OK",
    "expected the real response relayed through the scheduler, got: " .. tostring(value))
end)

copas.loop()
