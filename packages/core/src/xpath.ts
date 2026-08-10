// Mini-XPath over html.ts's tree — exactly the subset the scraper
// definitions in scrapers/*.json|yml use, verified by enumerating every
// selector there: //tag[...], .//a[...], ./td[N], @attr steps, text() steps,
// following-sibling::x[N], parent::x and .., predicates of the forms
// [@a='v'], [contains(@a,'v')], [contains(text(),'v')], [contains(translate(
// @a,'A','a'),'v')], [self::p or self::div], [not(.//a)], [tag[...]], [N],
// and `or`/`and` between them. Anything else throws, and the engine treats a
// throw as "no nodes" — the same shape as libxml refusing a bad expression.
//
// ponytail: not a general XPath. Unions (a|b), position()/last(), and
// preceding axes are unsupported until a definition in the wild needs them.

import type { HElement, HNode } from './html.js';
import { textContent } from './html.js';

export interface AttrNode {
  kind: 'attr';
  name: string;
  value: string;
  owner: HElement;
  ord: number;
}

export type XNode = HNode | AttrNode;

export function stringValue(n: XNode): string {
  if (n.kind === 'attr') return n.value;
  if (n.kind === 'text') return n.data;
  return textContent(n);
}

// ---------------------------------------------------------------------------
// AST

type Axis = 'child' | 'descendant-or-self' | 'self' | 'parent' | 'following-sibling' | 'attribute';
type Test = { t: 'name'; name: string } | { t: 'any' } | { t: 'text' } | { t: 'node' };
interface Step { axis: Axis; test: Test; preds: Pred[] }
type Pred = { p: 'index'; n: number } | { p: 'expr'; e: Expr };
type Expr =
  | { e: 'or'; l: Expr; r: Expr }
  | { e: 'and'; l: Expr; r: Expr }
  | { e: 'not'; x: Expr }
  | { e: 'eq'; l: Val; r: Val }
  | { e: 'contains'; l: Val; r: Val }
  | { e: 'val'; v: Val };
type Val =
  | { v: 'attr'; name: string }
  | { v: 'lit'; s: string }
  | { v: 'text' }
  | { v: 'translate'; src: Val; from: string; to: string }
  | { v: 'path'; path: Path };
interface Path { fromRoot: boolean; steps: Step[] }

// ---------------------------------------------------------------------------
// Parser

class Cur {
  constructor(readonly s: string, public i = 0) {}
  ws(): void { while (this.i < this.s.length && /\s/.test(this.s[this.i])) this.i++; }
  peek(str: string): boolean { return this.s.startsWith(str, this.i); }
  eat(str: string): boolean {
    if (this.peek(str)) { this.i += str.length; return true; }
    return false;
  }
  done(): boolean { return this.i >= this.s.length; }
  fail(why: string): never {
    throw new Error(`xpath: ${why} at ${this.i} in "${this.s}"`);
  }
}

// No ':' in names — it would swallow "self::p" whole. Colon-qualified names
// only appear inside string literals in the definitions.
const NAME = /^[a-zA-Z_][a-zA-Z0-9_.-]*/;

function parsePath(c: Cur): Path {
  c.ws();
  let fromRoot = false;
  const steps: Step[] = [];
  if (c.eat('//')) {
    fromRoot = true;
    steps.push({ axis: 'descendant-or-self', test: { t: 'node' }, preds: [] });
  } else if (c.peek('/')) {
    c.eat('/');
    fromRoot = true;
  }
  for (;;) {
    const step = parseStep(c);
    if (!step) {
      if (steps.length === 0) c.fail('expected a step');
      break;
    }
    steps.push(step);
    if (c.eat('//')) {
      steps.push({ axis: 'descendant-or-self', test: { t: 'node' }, preds: [] });
      continue;
    }
    if (c.eat('/')) continue;
    break;
  }
  return { fromRoot, steps };
}

