# Suto — A Lox Dialect in Delphi Pascal

**Suto** is a bytecode-interpreted, garbage-collected, NaN-boxed dialect of Bob Nystrom's [Lox](https://craftinginterpreters.com/) language, implemented in Delphi Pascal and extended with a 2D game engine, an audio engine, fibers, modules, records, file I/O, HTTP and SQL. The syntax is Lox; the runtime, extensions, and native surface are ours.

The VM follows Bob's [Crafting Interpreters](https://craftinginterpreters.com/) (Chapters 14–26) and then keeps going: a sample-accurate audio engine with instruments, a mixer and effects; modules and libraries (`require`); a command-line runner and a game window; and a VS Code extension with errors as you type, completion and navigation.

## Why "Suto"?

*Suto* (Tongan) — to hitch a ride; a freeloader; someone who tags along without contributing. Used affectionately among friends: *"Oi, suto!"*

This project is a **suto** on Bob's work. Every core concept in the VM — the scanner, the Pratt parser, the bytecode chunk, the stack machine, the closure representation, the mark-sweep GC, the hash table — came from *Crafting Interpreters*. We took the ride. The extensions on top (records, arrays, dictionaries, NaN boxing, game engine, RTTI injection, event dispatcher, SQL) are ours, but the frame they hang on is Bob's.

The name is chosen with the same tone the word carries in Tongan: half acknowledgement, half self-mockery, and above all a nod of respect to whoever's doing the driving. Nystrom's book is one of the most generous gifts to hobby language design in the last decade. Naming the language *Suto* is us tipping our cap.

## Getting started

You need **Windows** and **Delphi / RAD Studio 12** (the Win64 compiler; the scripts assume `C:\Delphi\23.0`, pass `-Delphi` for another folder). Everything else comes with Delphi: there are no third-party libraries to install. PowerShell 7 (`pwsh`) runs the scripts.

```powershell
pwsh -File cli\build.ps1        # Win64\Release\SutoCli.exe     runs scripts in a terminal
pwsh -File runner\build.ps1     # Win64\Release\SutoRunner.exe  runs games and anything with a window
```

```powershell
Win64\Release\SutoCli.exe script.lox            # run
Win64\Release\SutoCli.exe --check script.lox    # compile only
Win64\Release\SutoRunner.exe game.lox           # run in a window
```

Errors go to stderr as `file(line): error: message`. The exit code is 0 for success, 65 for a compile error and 70 for a runtime error.

### VS Code

The extension is the way to write Suto: errors as you type, completion, hover, navigation and `Ctrl+F5` to run, with games opening in their own window. It needs Node.js to build:

```powershell
cd vscode\suto-lox
npm ci
npm run package
code --install-extension suto-0.2.1.vsix
```

See [vscode/suto-lox/README.md](vscode/suto-lox/README.md).

## A taste

```lox
record Point(x, y);

fun describe(p) { return "(${p.x}, ${p.y})"; }

var points = [Point(1, 2), Point(3, 4)];
for (p in points) print describe(p);

var sched = require("scheduler");
sched.spawn(fun() {
  for (i in 1..3) { print "tick ${i}"; sched.sleep(0.5); }
});
sched.run();
```

## Samples

| Sample | What it shows | Run with |
|---|---|---|
| [cheatsheet.lox](samples/cheatsheet.lox) | The language in one runnable file, with the expected output beside each line. Start here. | SutoCli |
| [boids.lox](samples/boids.lox) | A flock that steers itself and avoids your mouse | SutoRunner |
| [scheduler_boss.lox](samples/scheduler_boss.lox) | A boss fight written as one script that reads top to bottom, on fibers | SutoRunner |
| [prism_pop.lox](samples/prism_pop.lox) | A complete match-three game: graphics, music and the scheduler together | SutoRunner |
| [groove.lox](samples/groove.lox) | A song in about 100 lines: patterns, effects and mixing | SutoCli |
| [keyboard.lox](samples/keyboard.lox) | Play the computer keyboard like a piano, with an echo game | SutoRunner |
| [intern_table_observer.lox](samples/intern_table_observer.lox) | The VM's string table growing, filling with tombstones and cleaning up | SutoCli |

