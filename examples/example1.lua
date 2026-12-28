-- Minimal fake "scheduler" driving a 3-level nested coroutine chain,
-- demonstrating the fix this library provides: H's own nested
-- coroutine.resume(P) call never sees any of this happening -- it's
-- ordinary, unmodified application code.

local yieldto = require "yieldto"
yieldto.install()

-- The scheduler runs directly in main here (no dispatcher coroutine of
-- its own), so that's the target Q needs to reach.
local scheduler = coroutine.running()

local H, P, Q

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
  local reply = coroutine.yieldto(scheduler, "GET /")
  print("Q received reply:", reply)
  return "done"
end)

-- The scheduler loop: resume H, and whenever it "yields" a request
-- (delivered here transparently by yieldto, exactly as if H itself had
-- produced it directly), fake doing the I/O and resume again with a
-- result.
local ok, value = coroutine.resume(H)
while ok and coroutine.status(H) ~= "dead" do
  print("scheduler got request:", value)
  value = "200 OK"
  ok, value = coroutine.resume(H, value)
end

print("H finished with:", ok, value)
