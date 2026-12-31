// Regenerates the native-function data the extension uses, from the
// defineNative('name', fn, arity) calls in the Suto sources:
//
//   * natives.json            name, arity, signature and docs of every native,
//                             used for completion and hover
//   * the "builtins" rule of  so every native is highlighted as a builtin
//     syntaxes/suto.tmLanguage.json
//
// Docs come from the comment block directly above the native's Pascal
// function (or the comment on its defineNative line). natives-docs.json holds
// hand-written docs for natives whose source has none, and wins when both
// exist. Run after adding or renaming natives:
//
//   npm run natives            (from vscode/suto-lox)
//
// Skips tools/ (test stubs), build output, commented-out registrations and
// names starting with an underscore.

const fs = require('fs');
const path = require('path');

const extensionDir = path.resolve(__dirname, '..');
const repoDir = path.resolve(extensionDir, '..', '..');
const grammarPath = path.join(extensionDir, 'syntaxes', 'suto.tmLanguage.json');
const nativesPath = path.join(extensionDir, 'natives.json');
const extraDocsPath = path.join(extensionDir, 'natives-docs.json');
// Units SutoCli links (cli/SutoCli.dpr): a native registered anywhere else
// needs the game window (SutoRunner), so the extension runs scripts that call one there.
const cliUnits = new Set();
for (const m of fs.readFileSync(path.join(repoDir, 'cli', 'SutoCli.dpr'), 'latin1').matchAll(/in\s+'([^']+\.pas)'/gi)) {
  cliUnits.add(path.resolve(repoDir, 'cli', m[1]).toLowerCase());
}
if (cliUnits.size === 0) throw new Error('No units found in cli/SutoCli.dpr');

const skipDirs = new Set(['tools', 'Win32', 'Win64', '__history', '__recovery', 'node_modules', '.git', 'vscode']);

function pascalFiles(dir, out) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (entry.isDirectory()) {
      if (!skipDirs.has(entry.name)) pascalFiles(path.join(dir, entry.name), out);
    } else if (entry.name.toLowerCase().endsWith('.pas')) {
      out.push(path.join(dir, entry.name));
    }
  }
  return out;
}

// Comment lines directly above line `index` (// lines, or a { } / (* *) block).
function commentAbove(lines, index) {
  let j = index - 1;
  const out = [];
  if (j >= 0 && /\}\s*$|\*\)\s*$/.test(lines[j]) && !/^\s*\/\//.test(lines[j])) {
    // Block comment ending on the previous line: walk back to its start.
    const block = [];
    while (j >= 0) {
      block.unshift(lines[j]);
      if (/^\s*(\{|\(\*)/.test(lines[j])) break;
      j--;
    }
    return block.map(l => l.replace(/^\s*(\{|\(\*)\s?/, '').replace(/\s*(\}|\*\))\s*$/, '').replace(/^\s*/, ''));
  }
  while (j >= 0 && /^\s*\/\//.test(lines[j])) {
    out.unshift(lines[j].replace(/^\s*\/\/ ?/, ''));
    j--;
  }
  return out;
}

// A unit-header line such as
//   //   dateFormat(d, fmt)           -> string     Delphi FormatDateTime picture
//   //                                              (continued, indented further)
// anywhere in the file's comments, with its continuation lines.
function headerEntry(lines, name) {
  const start = new RegExp('^(\\s*//\\s*)' + name + '\\s*\\(');
  for (let i = 0; i < lines.length; i++) {
    const m = start.exec(lines[i]);
    if (!m) continue;
    const indent = m[1].length;
    const out = [lines[i].slice(indent).replace(/\s{2,}/g, '  ')];
    for (let j = i + 1; j < lines.length; j++) {
      const c = /^(\s*\/\/)(\s*)(\S.*)$/.exec(lines[j]);
      if (!c || (c[1].length + c[2].length) <= indent) break;
      out.push(c[3]);
    }
    // "name(a) -> type    description" -> one line of signature and returns.
    out[0] = out[0].replace(/\)\s*->\s*(\S+(?:\|\S+)?)\s{2,}/, ') -> $1. ');
    return [out.join(' ')];
  }
  return [];
}

