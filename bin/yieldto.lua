#!/usr/bin/env lua

--- CLI application.
-- Description goes here.
-- @script yieldto
-- @usage
-- # start the application from a shell
-- yieldto --some --options=here

print("Welcome to the yieldto CLI, echoing arguments:")
for i, val in ipairs(arg) do
  print(i .. ":", val)
end
