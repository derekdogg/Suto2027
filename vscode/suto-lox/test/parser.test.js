// Tests for parser.js (scopes, declarations, name resolution). Run: npm test
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const { analyze, exportsOf } = require('../parser');

let failed = 0;
function test(name, fn) {
  try { fn(); console.log('ok   ' + name); } catch (err) { failed++; console.log('FAIL ' + name + '\n     ' + err.message); }
}

// The declaration the identifier at the n-th occurrence of `word` resolves to.
function resolveAt(src, word, occurrence) {
  const a = analyze(src);
  const re = new RegExp('\\b' + word + '\\b', 'g');
  let at = -1;
  for (let i = 0; i <= (occurrence || 0); i++) { const m = re.exec(src); at = m ? m.index : -1; if (!m) break; }
  assert(at >= 0, 'no occurrence ' + occurrence + ' of ' + word);
  const ref = a.references.find(r => r.token.start === at);
  assert(ref, 'no reference at ' + word + '#' + occurrence);
  return ref.decl;
}
const lineOf = (src, offset) => src.slice(0, offset).split('\n').length;

test('top-level function used before its declaration', () => {
  const src = 'fun a() { return b(); }\nfun b() { return 1; }\n';
  const d = resolveAt(src, 'b', 0);
  assert.strictEqual(d.kind, 'function');
  assert.strictEqual(lineOf(src, d.nameToken.start), 2);
});

test('parameter shadows global', () => {
  const src = 'var x = 1;\nfun f(x) { return x; }\nprint x;\n';
  assert.strictEqual(resolveAt(src, 'x', 2).kind, 'parameter');   // inside f
  assert.strictEqual(resolveAt(src, 'x', 3).kind, 'variable');    // print x
});

test('local visible only after its declaration', () => {
  const src = 'var n = 0;\nfun f() {\n  print n;\n  var n = 2;\n  print n;\n}\n';
  assert.strictEqual(lineOf(src, resolveAt(src, 'n', 1).nameToken.start), 1);
  assert.strictEqual(lineOf(src, resolveAt(src, 'n', 3).nameToken.start), 4);
});

test('block scope ends at its brace', () => {
  const src = 'var v = 1;\nif (true) {\n  var v = 2;\n  print v;\n}\nprint v;\n';
  assert.strictEqual(lineOf(src, resolveAt(src, 'v', 2).nameToken.start), 3);
  assert.strictEqual(lineOf(src, resolveAt(src, 'v', 3).nameToken.start), 1);
});

test('for loop variable scoped to the loop', () => {
  const src = 'var i = 9;\nfor (var i = 0; i < 3; i = i + 1) {\n  print i;\n}\nprint i;\n';
  assert.strictEqual(lineOf(src, resolveAt(src, 'i', 5).nameToken.start), 2);   // print i inside
  assert.strictEqual(lineOf(src, resolveAt(src, 'i', 6).nameToken.start), 1);   // after loop
});

test('for loop with a single-statement body', () => {
  const src = 'var i = 9;\nfor (var i = 0; i < 3; i = i + 1) print i;\nprint i;\n';
  assert.strictEqual(lineOf(src, resolveAt(src, 'i', 5).nameToken.start), 2);
  assert.strictEqual(lineOf(src, resolveAt(src, 'i', 6).nameToken.start), 1);
});

test('arrow parameters: expression body', () => {
  const src = 'var x = 5;\nvar f = (x) => x * 2;\nprint x;\n';
  assert.strictEqual(resolveAt(src, 'x', 2).kind, 'parameter');
  assert.strictEqual(resolveAt(src, 'x', 3).kind, 'variable');
});

test('arrow parameters: inside a call, bare parameter', () => {
  const src = 'var e = 0;\nvar r = pcall(() => 1);\nvar g = tryCatch(() => 1, e => e);\nprint e;\n';
  assert.strictEqual(resolveAt(src, 'e', 2).kind, 'parameter');
  assert.strictEqual(resolveAt(src, 'e', 3).kind, 'variable');
});

test('arrow with block body', () => {
  const src = 'var k = 0;\nvar h = (k) => {\n  return k;\n};\nprint k;\n';
  assert.strictEqual(resolveAt(src, 'k', 2).kind, 'parameter');
  assert.strictEqual(resolveAt(src, 'k', 3).kind, 'variable');
});