// "name(a, b [, c]) -> text" at the start of the doc: returns the signature
// and the doc without it.
function splitSignature(name, doc) {
  if (!doc.startsWith(name)) return { signature: null, doc };
  let i = name.length;
  while (doc[i] === ' ') i++;
  if (doc[i] !== '(') return { signature: null, doc };
  let depth = 0;
  for (let k = i; k < doc.length; k++) {
    if (doc[k] === '(') depth++;
    else if (doc[k] === ')' && --depth === 0) {
      const signature = name + doc.slice(i, k + 1);
      let rest = doc.slice(k + 1).replace(/^\s*:\s*/, '').trim();
      if (rest.startsWith('->')) rest = 'Returns ' + rest.slice(2).trim();
      return { signature, doc: rest };
    }
  }
  return { signature: null, doc };
}

// Signature and Markdown docs from a native's comment lines. A first line of
// "name(a, b) -> type" gives the signature; a short "-> type" becomes its own
// "Returns" line when the next comment line starts a new sentence.
function describe(name, comment) {
  if (comment.length === 0) return { signature: null, doc: '' };
  const first = comment[0].trim();
  const split = splitSignature(name, first);
  if (!split.signature) return { signature: null, doc: toMarkdown(comment) };
  const body = comment.slice(1);
  let rest = split.doc;
  const nextStartsSentence = body.length === 0 || /^\s*[A-Z`"(]/.test(body[0]);
  if (rest.startsWith('Returns ') && nextStartsSentence) {
    const returns = rest.replace(/\.?$/, '.');
    const more = toMarkdown(body);
    return { signature: split.signature, doc: more ? returns + '\n\n' + more : returns };
  }
  return { signature: split.signature, doc: toMarkdown([rest].concat(body)) };
}

// Joins comment lines into Markdown paragraphs; indented lines stay as code.
function toMarkdown(commentLines) {
  const paras = [];
  let current = [];
  let code = [];
  const flushText = () => { if (current.length) { paras.push(current.join(' ')); current = []; } };
  const flushCode = () => { if (code.length) { paras.push('```suto\n' + code.join('\n') + '\n```'); code = []; } };
  for (const raw of commentLines) {
    const line = raw.replace(/\s+$/, '');
    if (line.trim() === '') { flushText(); flushCode(); continue; }
    if (/^\s{2,}\S/.test(line)) { flushText(); code.push(line.replace(/^\s{2}/, '')); continue; }
    flushCode();
    current.push(line.trim());
  }
  flushText();
  flushCode();
  return paras.join('\n\n');
}

const natives = new Map();
const functionComments = new Map();   // Pascal function name (lower case) -> comment lines
const functionLines = new Map();      // Pascal function name (lower case) -> { file, line }

const files = pascalFiles(repoDir, []);
// UTF-8 where the file is valid UTF-8 (BOM or not), otherwise Windows-1252/Latin-1.
function readSource(file) {
  const bytes = fs.readFileSync(file);
  try {
    return new TextDecoder('utf-8', { fatal: true }).decode(bytes).replace(/^\uFEFF/, '');
  } catch (_) {
    return bytes.toString('latin1');
  }
}
const fileLines = files.map(f => readSource(f).split(/\r?\n/));

files.forEach((file, fi) => {
  const lines = fileLines[fi];
  lines.forEach((line, i) => {
    const m = /^\s*function\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(/i.exec(line);
    if (m) {
      // Last occurrence: the implementation comes after any interface declaration.
      functionLines.set(m[1].toLowerCase(), { file, line: i + 1 });
      const c = commentAbove(lines, i);
      if (c.length) functionComments.set(m[1].toLowerCase(), c);
    }
  });
});

files.forEach((file, fi) => {
  const lines = fileLines[fi];
  lines.forEach((line, lineIndex) => {
    const m = /^\s*defineNative\('([A-Za-z_][A-Za-z0-9_]*)'\s*,\s*([A-Za-z_][A-Za-z0-9_.]*)\s*(?:,\s*(-?\d+))?\s*\)\s*;(.*)$/.exec(line);
    if (!m || m[1].startsWith('_')) return;
    const [, name, fn, arityText, tail] = m;
    let comment = functionComments.get(fn.toLowerCase()) || [];
    if (comment.length === 0) comment = headerEntry(lines, name);
    const lineComment = /\/\/\s*(.*)$/.exec(tail || '');
    if (comment.length === 0 && lineComment) comment = [lineComment[1]];
    // A comment that documents a different native (shared helper) is not this one's.
    const first = (comment[0] || '').trim();
    const other = /^([A-Za-z_][A-Za-z0-9_]*)\s*\(/.exec(first);
    if (other && other[1] !== name && /[a-z]/.test(other[1][0]) && other[1].length > 2 && !first.startsWith(name)) comment = [];
    const { signature, doc } = describe(name, comment);
    natives.set(name, {
      name,
      arity: arityText === undefined ? -1 : parseInt(arityText, 10),
      signature,
      doc,
      source: path.relative(repoDir, (functionLines.get(fn.toLowerCase()) || { file }).file).replace(/\\/g, '/'),
      line: (functionLines.get(fn.toLowerCase()) || { line: lineIndex + 1 }).line,
      gui: !cliUnits.has(path.resolve(file).toLowerCase()),
    });
  });
});
if (natives.size === 0) throw new Error('No defineNative calls found under ' + repoDir);

// Hand-written docs win.
const extra = fs.existsSync(extraDocsPath) ? JSON.parse(fs.readFileSync(extraDocsPath, 'utf8')) : {};
for (const [name, entry] of Object.entries(extra)) {
  if (name.startsWith('$')) continue;
  const n = natives.get(name);
  if (!n) { console.warn('natives-docs.json: no native named ' + name); continue; }
  if (entry.signature) n.signature = entry.signature;
  if (entry.doc) n.doc = entry.doc;
}

const sorted = [...natives.values()].sort((a, b) => a.name.localeCompare(b.name));
fs.writeFileSync(nativesPath, JSON.stringify(sorted, null, 1) + '\n');

// Global constants: defineGlobalNumberConstant('name', value). The extension
// completes them and counts them as defined names.
const constants = [];
files.forEach((file, fi) => {
  fileLines[fi].forEach((line, i) => {
    const m = /^\s*defineGlobalNumberConstant\('([A-Za-z_][A-Za-z0-9_]*)'\s*,\s*([^)]+)\)\s*;(.*)$/.exec(line);
    if (!m) return;
    const note = /\/\/\s*(.*)$/.exec(m[3] || '');
    let value = m[2].trim();
    if (value === 'Pi') value = String(Math.PI);
    constants.push({ name: m[1], value, doc: note ? note[1] : '',
      source: path.relative(repoDir, file).replace(/\\/g, '/'), line: i + 1 });
  });
});
constants.sort((a, b) => a.name.localeCompare(b.name));
fs.writeFileSync(path.join(extensionDir, 'constants.json'), JSON.stringify(constants, null, 1) + '\n');

const grammar = JSON.parse(fs.readFileSync(grammarPath, 'utf8'));
grammar.repository.builtins.match = '\\b(?:' + sorted.map(n => n.name).join('|') + ')\\b(?=\\s*\\()';
fs.writeFileSync(grammarPath, JSON.stringify(grammar, null, 2) + '\n');

const undocumented = sorted.filter(n => !n.doc && !n.signature).map(n => n.name);
console.log(`${sorted.length} natives (${sorted.filter(n => n.gui).length} need the game window); ${sorted.length - undocumented.length} documented, ${undocumented.length} without docs; ${constants.length} constants`);
if (process.argv.includes('--list-undocumented')) console.log(undocumented.join(' '));
