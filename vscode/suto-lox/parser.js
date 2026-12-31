// A small, forgiving analyser for Suto source: tokens, scopes, declarations
// and which declaration each name refers to. Used for go to definition, find
// references, the outline and scope-aware completion. It never reports errors
// (SutoCli --check does that) and copes with half-typed code.
//
// No vscode dependency, so it can be tested with plain node.

const KEYWORDS = new Set(['and', 'class', 'else', 'false', 'for', 'fun', 'if', 'nil', 'or', 'print', 'record', 'return', 'super', 'this', 'true', 'var', 'while']);

// --- Tokens ------------------------------------------------------------------
// { type: 'ident'|'keyword'|'string'|'number'|'punct'|'comment', value, start, end }
// start/end are offsets into the text; `end` is exclusive.

// An interpolated string "a${x}b" gives three tokens, as the interpreter's
// scanner does: string 'a' (with interp: 'open'), ident x, string 'b"'
// (interp: 'close'); a piece between two ${...} has interp: 'middle'. So
// names inside ${...} are ordinary identifiers to the analysis.
function tokenize(text) {
  const tokens = [];
  const n = text.length;
  let i = 0;
  // For each open ${, the number of unclosed braces inside it (its own included).
  const interp = [];

  // Scans string text from i up to the closing quote or the next ${.
  function scanStringPiece(start, opened) {
    while (i < n) {
      if (text[i] === '\\') { i += 2; continue; }
      if (text[i] === '$' && text[i + 1] === '{') {
        tokens.push({ type: 'string', value: text.slice(start, i), start, end: i, interp: opened ? 'open' : 'middle' });
        i += 2;
        interp.push(1);
        return;
      }
      if (text[i] === '"') {
        if (text[i + 1] === '"') { i += 2; continue; }
        i++;
        break;
      }
      i++;
    }
    const tok = { type: 'string', value: text.slice(start, i), start, end: i };
    if (!opened) tok.interp = 'close';
    tokens.push(tok);
  }

  while (i < n) {
    const c = text[i];
    if (c === ' ' || c === '\t' || c === '\r' || c === '\n') { i++; continue; }
    const start = i;
    if (c === '/' && text[i + 1] === '/') {
      while (i < n && text[i] !== '\n') i++;
      tokens.push({ type: 'comment', value: text.slice(start, i), start, end: i, line: true });
      continue;
    }
    if (c === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < n && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i = Math.min(n, i + 2);
      tokens.push({ type: 'comment', value: text.slice(start, i), start, end: i, line: false });
      continue;
    }
    if (c === '"') {
      i++;
      scanStringPiece(start, true);
      continue;
    }
    if (interp.length && (c === '{' || c === '}')) {
      if (c === '{') interp[interp.length - 1]++;
      else if (--interp[interp.length - 1] === 0) {
        // This } closes a ${: the rest of the string follows.
        interp.pop();
        i++;
        scanStringPiece(i, false);
        continue;
      }
    }
    if (c >= '0' && c <= '9') {
      if (c === '0' && (text[i + 1] === 'x' || text[i + 1] === 'X')) {
        i += 2;
        while (i < n && /[0-9a-fA-F]/.test(text[i])) i++;
      } else {
        while (i < n && text[i] >= '0' && text[i] <= '9') i++;
        if (text[i] === '.' && text[i + 1] >= '0' && text[i + 1] <= '9') {
          i++;
          while (i < n && text[i] >= '0' && text[i] <= '9') i++;
        }
        // Exponent, as Suto scans it: only when digits follow the e.
        const isDigit = (ch) => ch >= '0' && ch <= '9';
        if ((text[i] === 'e' || text[i] === 'E') &&
            (isDigit(text[i + 1]) || ((text[i + 1] === '+' || text[i + 1] === '-') && isDigit(text[i + 2])))) {
          i += 2;
          while (i < n && isDigit(text[i])) i++;
        }
      }
      tokens.push({ type: 'number', value: text.slice(start, i), start, end: i });
      continue;
    }
    if (/[A-Za-z_]/.test(c)) {
      while (i < n && /[A-Za-z0-9_]/.test(text[i])) i++;
      const value = text.slice(start, i);
      tokens.push({ type: KEYWORDS.has(value) ? 'keyword' : 'ident', value, start, end: i });
      continue;
    }
    if (text.startsWith('...', i)) {
      tokens.push({ type: 'punct', value: '...', start, end: i + 3 });
      i += 3;
      continue;
    }
    const two = text.slice(i, i + 2);
    if (['=>', '==', '!=', '<=', '>=', '+=', '-=', '*=', '/=', '..'].includes(two)) {
      tokens.push({ type: 'punct', value: two, start, end: i + 2 });
      i += 2;
      continue;
    }
    tokens.push({ type: 'punct', value: c, start, end: i + 1 });
    i++;
  }
  return tokens;
}