function parseStep(c: Cur): Step | null {
  let axis: Axis | null = null;
  let test: Test | null = null;
  if (c.eat('..')) {
    axis = 'parent'; test = { t: 'node' };
  } else if (c.peek('.')) {
    c.eat('.');
    axis = 'self'; test = { t: 'node' };
  } else if (c.eat('@')) {
    const m = NAME.exec(c.s.slice(c.i)) ?? (c.eat('*') ? null : c.fail('attribute name'));
    if (m) { c.i += m[0].length; test = { t: 'name', name: m[0].toLowerCase() }; }
    else test = { t: 'any' };
    axis = 'attribute';
  } else if (c.eat('*')) {
    axis = 'child'; test = { t: 'any' };
  } else if (c.peek('text()')) {
    c.eat('text()');
    axis = 'child'; test = { t: 'text' };
  } else {
    const m = NAME.exec(c.s.slice(c.i));
    if (!m) return null;
    // Named axis? "following-sibling::", "self::", "parent::", "child::" …
    if (c.s.startsWith('::', c.i + m[0].length)) {
      const named = m[0] as Axis;
      if (!['child', 'self', 'parent', 'following-sibling', 'attribute',
        'descendant-or-self'].includes(named)) c.fail(`axis ${m[0]}`);
      axis = named;
      c.i += m[0].length + 2;
      if (c.eat('*')) test = { t: 'any' };
      else if (c.peek('text()')) { c.eat('text()'); test = { t: 'text' }; }
      else if (c.peek('node()')) { c.eat('node()'); test = { t: 'node' }; }
      else if (c.eat('@')) {
        const am = NAME.exec(c.s.slice(c.i)) ?? c.fail('attribute name');
        c.i += am[0].length;
        axis = 'attribute';
        test = { t: 'name', name: am[0].toLowerCase() };
      } else {
        const nm = NAME.exec(c.s.slice(c.i)) ?? c.fail('node test');
        c.i += nm[0].length;
        test = { t: 'name', name: nm[0].toLowerCase() };
      }
    } else {
      axis = 'child';
      test = { t: 'name', name: m[0].toLowerCase() };
      c.i += m[0].length;
    }
  }
  const preds: Pred[] = [];
  while (c.peek('[')) preds.push(parsePredicate(c));
  return { axis, test, preds };
}

function parsePredicate(c: Cur): Pred {
  // Take the balanced [...] body, honouring quotes, then parse it.
  const start = c.i + 1;
  let depth = 0;
  let quote: string | null = null;
  let end = -1;
  for (let i = c.i; i < c.s.length; i++) {
    const ch = c.s[i];
    if (quote) {
      if (ch === quote) quote = null;
      continue;
    }
    if (ch === '"' || ch === "'") quote = ch;
    else if (ch === '[') depth++;
    else if (ch === ']') {
      depth--;
      if (depth === 0) { end = i; break; }
    }
  }
  if (end < 0) c.fail('unclosed [');
  const body = c.s.slice(start, end);
  c.i = end + 1;
  if (/^\s*\d+\s*$/.test(body)) return { p: 'index', n: parseInt(body, 10) };
  const inner = new Cur(body);
  const e = parseOr(inner);
  inner.ws();
  if (!inner.done()) inner.fail('trailing content in predicate');
  return { p: 'expr', e };
}

function word(c: Cur, w: string): boolean {
  c.ws();
  if (!c.peek(w)) return false;
  const after = c.s[c.i + w.length];
  if (after !== undefined && /[a-zA-Z0-9_-]/.test(after)) return false;
  c.i += w.length;
  return true;
}

function parseOr(c: Cur): Expr {
  let l = parseAnd(c);
  while (word(c, 'or')) l = { e: 'or', l, r: parseAnd(c) };
  return l;
}

function parseAnd(c: Cur): Expr {
  let l = parsePrimary(c);
  while (word(c, 'and')) l = { e: 'and', l, r: parsePrimary(c) };
  return l;
}