## Features

### Language & VM

- **Scanner & Compiler** — Single-pass Pratt parser compiling to bytecode
- **Virtual Machine** — Stack-based VM with call frames, closures, and upvalues
- **NaN Boxing** — `TValue = UInt64`; doubles stored as raw IEEE-754 bits, non-number values encoded as quiet NaN payloads. Canonicalizes NaN inputs via `CANON_NAN` to prevent tag-space collisions. ~2.6× faster than tagged-union on fib(40).
- **Garbage Collection** — Mark-sweep GC with tricolor marking and gray stack worklist
- **String Interning** — Hash table with weak references for automatic deduplication
- **Dynamic Stack** — Growable value stack (starts at 256 slots, grows to 65 536) with automatic frame/upvalue pointer rebasing after realloc
- **Arrays** — Dynamic arrays with literal syntax (`[1, 2, 3]`), subscript get/set (`arr[i]`), plus native functions (`newArray`, `arrayPush`, `arrayPop`, `arrayGet`, `arraySet`, `arrayLen`, `arrayRemove`)
- **Dictionaries** — Hash-table dictionaries with generalized keys (any hashable TValue), Swift-style literal syntax (`[:]`, `["key": val]`), subscript get/set, PascalCase method API (Set, Get, Has, Delete, Keys, Values, Size), linear probing with tombstones, 75% load factor, bounded probing, GC-integrated
- **Records** — Immutable-structure value types via `record Name(field1, field2);` syntax with dot access and field mutation
- **Native Objects** — Inject Delphi classes as GC-tracked Lox objects with automatic RTTI-based property and method dispatch
- **RTTI Injection** — Any Delphi `TObject` descendant can be injected into a Lox script via `InjectObject()`; published properties and methods are automatically accessible without wrapper code. Supports nested objects, object-typed method arguments, sets, dynamic arrays, property mutation, method invocation with marshaling between Lox and Delphi types. Denylist prevents scripts from calling `Free`/`Destroy` and other lifecycle methods.
- **Methods on Arrays and Strings** — `a.Push(x)`, `a.Length()`, `a.Join(", ")`, `s.Upper()`, `s.Trim().Split(" ")`, `s.IndexOf("x")`... alongside the dictionary methods (`d.Has(k)`, `d.Keys()`). Each calls the matching native (`arrayPush(a, x)`, `upper(s)`), which still works as a function. Searching and editing: `s.Contains(x)`, `s.StartsWith(p)`, `s.EndsWith(p)`, `s.Replace(old, new)`, `s.Repeat(n)`; `a.Contains(x)`, `a.IndexOf(x)`, `a.Insert(i, x)`, `a.Clear()`, and in-place `a.Reverse()` and `a.Sort()` (all numbers or all strings)
- **for-in Loops and Ranges** — `for (x in items)` loops over an array's elements, a dictionary's keys or a string's characters (whole UTF-8 characters, so `"café"` gives four); `for (i in 1..10)` counts 1 to 10 and `for (i in 0...n)` stops before `n`. A range compiles to a plain numeric loop (no allocation, bounds evaluated once); `var` before the name is optional; each iteration gets a fresh variable, so closures capture that iteration's value
- **Slicing and Negative Indices** — `a[-1]` is the last element (and `a[-1] = x` sets it); `a[1..3]` and `a[1...3]` copy a range of an array into a new one, and `s[0..4]` takes part of a string. Bounds may be negative (`a[1..-1]` drops the first element); `s[i]` gives a one-byte string. Strings index by byte, like `charAt` and `Length()`. An index, slice bound or count must be a whole number: `a[1.5]`, `a[0/0]` and `"ab".Repeat(2.5)` are runtime errors, in the operators and the natives alike (use `floor()`)
- **Task Scheduler** — `lib/scheduler.lox` runs cooperative tasks on fibers: `sched.spawn(fn)`, then `sched.sleep(0.5)`, `sched.yield()`, `sched.waitFor(task)` inside a task, plus `after`/`every` timers. Console scripts call `sched.run()`; games call `sched.tick()` once per frame, so a boss pattern or cutscene is one function that reads top to bottom. HTTP doesn't block other tasks: `http.getAsync(url)` (or `httpStart` + `sched.await`) suspends only the task that asked, so a script can have many requests in flight
- **String Interpolation** — `"score: ${score} of ${max}"` inserts any expression's text (as `str()` gives it); `${...}` can hold calls, literals and nested interpolated strings, and `\${` gives a literal `${`
- **Anonymous and Arrow Functions** — First-class functions: `fun(params) { body }`, or the short forms `x => x * 2`, `(a, b) => a + b` and `() => { ... }`, usable anywhere an expression is valid — assigned to variables, passed as arguments, returned from functions, or immediately invoked
- **Callbacks** — `InvokeCallback` re-entrant VM dispatch allowing Delphi natives to call Lox closures; `callWith(fn, arg)` and `invoke(fn, ...)` variadic natives for host-to-script function invocation
- **Error Recovery** — `tryCatch(body, handler)` runs a protected call: body's return value on success, `handler(err)`'s on a runtime error, with the VM rewound to the call point (`err` is a dictionary with `message`/`line`). `pcall(body)` is the Lua-style flavour returning `{ok, value}` / `{ok, error}`. Running out of call frames (stack overflow) is caught like any other runtime error; `abort()`, a full value stack and host exceptions are never catchable. Nested-callback depth is capped (`MAX_RUN_DEPTH`) so runaway nesting fails as a clean catchable error instead of exhausting the host stack

