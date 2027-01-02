# Suto for VS Code

Edit and run Suto `.lox` scripts in VS Code.

- **Highlighting:** keywords, strings (with `\n` and `""` escapes, bad escapes marked, and the code inside `${...}` interpolations highlighted as code), hex and decimal numbers, `//` and `/* */` comments, function and record declarations with their parameters and fields, arrow functions, member calls such as `d.Has(k)`, and every Suto native, highlighted as a builtin.
- **Editing:** bracket matching, auto-closing, comment toggling (`Ctrl+/`), indentation, and `// region` folding.
- **Snippets:** `fun`, `funa`, `arrow`, `var`, `if`, `ife`, `while`, `for`, `foreach` (for-in over an array), `forkeys` (for-in over a dictionary), `forrange`, `record`, `require`, `pcall`, `trycatch`, `print`.
- **Errors as you type**: the file is compiled (without running) a moment after you stop typing, using the real compiler, so every syntax error a run would hit is underlined straight away and listed in **Problems**. The token the compiler stopped at is underlined.
- **Undefined names**: Lox looks global names up as each line runs, so the compiler accepts `foo();` even when nothing called `foo` exists. The extension checks every name against the declarations it can see (locals, parameters, top-level functions and variables, records, classes and methods), the natives and the global constants (`pi`, `WAVE_SAW`...), and underlines the rest with a warning. Other runtime errors still only show when the script runs. Each `require`d module has its own globals, so a name defined only in a module is reported in the script that uses it without the module's prefix.
- **Completion** for every native (with its arguments as placeholders and its docs), keywords, functions, records and variables declared in the file, dictionary methods after `d.`, and the functions of a `require`d module after its name (`JSON.`).
- **Hover** on a native, a module function or one of your own declarations shows its signature and docs; **signature help** shows the parameters while you type a call.
- **Go to definition** (`F12`, or `Ctrl`+click) on a name jumps to its declaration: the right one for its scope (a parameter, a local in a block or `for` loop, or a top-level name), a function in a `require`d module (`JSON.parse`), the module file from its `require("...")` path, or a native's Pascal implementation when `SutoCli.exe` sits in a Suto build tree.
- **Methods on arrays and strings:** after `.`, completion offers the methods of the receiver (a string, array or dictionary literal, or a variable declared as one; all of them when it isn't plain), with hover and signature help from the matching native's docs.
- **for-in loops:** the loop variable of `for (x in items)` is a declaration (go to definition, references, no undefined-name warning), and `in`, `..` and `...` are highlighted.
- **Interpolated strings:** names inside `${...}` get completion, hover, go to definition, references and undefined-name warnings like any other code.
- **Find All References** (`Shift+F12`) and highlighting of the name under the cursor, within the file.
- **Outline** (Explorer's Outline panel, `Ctrl+Shift+O`, breadcrumbs): functions with their nested functions, records with their fields, and top-level variables.
- `require("...")` paths are links to the module file.
- **Run File** (`Ctrl+F5`, or the ▶ button on the editor title bar) saves the file and runs it. Output streams into the **Suto** output panel as it happens; errors show up in **Problems** and as squiggles on the line, including errors in a `require`d module. **Stop** (`Shift+F5` or the status bar item) ends the script.
- **Game window:** a script that calls a graphics, widget, event or sound function runs in `SutoRunner.exe`, a plain game window; everything else runs in `SutoCli.exe`. **Run File in Game Window** and **Run File in Console** (▶ menu, editor and explorer context menus) choose explicitly. `print` output and errors come back to VS Code either way, and closing the game window ends the run.

## Colours

The extension sets its own colours for `.lox` code, with one palette for dark themes (any theme whose name contains "Dark") and one for light themes. It only colours Suto scopes (`*.suto`), so your theme still applies everywhere else.

| Element | Dark theme colour |
|---|---|
| `if` `else` `while` `for` | pink, bold |
| `return` | pink, bold italic |
| `var` `fun` `record` | blue, bold |
| `print` | orange, bold |
| `=>` | magenta, bold |
| Function names where they are declared | gold, bold |
| Calls | yellow |
| Native builtins | teal, italic |
| Method calls such as `.Has(` | amber |
| Record types | cyan, bold |
| Parameters | orange, italic |
| Properties | sky blue |
| Variables where they are declared | lime |
| Strings | green |
| Escapes in strings | bright cyan, bold |
| Bad escapes | red, underlined |
| Numbers | coral |
| `true` `false` `nil` | violet, bold |
| Operators | cyan |
| Punctuation | grey |
| Comments | grey-blue, italic |

To change one, add a rule for its scope to `editor.tokenColorCustomizations` in your settings. The scope names are in `package.json` under `configurationDefaults`. A user setting for `editor.tokenColorCustomizations` replaces these defaults for the theme it targets, so copy across any rules you want to keep.

## Setup

1. Build Suto from the root of the repository:

   ```powershell
   pwsh -File cli\build.ps1            # writes Win64\Release\SutoCli.exe
   pwsh -File runner\build.ps1         # writes Win64\Release\SutoRunner.exe (for games)
   ```

2. Build and install the extension:

   ```powershell
   cd vscode\suto-lox
   npm ci
   npm run package                     # writes suto-0.2.2.vsix
   code --install-extension suto-0.2.2.vsix
   ```

   Or use **Extensions: Install from VSIX...** in VS Code. Only one Suto extension can be active at a time, so uninstall any older one first.

The extension finds `SutoCli.exe` by looking for `Win64\Release\SutoCli.exe` in every folder above the script (nearest first), then in each workspace folder, then on `PATH`. So with two copies of Suto in one workspace, each one's scripts run on its own build. Set `suto.executablePath` to use a different copy.
## Settings

| Setting | Default | |
|---|---|---|
| `suto.executablePath` | empty | Path to `SutoCli.exe`. Supports `${workspaceFolder}`, `${userHome}` and `${env:NAME}`. |
| `suto.saveBeforeRun` | `true` | Save the file before running it. |
| `suto.clearOutputBeforeRun` | `true` | Clear the output panel at the start of each run. |
| `suto.libraryPath` | `[]` | Extra folders for `require()`, passed to the script as `SUTO_LIB`. |
| `suto.runIn` | `auto` | Where Run File runs: `auto` (the game window for scripts that need one, SutoCli otherwise), `console` or `window`. |
| `suto.runnerPath` | empty | Path to `SutoRunner.exe`. Empty: beside `SutoCli.exe`, then the same search as `SutoCli.exe`. |
| `suto.checkOnType` | `true` | Compile files as you type and show their errors, and warn about undefined names. |
| `suto.checkDelayMs` | `400` | Pause after the last keystroke before checking, in milliseconds. |

To run scripts as a VS Code task, use the `$suto` problem matcher:

```json
{
  "label": "Run Suto script",
  "type": "process",
  "command": "${workspaceFolder}/Win64/Release/SutoCli.exe",
  "args": ["${file}"],
  "problemMatcher": "$suto"
}
```

## Limits

- **Errors inside module functions:** a runtime error raised inside a function from a `require`d module is reported against the main script, at the module's line number. The interpreter doesn't record which file a function came from. Compile errors in modules do name the module's file.
- **References are per file:** Find All References and highlighting cover the current file. Uses of a module's function from other files are not found.
- **No input:** scripts get no standard input, so anything that prompts fails instead of waiting.

## Development

- `npm test` tokenises `test/sample.lox` and compares the result with `test/sample.lox.snap` (after an intended grammar change, run `npm run test:update` and review the snapshot diff), then runs `test/parser.test.js`: scopes, name resolution and declarations, plus a pass over every `.lox` file in the repository.
- `npm run natives` regenerates `natives.json` (completion and hover data) and the grammar's builtin list from the `defineNative` calls in the Pascal sources. A native's docs are the comment above its Pascal function; `natives-docs.json` supplies docs for natives that have none. Run it after adding, renaming or documenting natives.
