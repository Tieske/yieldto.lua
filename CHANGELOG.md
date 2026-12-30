# CHANGELOG

## Versioning

This library is versioned based on Semantic Versioning ([SemVer](https://semver.org/)).

#### Version scoping

The scope of what is covered by the version number excludes:

- error messages; the text of the messages can change, unless specifically documented.

#### Releasing new versions

- create a release branch
- update the changelog below
- update version and copyright-years in `./LICENSE.md` and `./src/yieldto/init.lua` (in doc-comments
  header, and in module constants)
- create a new rockspec and update the version inside the new rockspec:<br/>
  `cp yieldto-scm-1.rockspec ./rockspecs/yieldto-X.Y.Z-1.rockspec`
- test: run `make test` and `make lint`
- clean and render the docs: run `make clean` and `make docs`
- commit the changes as `release X.Y.Z`
- push the commit, and create a release PR
- after merging tag the release commit with `X.Y.Z`
- upload to LuaRocks:<br/>
  `luarocks upload ./rockspecs/yieldto-X.Y.Z-1.rockspec --api-key=ABCDEFGH`
- test the newly created rock:<br/>
  `luarocks install yieldto`

## Version history

### Version 0.0.1, released 30-Dec-2026

- fix: `coroutine.close()` called with no arguments at all now closes the
  running coroutine on Lua 5.5+, instead of failing because the patched
  `close` passed an explicit `nil` to the real one
- fix: on Lua 5.4+, a `coroutine.wrap`'d function that errors now closes its
  coroutine before raising, exactly like stock `wrap` does -- previously the
  patched `wrap` skipped this, leaking locks or files held in a `<close>`
  variable, since the caller never gets a handle to the coroutine any other
  way to close it themselves
- fix: `coroutine.close` now cascades through a coroutine's own stacked
  children -- the ones it is itself relaying a `yieldto` call for -- closing
  them first, innermost first, instead of leaving them stuck forever
  reporting `"normal"` and refusing to resume or close. See
  `doc_topics/02-advanced.md`, section 2.1
- BREAKING: patch `coroutine.status` too, so a "stacked" coroutine (one
  currently relaying someone else's `yieldto` call upward, and not
  resumable by anyone) reports `"normal"`, matching what stock Lua itself
  reports for a coroutine that resumed another and is waiting on it,
  instead of `"suspended"`. Also make `coroutine.close`'s "stacked" guard
  raise a hard error instead of returning `false, err`, matching stock
  `close`'s own convention for this kind of state-precondition failure.
  `resume`'s and `wrap`'s "stacked" guards now also use the current
  build's own stock error message instead of a `yieldto`-specific one (not
  itself a breaking change -- see "Version scoping" above -- but worth
  noting since code may have matched on the old text)
- BREAKING: fix `coroutine.yieldto(target, ...)` so `target` itself is the
  coroutine that continues running (its pending `resume` call receives the
  values), instead of whoever resumed `target`. Code written against the
  initial implementation below that targeted a nested task now needs to
  target the coroutine the scheduler itself runs in instead -- see
  `doc_topics/02-advanced.md`, section 2.2
- initial implementation: `coroutine.yieldto(target, ...)`, with
  `coroutine.resume`/`coroutine.wrap`/`coroutine.close` patched in place to
  relay it transparently through nested coroutines
