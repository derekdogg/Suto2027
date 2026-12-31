// Suto (Lox) for VS Code: the Run File, Run File in Game Window, Run File in
// Console and Stop commands. Errors as you type, completion, hover, navigation
// and the outline are in language.js.
//
// Runs the active .lox file with SutoCli.exe (cli/SutoCli.dpr), or, when the
// script calls natives that need a window (graphics, events, sound), in a game
// window with SutoRunner.exe (file --exit --stdio).
// Either way the output streams into the "Suto" output panel and the error
// lines ("C:\path\file.lox(12): error: message") become Problems entries.
// Plain JavaScript with no dependencies, so there is no build step.

const vscode = require('vscode');
const cp = require('child_process');
const fs = require('fs');
const path = require('path');
const language = require('./language');

const EXE_NAME = 'SutoCli.exe';
const RUNNER_NAME = 'SutoRunner.exe';
const ERROR_LINE = /^(.*)\((\d+)\): (error|warning): (.*)$/;

let output;
let diagnostics;
let statusItem;
let current = null;   // { child, file, started, stopped }

function activate(context) {
  output = vscode.window.createOutputChannel('Suto');
  diagnostics = vscode.languages.createDiagnosticCollection('suto');
  statusItem = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 50);
  statusItem.command = 'suto.stop';
  statusItem.tooltip = 'Stop the running Suto script';

  context.subscriptions.push(
    output, diagnostics, statusItem,
    vscode.commands.registerCommand('suto.runFile', uri => runFile(uri, null)),
    vscode.commands.registerCommand('suto.runFileInConsole', uri => runFile(uri, 'console')),
    vscode.commands.registerCommand('suto.runFileInWindow', uri => runFile(uri, 'window')),
    vscode.commands.registerCommand('suto.stop', stop),
    // A file's errors are stale once it is edited.
    vscode.workspace.onDidChangeTextDocument(e => {
      if (e.contentChanges.length > 0 && diagnostics.has(e.document.uri)) diagnostics.delete(e.document.uri);
    })
  );
  setRunning(false);
  language.activate(context, { findExecutable });
}

function deactivate() {
  if (current) killTree(current.child);
}

// --- Finding SutoCli.exe -----------------------------------------------------

function findExecutable(scriptPath) {
  return findBuildExe(scriptPath, 'executablePath', EXE_NAME);
}

// The game runner: suto.runnerPath, else beside SutoCli.exe, else the same search.
function findRunner(scriptPath) {
  return findBesideCli(scriptPath, 'runnerPath', RUNNER_NAME);
}

function findBesideCli(scriptPath, setting, exeName) {
  const configured = vscode.workspace.getConfiguration('suto').get(setting, '').trim();
  if (!configured) {
    const cli = findExecutable(scriptPath);
    if (cli && !cli.missing && fs.existsSync(path.join(path.dirname(cli), exeName))) return path.join(path.dirname(cli), exeName);
  }
  return findBuildExe(scriptPath, setting, exeName);
}

// What runs a window script: { exe } or { error }.
function findGameHost(scriptPath) {
  const exe = findRunner(scriptPath);
  if (exe && !exe.missing) return { exe };
  return { error: exe ? 'suto.runnerPath points at ' + exe.missing + ', which does not exist.'
    : RUNNER_NAME + ' was not found. Build it with runner\\build.ps1 in the Suto repository, or set suto.runnerPath.' };
}

function findBuildExe(scriptPath, setting, exeName) {
  const configured = vscode.workspace.getConfiguration('suto').get(setting, '').trim();
  if (configured) {
    const resolved = resolveVariables(configured);
    return fs.existsSync(resolved) ? resolved : { missing: resolved };
  }

  const candidates = [];
  for (const folder of vscode.workspace.workspaceFolders || []) {
    candidates.push(path.join(folder.uri.fsPath, 'Win64', 'Release', exeName));
  }
  // Walk up from the script: finds the repo's build when the script lives in
  // the Suto repository but the workspace is somewhere else.
  let dir = path.dirname(scriptPath);
  for (;;) {
    candidates.push(path.join(dir, 'Win64', 'Release', exeName));
    const parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  for (const c of candidates) if (fs.existsSync(c)) return c;

  for (const p of (process.env.PATH || '').split(path.delimiter)) {
    if (p && fs.existsSync(path.join(p, exeName))) return path.join(p, exeName);
  }
  return null;
}

function resolveVariables(value) {
  const folder = (vscode.workspace.workspaceFolders || [])[0];
  return value
    .replace(/\$\{workspaceFolder\}/g, folder ? folder.uri.fsPath : '')
    .replace(/\$\{userHome\}/g, require('os').homedir())
    .replace(/\$\{env:([^}]+)\}/g, (_, name) => process.env[name] || '');
}