### Performance Optimizations

- **NaN Boxing** — Eliminates heap-allocated tagged unions; all values fit in a single 8-byte register
- **Peephole Optimizations** — Fused opcodes: `OP_JUMP_IF_FALSE_POP` (fused test+pop), `OP_LESS_JUMP_IF_FALSE` (fused comparison+branch for `for` loops), `OP_POP_N` (bulk pop)
- **Fast Local Slots** — `OP_GET_LOCAL_0..7` / `OP_SET_LOCAL_0..7` encode slot index in the opcode itself, saving 1 bytecode byte and 1 dispatch per access
- **Inline Fast Paths** — `pushStack` / `popStack` / `peekStack` are `inline` with cold-path delegation for stack growth
- **NaN Canonicalization** — `CreateNumber` uses `Move()` (not pointer punning) for aliasing-safe bit conversion; NaN payloads that collide with tag space are canonicalized to `CANON_NAN`

### 2D Game Engine

- **Software-rendered canvas** — 320×240 logical resolution (configurable), auto-scaled with letterboxing, double-buffered
- **Sprites** — Create from pixel arrays, PNG files, PNG regions, or palette indices; draw, scale, rotate, flip; automatic sprite sheet slicing
- **Tilemaps** — Create tile grids from sprite sheets; set/get individual tiles; draw with camera offset
- **Surfaces** — Off-screen render targets for compositing
- **Camera** — Global camera offset for scrolling
- **Input** — `keyHeld()`, `keyPressed()`, `mouseX/Y()`, `mouseDown()`, `mouseClicked()` — edge-triggered per frame
- **Sound** — the [audio engine](#audio-engine) below; the original 4-channel synthesizer (`playTone`, `playSequence`, `synthNoteOn`...) is still available
- **Game Loop** — `processMessages()` pumps the Windows message queue mid-script; scripts run as cooperative game loops with event polling
- **Event Engine** — Decoupled `TLoxEventEngine` with callback-driven input: `onKeyPressed`, `onKeyReleased`, `onKeyHeld`, `onMouseDown`, `onMouseUp` callbacks invoked per-frame via `processEvents()`; held-key tracking with snapshot-based dispatch to prevent re-entrancy crashes

### Audio Engine

A standalone engine in `Audio\` (natives prefixed `au`), live through WASAPI or rendered offline to WAV, every event landing on its exact sample.

- **Instruments** — subtractive (up to 3 band-limited oscillators, 7-voice unison), 4-operator FM (8 algorithms) and a plucked string (extended Karplus-Strong, in tune to 0.1 cent); a resonant filter with its own envelope, two LFOs, mono/legato with glide, per-instrument polyphony, bends with `auSet`
- **Music** — a tempo map in beats, patterns the engine plays itself (swing, transpose, loops), callbacks on beats, and `lib\audio.lox` for scales, chords, drum grids, arpeggios and songs
- **Mixer** — 15 buses plus the master, sends, ramped gain/pan/mute, meters; effects: reverb (8-line FDN), delay (tempo-synced, ping-pong), chorus, compressor (with sidechain ducking), EQ, filter, and drive (soft/hard/tube clipping with anti-aliasing and a speaker cabinet)

### Libraries, files, HTTP and SQL

- **Modules:** `require("x")` loads a module once and returns its top-level names. It looks beside the script, then in `SUTO_LIB`, then in a `lib` folder near the exe. The bundled libraries are listed in [lib/README.md](lib/README.md).
- **Files:** read, write, tail and CSV files. Scripts can't start other programs.
- **HTTP:** `httpRequest`, or `httpStart` to keep other tasks running while you wait.
- **SQL Server:** `sqlConnect`, `sqlQuery`, `sqlQueryParams` and more, through FireDAC.

There are about 360 native functions. The VS Code extension documents them as you type; the full list is in `vscode/suto-lox/natives.json`.

## Project structure

| Path | What it is |
|---|---|
| `Core/` | `Suto.pas`: scanner, compiler, VM and garbage collector |
| `Natives/` | Native functions, one unit per area |
| `Graphics/` | Software renderer (`Gfx*.pas`) and canvas |
| `Game/` | The game window, input events and in-canvas widgets |
| `Audio/` | The audio engine, and the original 4-channel synthesizer (`LoxSound.pas`) |
| `cli/`, `runner/` | SutoCli and SutoRunner |
| `lib/` | Libraries written in Suto |
| `vscode/suto-lox/` | The VS Code extension |
| `test/`, `tools/` | Tests and what runs them |
| `fuzz/` | The fuzzer and its findings |
| `samples/` | A few programs worth reading (see [Samples](#samples)) |

## NaN Boxing

All Lox values are represented as a single `UInt64` (`TValue`):

| Value Type | Encoding |
|-----------|----------|
| Number | Raw IEEE-754 double bits (passes `(bits and QNAN) <> QNAN`) |
| Nil | `QNAN or 1` (`$7FFC000000000001`) |
| False | `QNAN or 2` (`$7FFC000000000002`) |
| True | `QNAN or 3` (`$7FFC000000000003`) |
| Object | `SIGN_BIT or QNAN or pointer` (lower 48 bits) |

Safety measures:
- **NaN Canonicalization** — `CreateNumber` detects NaN payloads that collide with tag space and maps them to `CANON_NAN` ($7FF8000000000000)
- **Pointer Validation** — `CreateObject` raises `ELoxRuntimeError` at runtime if a pointer has bits in the tag region (detects platform incompatibility)
- **Aliasing-safe conversion** — `Move()` used instead of pointer type-punning for Double↔UInt64 bit conversion

## Testing

```powershell
pwsh -File cli\build.ps1; pwsh -File tools\build.ps1    # once, and after changing the sources
pwsh -File tools\run-tests.ps1                          # every .lox test
pwsh -File tools\run-tests.ps1 -Filter string,array     # some folders
pwsh -File tools\audio-test.ps1                         # the audio engine's numerical checks
pwsh -File fuzz\fuzz.ps1 -Minutes 10                    # look for crashes (see fuzz/README.md)
```

`npm test` in `vscode\suto-lox` tests the extension. The tests include the official *Crafting Interpreters* suite, except for classes, which Suto leaves out.

## License

[MIT](LICENSE). The language and the design of the VM come from Bob Nystrom's *Crafting Interpreters*. `test/json/suite` is from [JSONTestSuite](https://github.com/nst/JSONTestSuite) (MIT, see its own licence file).