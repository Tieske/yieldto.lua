unused_args     = false
redefined       = false
max_line_length = 100

globals = {
    -- this library's whole purpose is patching these in place, and adding
    -- coroutine.yieldto as a new field
    "coroutine.resume",
    "coroutine.wrap",
    "coroutine.close",
    "coroutine.status",
    "coroutine.yieldto",
}

not_globals = {
    -- deprecated Lua 5.0 functions
    "string.len",
    "table.getn",
}

include_files = {
  "**/*.lua",
  "**/*.rockspec",
  ".busted",
  ".luacheckrc",
}

files["spec/**/*.lua"] = {
    std = "+busted",
}

exclude_files = {
    -- The Github Actions Lua Environment
    ".lua",
    ".luarocks",
    ".install",
}