// --- Running -----------------------------------------------------------------

// mode: null = decide (suto.runIn, then what the script calls), 'console' or 'window'.
async function runFile(uri, mode) {
  const document = await scriptDocument(uri, 'run');
  if (!document) return;

  const config = vscode.workspace.getConfiguration('suto');
  if (config.get('saveBeforeRun', true) && document.isDirty) {
    if (!(await document.save())) return;
  }

  if (current) {
    const choice = await vscode.window.showWarningMessage(
      'Suto: ' + path.basename(current.file) + ' is still running.', 'Stop and run', 'Cancel');
    if (choice !== 'Stop and run') return;
    await stopAndWait();
  }

  const scriptPath = document.uri.fsPath;
  let reason = null;
  if (!mode) {
    const setting = config.get('runIn', 'auto');
    if (setting === 'console' || setting === 'window') mode = setting;
    else {
      const need = language.needsWindow(document);
      mode = need ? 'window' : 'console';
      if (need) reason = need;
    }
  }

  if (mode === 'window') {
    const host = findGameHost(scriptPath);
    if (host.error) {
      const pick = await vscode.window.showErrorMessage('Suto: ' + (reason ? 'this script needs a window (it calls ' + reason.name + '). ' : '') + host.error,
        'Open Settings', 'Run in Console');
      if (pick === 'Open Settings') vscode.commands.executeCommand('workbench.action.openSettings', 'suto.runnerPath');
      if (pick === 'Run in Console') runFile(document.uri, 'console');
      return;
    }
    const why = reason ? ': calls ' + reason.name + (reason.file ? ' in ' + path.basename(reason.file) : '') + ' line ' + reason.line : '';
    start(host.exe, [scriptPath, '--exit', '--stdio'], scriptPath, config, '  (game window' + why + ')', false);
    return;
  }

  const exe = findExecutable(scriptPath);
  if (!exe || exe.missing) {
    const where = exe && exe.missing ? 'suto.executablePath points at ' + exe.missing + ', which does not exist.'
      : EXE_NAME + ' was not found. Build it with cli\\build.ps1 in the Suto repository, or set suto.executablePath.';
    const pick = await vscode.window.showErrorMessage('Suto: ' + where, 'Open Settings');
    if (pick) vscode.commands.executeCommand('workbench.action.openSettings', 'suto.executablePath');
    return;
  }
  start(exe, [scriptPath], scriptPath, config, '', true);
}

// The saved .lox document a command applies to (the given file or the active editor).
async function scriptDocument(uri, verb) {
  let document;
  if (uri instanceof vscode.Uri) document = await vscode.workspace.openTextDocument(uri);
  else if (vscode.window.activeTextEditor) document = vscode.window.activeTextEditor.document;
  if (!document || document.languageId !== 'suto') {
    vscode.window.showWarningMessage('Suto: open a .lox file to ' + verb + ' it.');
    return null;
  }
  if (document.isUntitled) {
    vscode.window.showWarningMessage('Suto: save the script first, so require() can find modules next to it.');
    return null;
  }
  return document;
}