test('var holding a function is a function value with params', () => {
  const a = analyze('var add = (a, b) => a + b;\nvar twice = fun(v) { return v * 2; };\nvar one = x => x;\nvar none = () => 1;\n');
  const byName = n => a.decls.find(d => d.name === n);
  assert.deepStrictEqual(byName('add').params, ['a', 'b']);
  assert.deepStrictEqual(byName('twice').params, ['v']);
  assert.deepStrictEqual(byName('one').params, ['x']);
  assert.deepStrictEqual(byName('none').params, []);
  assert(byName('twice').isFunctionValue);
});

test('recursion resolves to the function itself', () => {
  const src = 'fun fib(n) { if (n < 2) return n; return fib(n - 1) + fib(n - 2); }\n';
  assert.strictEqual(resolveAt(src, 'fib', 1).nameToken.start, src.indexOf('fib'));
});

test('record fields are not names; members are not resolved', () => {
  const src = 'var x = 1;\nrecord Point(x, y);\nvar p = Point(1, 2);\nprint p.x;\n';
  const a = analyze(src);
  const rec = a.decls.find(d => d.name === 'Point');
  assert.deepStrictEqual(rec.fields.map(f => f.name), ['x', 'y']);
  const member = a.references.find(r => r.token.start === src.lastIndexOf('x'));
  assert(member.member && !member.decl);
});

test('require is recorded', () => {
  const a = analyze('var table = require("table.lox");\nvar JSON = require("json");\n');
  assert.strictEqual(a.requires.get('table'), 'table.lox');
  assert.strictEqual(a.requires.get('JSON'), 'json');
});

test('doc comments above declarations', () => {
  const a = analyze('// Adds one.\n// Really.\nfun inc(n) { return n + 1; }\nvar x = 1; // not a doc\nvar y = 2;\n');
  assert.strictEqual(a.decls.find(d => d.name === 'inc').doc, 'Adds one.\nReally.');
  assert.strictEqual(a.decls.find(d => d.name === 'y').doc, '');
});

test('strings and comments do not confuse scopes', () => {
  const src = 'var s = "{ not a block";\n/* } */\n// {\nfun f(a) { return "}"; }\nprint s;\n';
  assert.strictEqual(resolveAt(src, 's', 1).kind, 'variable');
  const f = analyze(src).decls.find(d => d.name === 'f');
  assert(f.end > src.indexOf('return'));
});

test('half-typed code does not throw', () => {
  for (const src of ['fun f(', 'var', 'for (var i = 0;', '(a, b) =>', 'fun f(a) { var x = ', '}}}', '{{{', 'record', 'x => ']) analyze(src);
});

test('visibleAt lists locals before globals', () => {
  const src = 'var g = 1;\nfun f(p) {\n  var l = 2;\n  \n}\n';
  const a = analyze(src);
  const names = a.visibleAt(src.indexOf('  \n}') + 1).map(d => d.name);
  assert.deepStrictEqual(names.slice(0, 2).sort(), ['l', 'p']);
  assert(names.includes('g') && names.includes('f'));
});

test('exports skip private names', () => {
  const a = analyze('var _x = 1;\nfun _h() {}\nfun pub() {}\nvar shared = 2;\nfun f() { var inner = 1; }\n');
  assert.deepStrictEqual(exportsOf(a).map(d => d.name), ['pub', 'shared', 'f']);
});

// Undefined names: what the check flags, given some known globals.
const undef = (src, known) => require('../parser').undefinedNames(analyze(src), new Set(known || [])).map(t => t.value);

test('a call to a name never declared is undefined', () => {
  assert.deepStrictEqual(undef('foo();\n'), ['foo']);
});

test('natives, locals, parameters, later top-level functions and members are not', () => {
  const src = 'fun main(a) { var b = a + helper(); print len(b); print obj.field; for (var i = 0; i < 3; i = i + 1) { print i; } }\n' +
              'var obj = [:];\nfun helper() { return 1; }\nvar sq = x => x * x;\nvar add = (p, q) => p + q;\n';
  assert.deepStrictEqual(undef(src, ['len']), []);
});

test('a local is not visible before its declaration or outside its block', () => {
  assert.deepStrictEqual(undef('fun f() { print later; var later = 1; }\n'), ['later']);
  assert.deepStrictEqual(undef('fun f() { { var inner = 1; } print inner; }\n'), ['inner']);
});

