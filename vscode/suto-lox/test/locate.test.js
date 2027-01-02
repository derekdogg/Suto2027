// Tests for locate.js (which build of Suto a script runs on). Run: npm test
const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { findInBuildFolders } = require('../locate');

const EXE = 'SutoCli.exe';
const top = fs.mkdtempSync(path.join(os.tmpdir(), 'suto-locate-'));
const at = (...parts) => path.join(top, ...parts);
function build(...repo) {
  const dir = at(...repo, 'Win64', 'Release');
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, EXE), '');
  return path.join(dir, EXE);
}

let failed = 0;
function test(name, fn) {
  try { fn(); console.log('ok   ' + name); } catch (err) { failed++; console.log('FAIL ' + name + '\n     ' + err.message); }
}

try {
  const first = build('first');
  const second = build('second');
  const folders = [at('first'), at('second'), at('unbuilt')];

  test('a script runs on its own repository\'s build, whatever the folder order', () => {
    assert.strictEqual(findInBuildFolders(at('first', 'samples', 'a.lox'), folders, EXE), first);
    assert.strictEqual(findInBuildFolders(at('second', 'samples', 'a.lox'), folders, EXE), second);
    assert.strictEqual(findInBuildFolders(at('second', 'a.lox'), folders, EXE), second);
  });

  test('a script with no build above it uses the first workspace folder that has one', () => {
    assert.strictEqual(findInBuildFolders(at('unbuilt', 'a.lox'), folders, EXE), first);
    assert.strictEqual(findInBuildFolders(at('elsewhere', 'a.lox'), [at('unbuilt'), at('second')], EXE), second);
  });

  test('the nearest build above the script wins', () => {
    const inner = build('first', 'nested');
    assert.strictEqual(findInBuildFolders(at('first', 'nested', 'x', 'a.lox'), folders, EXE), inner);
  });

  test('no build anywhere', () => {
    assert.strictEqual(findInBuildFolders(at('unbuilt', 'a.lox'), [at('unbuilt')], 'NoSuchSuto.exe'), null);
  });
} finally {
  fs.rmSync(top, { recursive: true, force: true });
}

if (failed) { console.log(failed + ' failed'); process.exit(1); }
console.log('all passed');
