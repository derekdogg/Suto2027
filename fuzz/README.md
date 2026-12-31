# Fuzzing Suto

`fuzz/fuzz.ps1` runs Lox programs from three sources in fresh TryRepro
processes:

- **Generated programs** (`fuzz/gen.ps1`), 60% of runs. These are valid by
  construction: variables are typed and declared before use, loops are
  bounded, arrays never go empty, and dictionaries keep the keys the program
  reads. So they get past the parser and exercise the VM, the GC, closures and
  upvalues, records, slices, for-in, `pcall`/`error`, string interpolation and
  fibers. There are two kinds:
  - **plain:** random statements and expressions.
  - **game:** a headless game loop. Entities are records in an array, moved by
    random physics rules. The loop checks collisions on every pair, spawns and
    despawns entities (rebuilding the list or removing in place), runs
    scheduler tasks that wait on frames, spawn and cancel, and draws on the
    off-screen canvas with odd coordinates, colours, blend modes, clip rects
    and camera offsets. It ends by checking an entity-count invariant and
    printing `canvasHash()`.
- **Corpus mutants.** The `.lox` files under `test/`, mutated by deleting,
  duplicating, swapping and splicing lines, swapping tokens, and substituting
  edge-case numbers and strings. Snippets aimed at the limits of a bytecode VM
  are mixed in: more than 255 locals, constants or parameters, deep nesting,
  long jumps, deep recursion and deep interpolation.
- **Call programs.** 20 to 40 native and built-in method calls with odd
  arguments, each wrapped in `pcall`.

`-Mode gen` or `-Mode mutate` runs only one of these; the default is `mix`.
At the end of a run, the fuzzer prints how each kind of program ended: OK,
compile error, runtime error or time-out. If a source mostly ends in compile
errors, it is only testing the parser.

A corpus mutant usually ends cleanly with OK, a compile error, a runtime error
or a halt; anything else is a **finding**. A generated program should always
end OK, so for those, a compile error, an uncaught runtime error or a time-out
is a finding too. It means either the generator or Suto is wrong.

| Kind | Meaning | Severity |
|---|---|---|
| `crash` | The process died without printing a result: stack overflow, access violation outside a handler, abort. | high |
| `assert` | An `Assert` or invariant check failed (checked build). | high |
| `host-exception` | A Delphi exception escaped to TryRepro's top level. | high for access violations and invalid pointers, else medium |
| `native-exception` | A native let a Delphi exception through (`... raised EConvertError`). Natives should report a clean runtime error instead. | high for access violations, else medium |
| `hang` | No result within the timeout, in a program with no loops, sleeps or fibers (or in any generated program). Timeouts in mutants that can loop are ignored, and so is a checked-build time-out that the release build finishes (counted as `SLOW-CHECKED`). | low |
| `wrong-result` | A generated program's own check failed (the game's entity count): the VM computed a wrong answer. | high |
| `rejected` | A generated program failed to compile. | medium |
| `uncaught` | A generated program stopped on a runtime error outside its `pcall`s. | medium |

## Running it

Build TryRepro first, as for the test suite (see the header of
`tools/TryRepro.dpr`). There are two builds:

- **release:** `Win64\Release\tryrepro\TryRepro.exe`, the build the test
  suite uses. It is fast, so it gets many runs per minute.
