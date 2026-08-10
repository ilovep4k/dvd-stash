// Just enough YAML to read a Stash CommunityScrapers file — a line-for-line
// port of the Mac app's YAMLLite.swift. Not a general YAML parser and not
// trying to be: block mappings, block sequences, plain/quoted scalars,
// comments, anchors/aliases, block scalars, and inline flow lists are what
// the 64 movie/group scrapers in that repo actually use.

export class YNode {
  private constructor(
    readonly scalar?: string,
    readonly items?: YNode[],
    readonly entries?: Map<string, YNode>,
  ) {}

  static s(v: string): YNode { return new YNode(v); }
  static l(v: YNode[]): YNode { return new YNode(undefined, v); }
  static m(v: Map<string, YNode>): YNode { return new YNode(undefined, undefined, v); }

  get string(): string | undefined { return this.scalar; }
  get list(): YNode[] | undefined { return this.items; }
  get map(): Map<string, YNode> | undefined { return this.entries; }
  get(key: string): YNode | undefined { return this.entries?.get(key); }
  /** A field that may be written as one item or a list of them. */
  get asList(): YNode[] { return this.items ?? [this]; }
}

interface Line { indent: number; text: string }
interface State { i: number; anchors: Map<string, YNode> }

export function parseYAML(text: string): YNode | null {
  const lines: Line[] = [];
  for (const raw of text.replace(/\r\n/g, '\n').split('\n')) {
    const stripped = stripComment(raw);
    const trimmed = stripped.trim();
    if (!trimmed || trimmed === '---') continue;
    lines.push({ indent: (/^ */.exec(stripped) as RegExpExecArray)[0].length, text: trimmed });
  }
  const st: State = { i: 0, anchors: new Map() };
  return parseBlock(lines, st, 0);
}

/// Strip a trailing `# comment`, but not a `#` inside quotes — XPath carries
/// `#` and cutting there would silently truncate a selector.
function stripComment(line: string): string {
  let quote: string | null = null;
  let out = '';
  let previous = ' ';
  for (const ch of line) {
    if (quote) {
      if (ch === quote) quote = null;
    } else if (ch === '"' || ch === "'") {
      quote = ch;
    } else if (ch === '#' && (previous === ' ' || out === '')) {
      break;
    }
    out += ch;
    previous = ch;
  }
  return out;
}

function parseBlock(lines: Line[], st: State, minIndent: number): YNode {
  if (st.i >= lines.length) return YNode.m(new Map());
  const line = lines[st.i];
  if (line.text.startsWith('- ') || line.text === '-') {
    return parseList(lines, st, line.indent);
  }
  return parseMap(lines, st, minIndent);
}

function parseMap(lines: Line[], st: State, _minIndent: number): YNode {
  const result = new Map<string, YNode>();
  const level = lines[st.i].indent;
  while (st.i < lines.length) {
    const line = lines[st.i];
    if (line.indent < level) break;
    if (line.indent > level) { st.i++; continue; }   // stray deeper line
    if (line.text.startsWith('- ')) break;
    const split = splitKey(line.text);
    if (!split) { st.i++; continue; }
    const key = split[0];
    let rest = split[1];
    st.i++;

    // `key: &name value` records the node under that anchor.
    let anchor: string | null = null;
    if (rest.startsWith('&')) {
      const parts = rest.slice(1).split(/ (.*)/s);
      anchor = parts[0] ?? null;
      rest = parts.length > 1 && parts[1] !== undefined ? parts[1].trim() : '';
    }
    // `key: *name` reuses one.
    if (rest.startsWith('*')) {
      result.set(key, st.anchors.get(rest.slice(1).trim()) ?? YNode.s(''));
      continue;
    }
    if (rest === '|' || rest === '>' || rest === '|-' || rest === '>-') {
      result.set(key, YNode.s(readBlockScalar(lines, st, level, rest.startsWith('>'))));
    } else if (rest === '') {
      // A block under this key is normally indented further — but a SEQUENCE
      // is allowed to sit at the key's own column, which is how postProcess
      // is written throughout CommunityScrapers. Requiring a deeper indent
      // read `replace:` as an empty scalar and dropped the regex silently.
      const next = st.i < lines.length ? lines[st.i] : null;
      const hasBlock = next
        ? next.indent > level || (next.indent === level && next.text.startsWith('- '))
        : false;
      if (hasBlock && next) {
        result.set(key, parseBlock(lines, st, next.indent));
      } else {
        result.set(key, YNode.s(''));
      }
    } else {
      result.set(key, flowOrScalar(rest));
    }
    if (anchor) {
      const node = result.get(key);
      if (node) st.anchors.set(anchor, node);
    }
  }
  return YNode.m(result);
}

