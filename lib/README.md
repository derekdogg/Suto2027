# Suto library

Modules written in Suto that any script can load by name:

```lox
var JSON = require("json");
```

`require` looks for a module next to the script that asks for it first, then
in the library folders: each folder in the `SUTO_LIB` environment variable
(`;` separated), then a `lib` folder beside the Suto exe, one level up, or
two levels up (so a build in `Win64\Release` finds this folder).

| Module | What it does |
|---|---|
| `json.lox` | Parse and write JSON (RFC 8259): `JSON.parse(text)`, `JSON.stringify(value)`, `JSON.pretty(value)`, `JSON.stringifyWith(value, options)`. Tested by `test/json`, including JSONTestSuite. |
| `scheduler.lox` | Cooperative tasks on fibers: `spawn(fn)`, and inside a task `sleep(s)`, `yield()`, `waitFrames(n)`, `waitUntil(fn)`, `waitFor(task)`, `await(handle)` for I/O handles such as `httpStart`; timers `after(s, fn)` and `every(s, fn)`; `cancel`, `isDone`, `result`, `count`. Drive it with `run()`, or `tick()` once per frame. Tested by `test/scheduler`. |
| `http.lox` | HTTP(S) on top of the `httpRequest(options)` native: `http.get(url)`, `http.post(url, body, contentType)`, `http.getJson(url)`, `http.postJson(url, value)`, `http.sendJson(method, url, value)`, `http.request(options)`, all blocking; and `http.requestAsync(options)`, `http.getAsync(url)`, `http.postAsync(url, body, contentType)`, which inside a `scheduler.lox` task wait without holding up other tasks (a request with no response returns `"ok": false` and an `"error"` instead of raising). See the headers of `http.lox` and `Natives/HttpNatives.pas`. Tested by `test/http` against a local server (`testHttpServerStart()`). |
| `git.lox` | Read-only git helpers over the git command line (needs git on PATH and the `execResult` native): `git.branches(repo)`, `git.status(repo)`, `git.remoteBranches(repo, limit)`, `git.mergedInto(repo, target)`, `git.history(repo, range, limit)`, `git.defaultBranch(repo)`, `git.fetch(repo)`, `git.run(repo, args)`. |
| `audio.lox` | Music helpers for the `au*` audio engine: `scale`, `degree`, `chord`, `invert`, step grids (`steps`, `grid`, `drums`), `arp` and `playSong`, with `...With` forms that take settings. Builds notes and patterns for `auPattern`/`auPlayPattern`. See the header of the file. Tested by `test/audio/music_lib.lox`. |
| `table.lox` | Aligned plain-text columns: `table.format(headers, rows)`, `table.clip(s, max)`, `table.pad(s, n)`, `table.width(s)` (counts code points, not bytes). |

The header of each file has the details.