test('classes and their methods declare their names and parameters', () => {
  const src = 'class Animal { init(name) { this.name = name; } speak(times) { print this.name + str(times); } }\n' +
              'class Dog < Animal { speak(times) { super.speak(times); } }\nvar d = Dog("rex");\n';
  assert.deepStrictEqual(undef(src, ['str']), []);
});

test('records declare their names', () => {
  assert.deepStrictEqual(undef('record Point(x, y);\nvar p = Point(1, 2);\nprint p.x;\n'), []);
});

test('interpolated strings: names inside ${} are code', () => {
  const src = 'var name = "a";\nfun f(n) { return "hi ${name} ${n + 1} ${["k": n]["k"]}"; }\nprint "${nope}";\n';
  assert.strictEqual(resolveAt(src, 'name', 1).kind, 'variable');
  assert.strictEqual(resolveAt(src, 'n', 1).kind, 'parameter');
  assert.deepStrictEqual(undef(src), ['nope']);
});

test('interpolated strings: pieces, nesting, braces and escapes', () => {
  const { tokenize } = require('../parser');
  const kinds = s => tokenize(s).map(t => t.type + (t.interp ? ':' + t.interp : '') + '=' + t.value);
  assert.deepStrictEqual(kinds('"a${x}b${y}c"'),
    ['string:open="a', 'ident=x', 'string:middle=b', 'ident=y', 'string:close=c"']);
  assert.deepStrictEqual(kinds('"${"in ${z}"}"'),
    ['string:open="', 'string:open="in ', 'ident=z', 'string:close="', 'string:close="']);
  assert.deepStrictEqual(kinds('"${f(fun() { return 1; })}!"').slice(-2), ['punct=)', 'string:close=!"']);
  assert.deepStrictEqual(kinds('"cost \\${x} ""q"""'), ['string="cost \\${x} ""q"""']);
});

test('for-in declares its loop variable, with or without var', () => {
  const src = 'var xs = [1];\nfor (x in xs) print x;\nfor (var y in 0..2) print y;\nfor (i in 1...arrayLen(xs)) print i;\nprint x;\n';
  assert.strictEqual(lineOf(src, resolveAt(src, 'x', 1).nameToken.start), 2);
  assert.strictEqual(lineOf(src, resolveAt(src, 'y', 1).nameToken.start), 3);
  assert.deepStrictEqual(undef(src, ['arrayLen']), ['x']);   // only the x after its loop
});

test('ranges tokenize as .. and ...', () => {
  const { tokenize } = require('../parser');
  assert.deepStrictEqual(tokenize('0..n 1.5...m a.b').map(t => t.value), ['0', '..', 'n', '1.5', '...', 'm', 'a', '.', 'b']);
});

test('exponent literals tokenize as one number', () => {
  const { tokenize } = require('../parser');
  assert.deepStrictEqual(tokenize('1e5 2.5E-3 6e+2 2e x 3-e').map(t => t.value),
    ['1e5', '2.5E-3', '6e+2', '2', 'e', 'x', '3', '-', 'e']);
  assert.deepStrictEqual(undef('print 1e5 + 2.5e-3 + 6E+2;\n'), []);
});

test('an interpolated string is not a require path', () => {
  const a = analyze('var m = require("${dir}/x.lox");\n');
  assert.strictEqual(a.requires.size, 0);
});
test('every repository .lox file analyses quickly', () => {
  const repo = path.resolve(__dirname, '..', '..', '..');
  const files = [];
  (function walk(d) {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      if (e.isDirectory()) { if (!['node_modules', '.git', 'Win64', 'Win32', 'suite'].includes(e.name)) walk(path.join(d, e.name)); }
      else if (e.name.endsWith('.lox')) files.push(path.join(d, e.name));
    }
  })(repo);
  let slowest = 0, slowestFile = '';
  for (const f of files) {
    const t0 = Date.now();
    analyze(fs.readFileSync(f, 'utf8'));
    const ms = Date.now() - t0;
    if (ms > slowest) { slowest = ms; slowestFile = f; }
  }
  console.log('     ' + files.length + ' files; slowest ' + slowest + ' ms (' + path.basename(slowestFile) + ')');
  assert(slowest < 250, 'slowest file took ' + slowest + ' ms');
});

if (failed) { console.log(failed + ' failed'); process.exit(1); }
console.log('all passed');