function parseList(lines: Line[], st: State, minIndent: number): YNode {
  const items: YNode[] = [];
  while (st.i < lines.length) {
    const line = lines[st.i];
    if (line.indent < minIndent) break;
    if (line.indent > minIndent) { st.i++; continue; }
    if (!line.text.startsWith('- ') && line.text !== '-') break;
    const inline = line.text === '-' ? '' : line.text.slice(2);
    st.i++;

    if (inline === '') {
      if (st.i < lines.length && lines[st.i].indent > minIndent) {
        items.push(parseBlock(lines, st, lines[st.i].indent));
      }
    } else if (splitKey(inline)) {
      // "- key: value" starts a map whose first pair is on the dash line;
      // re-read it as a map at the dash's content column.
      const synthetic: Line[] = [{ indent: minIndent + 2, text: inline }];
      while (st.i < lines.length && lines[st.i].indent > minIndent) {
        synthetic.push(lines[st.i]);
        st.i++;
      }
      const innerState: State = { i: 0, anchors: st.anchors };
      items.push(parseMap(synthetic, innerState, minIndent + 2));
    } else if (inline.startsWith('*')) {
      items.push(st.anchors.get(inline.slice(1)) ?? YNode.s(''));
    } else {
      items.push(flowOrScalar(inline));
    }
  }
  return YNode.l(items);
}

/// `key: value`, honouring quotes so an XPath with a colon in it isn't split
/// in the middle.
function splitKey(text: string): [string, string] | null {
  let quote: string | null = null;
  for (let offset = 0; offset < text.length; offset++) {
    const ch = text[offset];
    if (quote) {
      if (ch === quote) quote = null;
      continue;
    }
    if (ch === '"' || ch === "'") { quote = ch; continue; }
    if (ch === ':') {
      const after = text[offset + 1];
      const isBoundary = after === undefined || after === ' ';
      if (!isBoundary) continue;
      const key = text.slice(0, offset).trim();
      const rest = text.slice(offset + 1).trim();
      return [unquote(key), rest];
    }
  }
  return null;
}

function flowOrScalar(text: string): YNode {
  if (text.startsWith('[') && text.endsWith(']')) {
    const inner = text.slice(1, -1);
    return YNode.l(inner.split(',').map(part => YNode.s(unquote(part.trim()))));
  }
  return YNode.s(unquote(text));
}

function unquote(text: string): string {
  let s = text.trim();
  if (s.length >= 2 && ((s.startsWith('"') && s.endsWith('"'))
    || (s.startsWith("'") && s.endsWith("'")))) {
    const quote = s[0];
    s = s.slice(1, -1);
    if (quote === '"') {
      s = s.replace(/\\"/g, '"').replace(/\\\\/g, '\\');
    } else {
      s = s.replace(/''/g, "'");
    }
  }
  return s;
}

function readBlockScalar(lines: Line[], st: State, parentIndent: number, folded: boolean): string {
  const parts: string[] = [];
  while (st.i < lines.length && lines[st.i].indent > parentIndent) {
    parts.push(lines[st.i].text);
    st.i++;
  }
  return parts.join(folded ? ' ' : '\n');
}