- **checked:** `Win64\Release\fuzz-checked\TryRepro.exe`. It is built with
  `-$C+` (assertions) and `-DDEBUG_ASSERT_INVARIANTS;DEBUG_STRESS_GC`, so the
  GC runs on every allocation and the VM checks its own invariants. It is
  about 10x slower, but it catches missing GC roots and corrupted state that
  the release build survives by luck. Good for overnight runs.

  ```powershell
  # from tools\, the same flags as the release build plus:
  dcc64 ... '-$C+' '-DDEBUG_ASSERT_INVARIANTS;DEBUG_STRESS_GC' `
    -E..\Win64\Release\fuzz-checked -N0..\Win64\Release\fuzz-checked\dcu TryRepro.dpr
  ```

Then, from the repo root (PowerShell 7):

```powershell
pwsh fuzz/fuzz.ps1                          # 10 minutes, release build
pwsh fuzz/fuzz.ps1 -Minutes 240 -Build checked
pwsh fuzz/fuzz.ps1 -Seed 1234               # repeat a run's mutations
pwsh fuzz/fuzz.ps1 -Replay                  # re-run every finding's repro
pwsh fuzz/fuzz.ps1 -Index                   # rebuild FINDINGS.md
```

Programs are written to `Win64\Release\fuzz-work\p<pid>` (git-ignored), one
folder per fuzzer process, so a release run and a checked run can go at once.
Each program runs with its folder as the working directory, and the folder is
removed at the end.

**Safety.** The corpus leaves out any test that uses files, processes, the
network, the clipboard, the environment, SQL, host-injected objects or
`require`. The mutators only insert tokens from that corpus and from a fixed
list of harmless names. Call programs only call natives with no side effects
outside the process, and generated programs use only the scheduler library and
the off-screen canvas. So no program can write files or start processes.

## Findings

Each distinct bug gets a folder, `fuzz/findings/<id>/`. The id is a hash of the
kind plus the error message with addresses, line numbers and other numbers
stripped out, so the same bug found again doesn't make a second folder:

- **`repro.lox`:** the mutant, minimized. Lines are removed in halving chunks,
  then single tokens, for as long as the same signature still appears (up to
  `-MinimizeBudget` runs, 300 by default). This is the file to debug with.
- **`original.lox`:** the mutant exactly as it was first found.
- **`info.json`:**
  - `status`: `open`, `fixed`, `wontfix` or `duplicate`, which you set.
  - `notes`: free text, which you fill in.
  - Set by the fuzzer: `severity`, `kind`, `message`, `signature`, `build`,
    the corpus file and the mutations that produced it, `firstSeen`,
    `lastSeen` and `hits` (how many times it has been seen).

`fuzz/FINDINGS.md` is the index, sorted by status, then severity, then hits.
It is rebuilt at the end of every run and by `-Index`.

## Coverage-guided fuzzing

On its own the fuzzer can't tell whether a program reached new code, so it
spends most runs where it has been before. The coverage build fixes that:

```powershell
pwsh fuzz/build-cov.ps1                # Win64\Release\fuzz-cov\TryRepro.exe
pwsh fuzz/fuzz.ps1 -Build cov -Minutes 60
pwsh fuzz/fuzz.ps1 -CovReport          # rewrite coverage.md only
pwsh fuzz/fuzz.ps1 -Build cov -CovReset   # start again from the tests
```

`build-cov.ps1` copies the compiler, VM, natives and graphics units and
puts a marker after every compiled `begin` (`begin CovHit[123] := 1;`, on
the same line, so line numbers in errors don't move). At exit the build
writes one byte per block to the file named by `SUTO_COV`. It runs the test
suite exactly as the release build does, about 12% slower.

With `-Build cov` the fuzzer:

1. **Measures the starting point** the first time: it runs every corpus test
   once. Tests that reach blocks no earlier test did start the *coverage
   corpus*.
2. **Keeps what's new.** After each run it merges the run's blocks into the
   total. A clean run that reached a block nothing had reached before joins
   the coverage corpus.
3. **Mutates from the coverage corpus** for half of the mutants, so programs
   that got somewhere new are the ones built on. Generated programs get 30% of
   runs instead of 60%.
4. **Remembers.** The total and the corpus are kept in
   `Win64\Release\fuzz-cov\state`, so coverage builds up over sessions. A
   rebuild that changes the block count measures again from the tests.

`coverage.md` (beside the exe) shows each unit's share, then every block no
run has reached: its routine, line and source. That list is the to-do list
for the fuzzer: each entry is code that no test, generated program or mutant
has run, so nothing has checked it. When an entry should be reachable, teach
the generator, the snippets or the argument pool to get there. The
`*_LONG` opcodes (a function with more than 255 constants) were the first
such gap; `gen.ps1` now pads some programs with 300 constants to reach them.

Some blocks can't be reached by design: invariant checks that only the
checked build calls, host-object injection, code that needs a window, and
natives the fuzzer never calls because they reach outside the process. They
are listed in `fuzz/coverage-ignore.txt` and left out of the "reachable"
share. Arity checks in fixed-arity natives are counted apart too: the VM
checks the count before the call, so they can't run.

A block is a `begin ... end`. A branch that is a single statement without
`begin` (`if x then Exit;`) is part of the block around it, so coverage is
by block, not by branch.

## The contract sweep

`fuzz/sweep.ps1` is the systematic counterpart to the call programs. The
fuzzer picks natives and arguments at random. The sweep calls every safe
native (the same list) with each of about 40 odd values in each argument
position, with an ordinary value in the other positions, plus every position
odd at once and each variadic native with 0 to 3 and 6 arguments. The odd
values include 0, -1, 1.5, 2^31, 2^32, 1e308, 5e-324, nan, ±inf, nil, a
100,000-byte string, invalid UTF-8, deep and self-containing arrays and
dictionaries, erroring and yielding callbacks, fibers, records and images.
That is about 50,000 calls, each inside `pcall`, batched 80 to a program, so
a run takes well under a minute.

```powershell
pwsh fuzz/sweep.ps1                     # every native, release build
pwsh fuzz/sweep.ps1 -Only '^(str|sub)'  # natives whose name matches
pwsh fuzz/sweep.ps1 -Build checked
```

A problem is a leaked Delphi exception (`raised E...`), a call slower than
`-SlowMs`, or a crash or hang, which the sweep pins to one call by re-running
the batch one call at a time. Problems go to `Win64\Release\sweep\report.md`.
Every call's result goes to `results.tsv` beside it, which is where the quiet
bugs show up: a call that *returned* when it should have failed, such as
`arrayGet(a, 0/0)` reading `a[0]`. The sweep can't judge those on its own, so
read the table for odd numbers accepted where an index, count or size was
wanted.

## Circling back: fixing a finding

1. Pick an open finding from `FINDINGS.md`. Run its `repro.lox` with the build
   named in `info.json` and debug it.
2. Fix the bug. Then add a regression test to `test/fuzz/`: the repro, with an
   `// expect` or `// expect runtime error:` line for the behaviour you want
   now.
3. Set `"status": "fixed"` in `info.json`, and note the commit or PR in
   `notes`.
4. Run `pwsh fuzz/fuzz.ps1 -Replay`. It shows, for every finding, whether it
   still reproduces, no longer reproduces, or now fails in a different way.

If a fixed finding is seen again in a later run, the fuzzer reopens it and
says so in `notes`.