function parsePrimary(c: Cur): Expr {
  c.ws();
  if (c.eat('not(')) {
    const x = parseOr(c);
    c.ws();
    if (!c.eat(')')) c.fail('expected ) after not(');
    return { e: 'not', x };
  }
  if (c.peek('contains(')) return parseContains(c);
  const l = parseVal(c);
  c.ws();
  if (c.eat('=')) {
    const r = parseVal(c);
    return { e: 'eq', l, r };
  }
  return { e: 'val', v: l };
}

function parseContains(c: Cur): Expr {
  c.eat('contains(');
  const l = parseVal(c);
  c.ws();
  if (!c.eat(',')) c.fail('expected , in contains()');
  const r = parseVal(c);
  c.ws();
  if (!c.eat(')')) c.fail('expected ) in contains()');
  return { e: 'contains', l, r };
}

function parseVal(c: Cur): Val {
  c.ws();
  const q = c.s[c.i];
  if (q === '"' || q === "'") {
    const end = c.s.indexOf(q, c.i + 1);
    if (end < 0) c.fail('unclosed string');
    const s = c.s.slice(c.i + 1, end);
    c.i = end + 1;
    return { v: 'lit', s };
  }
  if (c.eat('@')) {
    const m = NAME.exec(c.s.slice(c.i)) ?? c.fail('attribute name');
    c.i += m[0].length;
    return { v: 'attr', name: m[0].toLowerCase() };
  }
  if (c.peek('text()') && !c.s.startsWith('text()[', c.i) && !c.s.startsWith('text()/', c.i)) {
    c.eat('text()');
    return { v: 'text' };
  }
  if (c.peek('translate(')) {
    c.eat('translate(');
    const src = parseVal(c);
    c.ws();
    if (!c.eat(',')) c.fail('expected , in translate()');
    const from = parseVal(c);
    c.ws();
    if (!c.eat(',')) c.fail('expected , in translate()');
    const to = parseVal(c);
    c.ws();
    if (!c.eat(')')) c.fail('expected ) in translate()');
    if (from.v !== 'lit' || to.v !== 'lit') c.fail('translate() wants literal maps');
    return { v: 'translate', src, from: from.s, to: to.s };
  }
  return { v: 'path', path: parsePath(c) };
}

// ---------------------------------------------------------------------------
// Evaluation

function nodeKey(n: XNode): string {
  return n.kind === 'attr' ? `${n.owner.ord}@${n.name}` : String(n.ord);
}

function matches(n: XNode, test: Test): boolean {
  switch (test.t) {
    case 'node': return true;
    case 'text': return n.kind === 'text';
    case 'any': return n.kind === 'element';
    case 'name':
      if (n.kind === 'element') return n.name === test.name;
      if (n.kind === 'attr') return n.name === test.name;
      return false;
  }
}

function descendantsAndSelf(n: XNode, out: XNode[]): void {
  out.push(n);
  if (n.kind === 'element') for (const ch of n.children) descendantsAndSelf(ch, out);
}

function candidates(node: XNode, step: Step): XNode[] {
  const out: XNode[] = [];
  switch (step.axis) {
    case 'self':
      if (node.kind !== 'attr' && matches(node, step.test)) out.push(node);
      break;
    case 'parent': {
      const p = node.kind === 'attr' ? node.owner : node.parent;
      if (p && matches(p, step.test)) out.push(p);
      break;
    }
    case 'child':
      if (node.kind === 'element') {
        for (const ch of node.children) if (matches(ch, step.test)) out.push(ch);
      }
      break;
    case 'descendant-or-self': {
      if (node.kind === 'attr') break;
      const all: XNode[] = [];
      descendantsAndSelf(node, all);
      for (const n of all) if (matches(n, step.test)) out.push(n);
      break;
    }
    case 'following-sibling': {
      if (node.kind === 'attr') break;
      const siblings = node.parent?.children ?? [];
      const at = siblings.indexOf(node);
      if (at >= 0) {
        for (const s of siblings.slice(at + 1)) if (matches(s, step.test)) out.push(s);
      }
      break;
    }
    case 'attribute':
      if (node.kind === 'element') {
        for (const [name, value] of node.attrs) {
          if (step.test.t === 'any'
            || (step.test.t === 'name' && step.test.name === name)) {
            out.push({ kind: 'attr', name, value, owner: node, ord: node.ord });
          }
        }
      }
      break;
  }
  return out;
}