function start(exe, args, scriptPath, config, note, hideWindow) {
  diagnostics.clear();
  if (config.get('clearOutputBeforeRun', true)) output.clear();
  output.show(true);
  output.appendLine('> ' + path.basename(exe) + ' ' + scriptPath + note);

  const env = Object.assign({}, process.env);
  const libs = config.get('libraryPath', []).map(resolveVariables).filter(Boolean);
  if (libs.length > 0) env.SUTO_LIB = libs.concat(env.SUTO_LIB ? [env.SUTO_LIB] : []).join(';');

  let child;
  try {
    // SutoRunner must not get windowsHide: it would start with its window hidden.
    child = cp.spawn(exe, args, { cwd: path.dirname(scriptPath), env, windowsHide: hideWindow });
  } catch (err) {
    output.appendLine('Could not start ' + exe + ': ' + err.message);
    return;
  }
  const run = { child, file: scriptPath, started: Date.now(), stopped: false, problems: new Map() };
  current = run;
  setRunning(true, scriptPath);

  const onStdout = lineSplitter(line => output.appendLine(line));
  const onStderr = lineSplitter(line => {
    output.appendLine(line);
    recordProblem(run, line);
  });
  child.stdout.setEncoding('utf8');
  child.stderr.setEncoding('utf8');
  child.stdout.on('data', onStdout.push);
  child.stderr.on('data', onStderr.push);

  child.on('error', err => {
    output.appendLine('Could not start ' + exe + ': ' + err.message);
  });
  child.on('close', (code, signal) => {
    onStdout.flush();
    onStderr.flush();
    for (const [file, list] of run.problems) diagnostics.set(vscode.Uri.file(file), list);
    const secs = ((Date.now() - run.started) / 1000).toFixed(2);
    let how;
    if (run.stopped) how = 'stopped';
    else if (code === null) how = 'ended by ' + signal;
    else how = 'exit code ' + code;
    output.appendLine('');
    output.appendLine('[' + how + ' after ' + secs + 's]');
    if (current === run) {
      current = null;
      setRunning(false);
    }
    if (run.problems.size > 0 && !run.stopped) {
      revealFirstProblem(run);
    }
  });
}

function recordProblem(run, line) {
  const m = ERROR_LINE.exec(line);
  if (!m) return;
  const file = path.normalize(m[1]);
  const lineNo = Math.max(0, parseInt(m[2], 10) - 1);
  const severity = m[3] === 'warning' ? vscode.DiagnosticSeverity.Warning : vscode.DiagnosticSeverity.Error;
  const diag = new vscode.Diagnostic(new vscode.Range(lineNo, 0, lineNo, Number.MAX_SAFE_INTEGER), m[4], severity);
  diag.source = 'suto';
  if (!run.problems.has(file)) run.problems.set(file, []);
  run.problems.get(file).push(diag);
}

// Moves the cursor to the first error when it is in a file already open in an editor.
function revealFirstProblem(run) {
  const [file, list] = run.problems.entries().next().value;
  const editor = vscode.window.visibleTextEditors.find(e => path.normalize(e.document.uri.fsPath).toLowerCase() === file.toLowerCase());
  if (!editor) return;
  const pos = new vscode.Position(list[0].range.start.line, 0);
  editor.selection = new vscode.Selection(pos, pos);
  editor.revealRange(new vscode.Range(pos, pos), vscode.TextEditorRevealType.InCenterIfOutsideViewport);
}

// Buffers stream chunks and calls onLine once per complete line.
function lineSplitter(onLine) {
  let pending = '';
  return {
    push(chunk) {
      pending += chunk;
      const parts = pending.split(/\r?\n/);
      pending = parts.pop();
      for (const p of parts) onLine(p);
    },
    flush() {
      if (pending !== '') onLine(pending);
      pending = '';
    }
  };
}

// --- Stopping ----------------------------------------------------------------

function stop() {
  if (!current) return;
  current.stopped = true;
  killTree(current.child);
}

function stopAndWait() {
  return new Promise(resolve => {
    if (!current) return resolve();
    current.child.once('close', () => resolve());
    stop();
  });
}

// Kills the script and anything it started.
function killTree(child) {
  if (!child || child.exitCode !== null) return;
  try {
    cp.spawnSync('taskkill', ['/PID', String(child.pid), '/T', '/F'], { windowsHide: true });
  } catch (_) {
    child.kill();
  }
}

function setRunning(running, file) {
  vscode.commands.executeCommand('setContext', 'suto.running', running);
  if (running) {
    statusItem.text = '$(sync~spin) Suto: ' + path.basename(file) + '  $(debug-stop)';
    statusItem.show();
  } else {
    statusItem.hide();
  }
}

module.exports = { activate, deactivate };