// --- Analysis ------------------------------------------------------------------

// Scope: { kind: 'file'|'function'|'arrow'|'block'|'for', start, end, parent, decls: [], owner }
// Decl:  { name, kind: 'variable'|'function'|'record'|'parameter'|'field',
//          nameToken, start, end, scope, params, fields, doc, isFunctionValue,
//          bodyScope }
//   start/end span the whole declaration (keyword to end of body) for the outline.

function analyze(text) {
  const all = tokenize(text);
  const tokens = all.filter(t => t.type !== 'comment');
  const comments = all.filter(t => t.type === 'comment');
  const fileScope = { kind: 'file', start: 0, end: text.length, parent: null, decls: [], children: [] };
  const scopes = [fileScope];
  const decls = [];
  const requires = new Map();       // module variable name -> module name

  let scope = fileScope;
  const stack = [];                 // open brackets: { value, scope?, extraPops: [] }
  let pending = null;               // scope to open at the next "{": { kind, params, owner, start }
  const exprScopes = [];            // open expression-bodied arrows: { scope, depth }
  const forHeads = [];              // { scope, parenDepth, awaitingBody, bodyDepth }

  function openScope(kind, start, owner) {
    const s = { kind, start, end: text.length, parent: scope, decls: [], children: [], owner: owner || null };
    scope.children.push(s);
    scopes.push(s);
    scope = s;
    return s;
  }
  function closeScope(s, end) {
    s.end = end;
    if (s.owner) {
      s.owner.end = end;
      s.owner.bodyScope = s;
    }
    scope = s.parent || fileScope;
  }
  function declare(name, kind, nameToken, extra) {
    const d = Object.assign({ name, kind, nameToken, start: nameToken.start, end: nameToken.end, scope, doc: '' }, extra || {});
    scope.decls.push(d);
    decls.push(d);
    return d;
  }
  const depth = () => stack.length;
  const tok = k => tokens[k] || null;

  // Identifier list between the "(" at index `open` and its ")": returns
  // { names: [token], close } or null if it is not a plain list.
  function paramList(open) {
    const names = [];
    let k = open + 1;
    while (k < tokens.length) {
      const t = tokens[k];
      if (t.type === 'punct' && t.value === ')') return { names, close: k };
      if (t.type === 'ident') names.push(t);
      else if (!(t.type === 'punct' && t.value === ',')) return null;
      k++;
    }
    return { names, close: k };
  }

  for (let k = 0; k < tokens.length; k++) {
    const t = tokens[k];

    // Expression-bodied arrows end at a separator or closer at their depth.
    while (exprScopes.length) {
      const top = exprScopes[exprScopes.length - 1];
      const closes = t.type === 'punct' && (
        (depth() === top.depth && (t.value === ',' || t.value === ';')) ||
        (depth() <= top.depth && (t.value === ')' || t.value === ']' || t.value === '}')));
      if (!closes) break;
      exprScopes.pop();
      closeScope(top.scope, t.start);
    }

    if (t.type === 'keyword' && t.value === 'fun') {
      const next = tok(k + 1);
      let nameTok = null;
      let open = k + 1;
      if (next && next.type === 'ident') { nameTok = next; open = k + 2; }
      const o = tok(open);
      if (o && o.type === 'punct' && o.value === '(') {
        const list = paramList(open);
        const params = list ? list.names : [];
        let owner = null;
        if (nameTok) {
          owner = declare(nameTok.value, 'function', nameTok, { params: params.map(p => p.value), start: t.start });
          owner.doc = docAbove(text, comments, t.start);
        } else {
          // fun(...) { } assigned to a var: let the var own the body.
          owner = pendingVarValue(k);
          if (owner) { owner.isFunctionValue = true; owner.params = params.map(p => p.value); }
        }
        pending = { kind: 'function', params, owner, start: o.start };
        if (list) k = list.close;
      }
      continue;
    }

    if (t.type === 'keyword' && t.value === 'record') {
      const nameTok = tok(k + 1);
      const o = tok(k + 2);
      if (nameTok && nameTok.type === 'ident') {
        const d = declare(nameTok.value, 'record', nameTok, { start: t.start, fields: [] });
        d.doc = docAbove(text, comments, t.start);
        if (o && o.type === 'punct' && o.value === '(') {
          const list = paramList(k + 2);
          if (list) {
            d.fields = list.names.map(f => ({ name: f.value, nameToken: f }));
            d.end = (tokens[list.close] || o).end;
            k = list.close;
          }
        }
      }
      continue;
    }

    if (t.type === 'keyword' && t.value === 'class') {
      const nameTok = tok(k + 1);
      if (nameTok && nameTok.type === 'ident') {
        const d = declare(nameTok.value, 'class', nameTok, { start: t.start });
        d.doc = docAbove(text, comments, t.start);
        pending = { kind: 'class', params: [], owner: d, start: t.start };
        k++;
      }
      continue;
    }

    // A method in a class body: name(params) { ... }.
    if (t.type === 'ident' && scope.kind === 'class') {
      const o = tok(k + 1);
      if (o && o.type === 'punct' && o.value === '(') {
        const list = paramList(k + 1);
        const params = list ? list.names : [];
        const owner = declare(t.value, 'method', t, { params: params.map(p => p.value), start: t.start });
        owner.doc = docAbove(text, comments, t.start);
        pending = { kind: 'function', params, owner, start: o.start };
        if (list) k = list.close;
        continue;
      }
    }

    if (t.type === 'keyword' && t.value === 'var') {
      const nameTok = tok(k + 1);
      if (nameTok && nameTok.type === 'ident') {
        const d = declare(nameTok.value, 'variable', nameTok, { start: t.start });
        d.doc = docAbove(text, comments, t.start);
        // var m = require("x.lox");
        const eq = tok(k + 2), call = tok(k + 3), po = tok(k + 4), str = tok(k + 5);
        if (eq && eq.value === '=' && call && call.value === 'require' && po && po.value === '(' && str && str.type === 'string' && !str.interp) {
          d.requires = unquote(str.value);
          if (scope === fileScope) requires.set(d.name, d.requires);
        }
        k++;
      }
      continue;
    }

    if (t.type === 'keyword' && t.value === 'for') {
      const o = tok(k + 1);
      if (o && o.value === '(') {
        const s = openScope('for', t.start);
        forHeads.push({ scope: s, parenDepth: depth(), awaitingBody: false, bodyDepth: -1 });
        // for (x in seq) declares x (for (var x in seq) is the var case below).
        const name = tok(k + 2), inTok = tok(k + 3);
        if (name && name.type === 'ident' && inTok && inTok.type === 'ident' && inTok.value === 'in') {
          declare(name.value, 'variable', name, { start: name.start });
        }
      }
      continue;
    }

    if (t.type === 'punct' && t.value === '=>') {
      // Parameters: "x =>" or "(a, b) =>". Find where they start.
      const prev = tok(k - 1);
      let params = [];
      let start = t.start;
      let firstIndex = k;
      if (prev && prev.type === 'ident') {
        params = [prev];
        start = prev.start;
        firstIndex = k - 1;
      } else if (prev && prev.value === ')') {
        let j = k - 2;
        const names = [];
        let ok = true;
        while (j >= 0 && tokens[j].value !== '(') {
          if (tokens[j].type === 'ident') names.unshift(tokens[j]);
          else if (tokens[j].value !== ',') { ok = false; break; }
          j--;
        }
        if (ok && j >= 0) { params = names; start = tokens[j].start; firstIndex = j; }
      }
      const owner = firstIndex < k ? pendingVarValue(firstIndex) : null;
      if (owner) { owner.isFunctionValue = true; owner.params = params.map(p => p.value); }
      const next = tok(k + 1);
      if (next && next.value === '{') {
        pending = { kind: 'arrow', params, owner, start };
      } else {
        const s = openScope('arrow', start, owner);
        for (const p of params) declare(p.value, 'parameter', p);
        exprScopes.push({ scope: s, depth: depth() });
      }
      continue;
    }

    if (t.type !== 'punct') continue;

    if (t.value === '(' || t.value === '[') {
      stack.push({ value: t.value, scope: null });
      continue;
    }
    if (t.value === ')' || t.value === ']') {
      stack.pop();
      // The ")" that ends a for header: its body comes next.
      const fh = forHeads[forHeads.length - 1];
      if (fh && t.value === ')' && !fh.awaitingBody && depth() === fh.parenDepth) {
        fh.awaitingBody = true;
        const next = tok(k + 1);
        if (!(next && next.value === '{')) fh.bodyDepth = depth();   // single statement body
      }
      continue;
    }
    if (t.value === '{') {
      let s;
      if (pending) {
        s = openScope(pending.kind, pending.start, pending.owner);
        for (const p of pending.params) declare(p.value, 'parameter', p);
        pending = null;
      } else {
        s = openScope('block', t.start);
      }
      const entry = { value: '{', scope: s, closesFor: null };
      const fh = forHeads[forHeads.length - 1];
      if (fh && fh.awaitingBody && fh.bodyDepth < 0 && !fh.bodyOpened) {
        fh.bodyOpened = true;
        entry.closesFor = fh;
      }
      stack.push(entry);
      continue;
    }
    if (t.value === '}') {
      // Pop to the matching "{" (tolerates unbalanced brackets).
      let entry = null;
      while (stack.length) {
        const e = stack.pop();
        if (e.value === '{') { entry = e; break; }
      }
      if (entry && entry.scope) {
        // Anything opened inside and not closed ends here too.
        while (scope !== entry.scope && scope !== fileScope) closeScope(scope, t.end);
        closeScope(entry.scope, t.end);
        if (entry.closesFor) {
          forHeads.splice(forHeads.indexOf(entry.closesFor), 1);
          if (scope === entry.closesFor.scope) closeScope(scope, t.end);
        }
      }
      continue;
    }
    if (t.value === ';') {
      const fh = forHeads[forHeads.length - 1];
      if (fh && fh.awaitingBody && fh.bodyDepth >= 0 && depth() === fh.bodyDepth) {
        forHeads.pop();
        if (scope === fh.scope) closeScope(scope, t.end);
      }
      continue;
    }
  }

  // "var name = " directly before token index `k` (fun or arrow params).
  function pendingVarValue(k) {
    const eq = tok(k - 1), name = tok(k - 2), kw = tok(k - 3);
    if (eq && eq.value === '=' && name && name.type === 'ident' && kw && kw.value === 'var') {
      for (let i = decls.length - 1; i >= 0; i--) if (decls[i].nameToken === name) return decls[i];
    }
    return null;
  }

  // The `in` of "for (x in" / "for (var x in": a keyword there, a name elsewhere.
  function isForIn(k) {
    const name = tok(k - 1);
    if (!name || name.type !== 'ident') return false;
    let p = tok(k - 2);
    if (p && p.value === 'var') p = tok(k - 3), k--;
    return !!(p && p.value === '(' && tok(k - 3) && tok(k - 3).value === 'for');
  }

  // Declarations are found; now resolve every identifier.
  const references = [];   // { token, decl (or null), member: bool, object: token|null }
  const declByToken = new Map(decls.map(d => [d.nameToken, d]));
  const fieldTokens = new Set();
  for (const d of decls) if (d.fields) for (const f of d.fields) fieldTokens.add(f.nameToken);
  for (let k = 0; k < tokens.length; k++) {
    const t = tokens[k];
    if (t.type !== 'ident') continue;
    const prev = tok(k - 1);
    if (prev && prev.value === '.') {
      references.push({ token: t, decl: null, member: true, object: tok(k - 2) });
      continue;
    }
    if (fieldTokens.has(t)) continue;
    if (t.value === 'in' && isForIn(k)) { t.keyword = true; continue; }
    const decl = declByToken.get(t) || resolveName(t.value, t.start);
    references.push({ token: t, decl, member: false, object: null });
  }

  function scopeAt(offset) {
    let best = fileScope;
    for (const s of scopes) {
      if (s.start <= offset && offset < s.end && s.start >= best.start && s !== best && contains(best, s)) best = s;
    }
    return best;
  }
  function contains(outer, inner) {
    for (let s = inner; s; s = s.parent) if (s === outer) return true;
    return false;
  }

  // The declaration `name` refers to at `offset`: innermost scope first; a
  // local is only visible after its declaration, a top-level name anywhere
  // (functions call each other in any order).
  function resolveName(name, offset) {
    for (let s = scopeAt(offset); s; s = s.parent) {
      let found = null;
      for (const d of s.decls) {
        if (d.name !== name) continue;
        if (s.kind !== 'file' && d.kind !== 'parameter' && d.nameToken.start > offset) continue;
        if (!found || d.nameToken.start <= offset) found = d;
      }
      if (found) return found;
    }
    return null;
  }

  // Every name visible at `offset`, innermost first, one per name.
  function visibleAt(offset) {
    const out = [];
    const seen = new Set();
    for (let s = scopeAt(offset); s; s = s.parent) {
      for (const d of s.decls) {
        if (seen.has(d.name)) continue;
        if (s.kind !== 'file' && d.kind !== 'parameter' && d.nameToken.start > offset) continue;
        seen.add(d.name);
        out.push(d);
      }
    }
    return out;
  }

  function tokenAt(offset) {
    for (const t of all) if (t.start <= offset && offset <= t.end && t.type !== 'punct') return t;
    return null;
  }

  return { tokens, comments, decls, references, requires, fileScope, scopes, resolveName, visibleAt, scopeAt, tokenAt, text };
}