function rootOf(node: XNode): HElement {
  let el: HElement | null = node.kind === 'attr' ? node.owner
    : node.kind === 'element' ? node : node.parent;
  if (!el) throw new Error('xpath: detached text node');
  while (el.parent) el = el.parent;
  return el;
}

function evalPath(path: Path, ctx: XNode): XNode[] {
  let set: XNode[] = [path.fromRoot ? rootOf(ctx) : ctx];
  for (const step of path.steps) {
    const out: XNode[] = [];
    const seen = new Set<string>();
    for (const node of set) {
      let cands = candidates(node, step);
      for (const pred of step.preds) {
        if (pred.p === 'index') {
          cands = pred.n - 1 < cands.length ? [cands[pred.n - 1]] : [];
        } else {
          cands = cands.filter(n => evalExpr(pred.e, n));
        }
      }
      for (const n of cands) {
        const key = nodeKey(n);
        if (!seen.has(key)) { seen.add(key); out.push(n); }
      }
    }
    set = out;
  }
  return set.sort((a, b) => a.ord - b.ord);
}

function evalExpr(e: Expr, ctx: XNode): boolean {
  switch (e.e) {
    case 'or': return evalExpr(e.l, ctx) || evalExpr(e.r, ctx);
    case 'and': return evalExpr(e.l, ctx) && evalExpr(e.r, ctx);
    case 'not': return !evalExpr(e.x, ctx);
    case 'eq': return valStr(e.l, ctx) === valStr(e.r, ctx);
    case 'contains': return valStr(e.l, ctx).includes(valStr(e.r, ctx));
    case 'val':
      if (e.v.v === 'path') return evalPath(e.v.path, ctx).length > 0;
      if (e.v.v === 'attr') return ctx.kind === 'element' && ctx.attrs.has(e.v.name);
      return valStr(e.v, ctx).length > 0;
  }
}

function valStr(v: Val, ctx: XNode): string {
  switch (v.v) {
    case 'lit': return v.s;
    case 'attr': return ctx.kind === 'element' ? (ctx.attrs.get(v.name) ?? '') : '';
    case 'text': {
      // libxml semantics: a node-set used as a string is its FIRST node.
      if (ctx.kind !== 'element') return '';
      const first = ctx.children.find(ch => ch.kind === 'text');
      return first && first.kind === 'text' ? first.data : '';
    }
    case 'translate': {
      const src = valStr(v.src, ctx);
      let out = '';
      for (const ch of src) {
        const at = v.from.indexOf(ch);
        if (at < 0) out += ch;
        else if (at < v.to.length) out += v.to[at];
        // else: translate() deletes chars beyond the `to` map.
      }
      return out;
    }
    case 'path': {
      const nodes = evalPath(v.path, ctx);
      return nodes.length ? stringValue(nodes[0]) : '';
    }
  }
}

const cache = new Map<string, Path>();

/** Evaluate an xpath against a context node. Throws on unsupported syntax. */
export function evaluate(xpath: string, context: XNode): XNode[] {
  let path = cache.get(xpath);
  if (!path) {
    const c = new Cur(xpath);
    path = parsePath(c);
    c.ws();
    if (!c.done()) c.fail('trailing content');
    cache.set(xpath, path);
  }
  return evalPath(path, context);
}
