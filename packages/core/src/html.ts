// Tolerant tag-soup HTML parser — just enough DOM for the mini-xpath in
// xpath.ts. Stand-in for the Mac app's XMLDocument(.documentTidyHTML): real
// pages (unclosed <p>, stray </div>, void elements, entities) must land in a
// tree, never throw. No dependencies by choice — the selectors the scraper
// definitions use need elements, text, attributes and order, nothing more.

export interface HElement {
  kind: 'element';
  name: string;
  attrs: Map<string, string>;
  children: HNode[];
  parent: HElement | null;
  /** Document order, assigned at parse — what "first match" sorts by. */
  ord: number;
}

export interface HText {
  kind: 'text';
  data: string;
  parent: HElement | null;
  ord: number;
}

export type HNode = HElement | HText;

const VOID = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
  'link', 'meta', 'param', 'source', 'track', 'wbr']);
const RAW_TEXT = new Set(['script', 'style']);
// Opening one of these implies the end of an open <p> — the HTML5 rule that
// matters for real pages, where <p> is rarely closed.
const BLOCK = new Set(['address', 'article', 'aside', 'blockquote', 'div', 'dl',
  'fieldset', 'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header',
  'hr', 'li', 'main', 'nav', 'ol', 'p', 'pre', 'section', 'table', 'td', 'th',
  'tr', 'ul']);

const NAMED_ENTITIES: Record<string, string> = {
  amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ',
  mdash: '—', ndash: '–', hellip: '…', rsquo: '’',
  lsquo: '‘', ldquo: '“', rdquo: '”', copy: '©',
  reg: '®', trade: '™', deg: '°', middot: '·',
  eacute: 'é', amp2: '&',
};

export function decodeEntities(s: string): string {
  if (!s.includes('&')) return s;
  return s.replace(/&(#x?[0-9a-fA-F]+|[a-zA-Z][a-zA-Z0-9]*);/g, (all, body: string) => {
    if (body.startsWith('#')) {
      const hex = body[1] === 'x' || body[1] === 'X';
      const code = parseInt(body.slice(hex ? 2 : 1), hex ? 16 : 10);
      return Number.isFinite(code) && code > 0 && code <= 0x10ffff
        ? String.fromCodePoint(code) : all;
    }
    return NAMED_ENTITIES[body.toLowerCase()] ?? all;
  });
}

/** Concatenated descendant text — XPath's string-value of an element. */
export function textContent(n: HNode): string {
  if (n.kind === 'text') return n.data;
  let out = '';
  for (const c of n.children) out += textContent(c);
  return out;
}

/** Serialized markup of a subtree — what gender-marker matching scans. */
export function serialize(n: HNode): string {
  if (n.kind === 'text') return n.data;
  if (n.name === '#root') return n.children.map(serialize).join('');
  let s = '<' + n.name;
  for (const [k, v] of n.attrs) s += ` ${k}="${v}"`;
  s += '>';
  if (VOID.has(n.name)) return s;
  for (const c of n.children) s += serialize(c);
  return s + '</' + n.name + '>';
}

/** Parse tag soup into a tree under a synthetic '#root' element. */
export function parseHTML(html: string): HElement {
  let ord = 0;
  const root: HElement = {
    kind: 'element', name: '#root', attrs: new Map(), children: [], parent: null, ord: ord++,
  };
  const stack: HElement[] = [root];
  const top = () => stack[stack.length - 1];
  const addText = (raw: string) => {
    if (!raw) return;
    top().children.push({ kind: 'text', data: decodeEntities(raw), parent: top(), ord: ord++ });
  };

  let i = 0;
  while (i < html.length) {
    const lt = html.indexOf('<', i);
    if (lt < 0) { addText(html.slice(i)); break; }
    if (lt > i) addText(html.slice(i, lt));

    if (html.startsWith('<!--', lt)) {
      const end = html.indexOf('-->', lt + 4);
      i = end < 0 ? html.length : end + 3;
      continue;
    }
    if (html.startsWith('<!', lt) || html.startsWith('<?', lt)) {
      const end = html.indexOf('>', lt);
      i = end < 0 ? html.length : end + 1;
      continue;
    }
    if (html.startsWith('</', lt)) {
      const end = html.indexOf('>', lt);
      const name = html.slice(lt + 2, end < 0 ? html.length : end)
        .trim().toLowerCase().replace(/[^a-z0-9:-]/g, '');
      i = end < 0 ? html.length : end + 1;
      // Pop to the matching open tag; a stray close tag is ignored.
      for (let d = stack.length - 1; d >= 1; d--) {
        if (stack[d].name === name) { stack.length = d; break; }
      }
      continue;
    }

    const m = /^<([a-zA-Z][a-zA-Z0-9:-]*)/.exec(html.slice(lt));
    if (!m) { addText('<'); i = lt + 1; continue; }
    const name = m[1].toLowerCase();
    let j = lt + m[0].length;
    const attrs = new Map<string, string>();
    let selfClose = false;
    while (j < html.length) {
      while (j < html.length && /\s/.test(html[j])) j++;
      if (html[j] === '>') { j++; break; }
      if (html[j] === '/') { selfClose = true; j++; continue; }
      const am = /^[^\s=/>]+/.exec(html.slice(j));
      if (!am) { j++; continue; }
      const aname = am[0].toLowerCase();
      j += am[0].length;
      while (j < html.length && /\s/.test(html[j])) j++;
      let value = '';
      if (html[j] === '=') {
        j++;
        while (j < html.length && /\s/.test(html[j])) j++;
        const q = html[j];
        if (q === '"' || q === "'") {
          const end = html.indexOf(q, j + 1);
          value = html.slice(j + 1, end < 0 ? html.length : end);
          j = end < 0 ? html.length : end + 1;
        } else {
          const vm = /^[^\s>]*/.exec(html.slice(j));
          value = vm ? vm[0] : '';
          j += value.length;
        }
      }
      if (!attrs.has(aname)) attrs.set(aname, decodeEntities(value));
    }

    impliedEnd(stack, name);
    const el: HElement = { kind: 'element', name, attrs, children: [], parent: top(), ord: ord++ };
    top().children.push(el);
    i = j;
    if (VOID.has(name) || selfClose) continue;
    if (RAW_TEXT.has(name)) {
      const close = html.toLowerCase().indexOf('</' + name, i);
      const text = html.slice(i, close < 0 ? html.length : close);
      if (text) el.children.push({ kind: 'text', data: text, parent: el, ord: ord++ });
      if (close < 0) { i = html.length; continue; }
      const end = html.indexOf('>', close);
      i = end < 0 ? html.length : end + 1;
      continue;
    }
    stack.push(el);
  }
  return root;
}

function impliedEnd(stack: HElement[], opening: string): void {
  while (stack.length > 1) {
    const t = stack[stack.length - 1].name;
    if (t === 'p' && BLOCK.has(opening)) { stack.pop(); continue; }
    if (t === 'li' && opening === 'li') { stack.pop(); continue; }
    if ((t === 'td' || t === 'th')
      && (opening === 'td' || opening === 'th' || opening === 'tr')) { stack.pop(); continue; }
    if (t === 'tr' && opening === 'tr') { stack.pop(); continue; }
    break;
  }
}