// The // comment lines directly above the line containing `offset`.
function docAbove(text, comments, offset) {
  const lineStart = text.lastIndexOf('\n', offset - 1) + 1;
  const lines = [];
  let cursor = lineStart;
  for (let i = comments.length - 1; i >= 0; i--) {
    const c = comments[i];
    if (c.end > cursor || !c.line) continue;
    // Only whitespace between this comment's line end and the cursor line.
    const between = text.slice(c.end, cursor);
    if (!/^[ \t]*\r?\n[ \t]*$/.test(between)) break;
    const cLineStart = text.lastIndexOf('\n', c.start - 1) + 1;
    if (text.slice(cLineStart, c.start).trim() !== '') break;   // a trailing comment on code
    lines.unshift(c.value.replace(/^\/\/ ?/, ''));
    cursor = cLineStart;
  }
  return lines.join('\n').trim();
}

function unquote(s) {
  return s.replace(/^"/, '').replace(/"$/, '').replace(/""/g, '"').replace(/\\(.)/g, (_, c) => ({ n: '\n', t: '\t', r: '\r', '0': '\0' }[c] || c));
}

// Top-level declarations other modules can use (no leading underscore).
function exportsOf(analysis) {
  return analysis.fileScope.decls.filter(d => !d.name.startsWith('_'));
}

// Names used but never declared: not in any scope that can see them, and not
// in `known` (natives and globals the host provides). Lox looks globals up
// when the line runs, so the compiler accepts these and the run fails there
// with "Undefined variable". Returns the reference tokens.
function undefinedNames(analysis, known) {
  const out = [];
  for (const r of analysis.references) {
    if (r.member || r.decl) continue;
    const name = r.token.value;
    if (KEYWORDS.has(name) || known.has(name)) continue;
    out.push(r.token);
  }
  return out;
}

module.exports = { tokenize, analyze, exportsOf, undefinedNames, KEYWORDS };
