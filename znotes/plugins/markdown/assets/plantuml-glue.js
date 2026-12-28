// Runs in znotes-diagram before any text of a document, and loads PlantUML there. engine.rs calls what it returns.
'use strict';
(({ width, metrics, ink, png, load }) => {
  const g = globalThis;
  const SVG = 'http://www.w3.org/2000/svg';

  // ---- Instead of a page -------------------------------------------------------------------------------------

  const escape = (text) => String(text).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);

  /** As much of an element as the engine uses. */
  class Element {
    constructor(name) { this.tagName = name; this.attributes = new Map(); this.children = []; this.style = {}; }
    get ownerDocument() { return page; }
    get firstChild() { return this.children[0] ?? null; }
    get textContent() { return this.children.map((c) => (typeof c === 'string' ? c : c.textContent)).join(''); }
    set textContent(text) { this.children = [String(text)]; }
    setAttribute(name, value) { this.attributes.set(String(name), String(value)); }
    setAttributeNS(_, name, value) { this.setAttribute(name, value); }
    getAttribute(name) { return this.attributes.get(name) ?? null; }
    appendChild(child) { this.children.push(child); return child; }
    removeChild(child) { this.children = this.children.filter((c) => c !== child); return child; }
    /** Of a line of text: this is how the engine finds its height. */
    getBBox() {
      const [family, size] = [this.getAttribute('font-family'), parseFloat(this.getAttribute('font-size'))];
      // WebKit measures at the scale of the screen and counts in parts of 1/64.
      const m = metrics(family, 2 * size, 400);
      return { x: 0, y: -m.ascent / 2, width: width(this.textContent, family, size, 400, 0), height: m.lineHeight / 2 + 1 / 64 };
    }
    write(out) {
      out.push('<', this.tagName);
      for (const [name, value] of this.attributes) out.push(' ', name, '="', escape(value), '"');
      out.push('>');
      for (const c of this.children) if (typeof c === 'string') out.push(escape(c)); else c.write(out);
      out.push('</', this.tagName, '>');
    }
  }

  class Canvas {
    getContext() {
      let picture = null;
      this.toDataURL = () => png(this.width, this.height, picture);
      return {
        createImageData: (w, h) => ({ data: new Uint8ClampedArray(4 * w * h) }),
        putImageData(image) { picture = image.data; },
        /** `font`: `bold 14px sans-serif`. */
        measureText(text) {
          const [, style, size, family] = /^(.*?) ?([\d.]+)px (.*)$/.exec(this.font);
          const font = [family, Number(size), /bold|[6-9]00/.test(style) ? 700 : 400];
          const slant = /italic/.test(style) ? 2 : 0;
          const line = metrics(...font), box = ink(text, ...font, slant);
          return {
            width: width(text, ...font, slant),
            actualBoundingBoxAscent: box.ascent, actualBoundingBoxDescent: box.descent,
            fontBoundingBoxAscent: line.ascent, fontBoundingBoxDescent: line.descent,
          };
        },
      };
    }
  }

  const page = {
    body: new Element('body'), head: new Element('head'),
    createElement: (name) => (name === 'canvas' ? new Canvas() : new Element(name)),
    createElementNS: (_, name) => new Element(name),
    createProcessingInstruction: () => '',
    getElementById: () => null,
    importNode: (node) => node,
  };

  /** Reads what the engine has written itself: emoji, icons and sprites in SVG. */
  class Parser {
    parseFromString(text) {
      const root = new Element('root'), open = [root];
      const plain = (s) => s.replace(/&(lt|gt|quot|apos|amp|#\d+|#x[\da-f]+);/gi, (_, n) => (
        n[0] !== '#' ? { lt: '<', gt: '>', quot: '"', apos: "'", amp: '&' }[n.toLowerCase()]
          : String.fromCodePoint(Math.min(/^#x/i.test(n) ? parseInt(n.slice(2), 16) : Number(n.slice(1)), 0x10ffff))));
      for (const [, close, name, attributes, empty, words] of text.matchAll(/<(\/?)([a-z][\w:.-]*)((?:"[^"]*"|'[^']*'|[^"'>])*?)(\/?)>|<[!?][^>]*>|([^<]+)/gi)) {
        const to = open.at(-1);
        if (words) to.appendChild(plain(words));
        else if (close) { if (open.length > 1) open.pop(); }
        else if (name) {
          // Names of other languages are known only to the author's editor.
          const node = new Element(name.replace(/^svg:/, ''));
          if (!node.tagName.includes(':')) to.appendChild(node);
          for (const [, n, a, b] of attributes.matchAll(/([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g)) if (!n.includes(':') || n === 'xlink:href') node.setAttribute(n, plain(a ?? b));
          if (!empty) open.push(node);
        }
      }
      return { documentElement: root.children.find((c) => c.tagName) ?? null };
    }
  }

  class Serializer {
    serializeToString(root) {
      last = root;
      root.setAttribute('xmlns:xlink', 'http://www.w3.org/1999/xlink');
      const out = [];
      root.write(out);
      return out.join('');
    }
  }
  /** The root element of the last drawing. */
  let last = null;

  /** Of a function and nothing else. They are run by `step`, one after another: time does not matter here. */
  let timers = [], timer = 0;
  const later = (f, ms) => {
    if (typeof f !== 'function') throw new TypeError('a timer takes a function');
    timers.push([++timer, f, Number(ms) || 0]);
    return timer;
  };
  const never = (id) => { timers = timers.filter((t) => t[0] !== id); };
  const quiet = { log() {}, info() {}, warn() {}, error() {} };

  // ---- The engines -------------------------------------------------------------------------------------------

  // Graphviz is WebAssembly in a string. Its script looks for all this only when it starts.
  const own = {
    location: { href: '' }, console: quiet,
    atob(text) {
      const digit = new Uint8Array(128);
      [...'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'].forEach((c, i) => { digit[c.charCodeAt(0)] = i; });
      const at = (i) => digit[text.charCodeAt(i)];
      const out = [], part = [];
      for (let i = 0; i < text.length; i += 4) {
        const n = (at(i) << 18) | (at(i + 1) << 12) | (at(i + 2) << 6) | at(i + 3);
        part.push(n >> 16, (n >> 8) & 255, n & 255);
        if (part.length >= 6000) out.push(String.fromCharCode(...part.splice(0)));
      }
      out.push(String.fromCharCode(...part));
      return out.join('').slice(0, (text.length / 4) * 3 - (/=*$/.exec(text)[0].length));
    },
  };
  Object.assign(g, own);
  // For its /dev/random, which nobody reads. The same text must give the same picture.
  g.crypto = { getRandomValues: (to) => to.fill(4) };
  const { WebAssembly } = g;
  // At once: there is nobody to wait for a background thread.
  WebAssembly.instantiate = async (bytes, imports) => ({ instance: new WebAssembly.Instance(new WebAssembly.Module(bytes), imports) });
  load('viz');
  g.Viz.instance().then((viz) => { g.__plantumlVizInstance = viz; for (const name of Object.keys(own)) delete g[name]; });
  const renderToString = load('plantuml')({ document: page }, page, quiet, later, never, Serializer, Parser);

  let answer = null;
  // ---- What a diagram may include ------------------------------------------------------------------------------

  /** The copy of C4-PlantUML: the text of a file by its name in small letters, without `.puml`. */
  let copy = null;
  function c4(name) {
    copy ??= new Map(load('c4').split('\0').map((f) => { const end = f.indexOf('\n'); return [f.slice(0, end).toLowerCase(), f.slice(end + 1)]; }));
    return copy.get(name.toLowerCase());
  }
  let usedC4 = false;
  /** Its files on GitHub, in any branch or tag. The engine has put the address together already. */
  const HOME = /^https?:\/\/(?:raw\.githubusercontent\.com\/plantuml-stdlib\/C4-PlantUML|github\.com\/plantuml-stdlib\/C4-PlantUML\/(?:raw|blob))(\/[^\s?#\\]+)\/(C4\w*)\.puml(?:\?raw=true)?$/i;
  /** The name of the file, if the address does not go up from the repository, plainly or as `%2e%2e`. */
  function atHome(path) {
    const [, branch, name] = HOME.exec(path) ?? [];
    try { return name && !/\/\.{1,2}(\/|$)/.test(decodeURIComponent(branch).replace(/\\/g, '/')) ? name : null; } catch { return null; }
  }
  /** An address for one file of the copy in another. Nobody has it. */
  const INSIDE = 'https://c4.znotes.invalid/';

  /** For one drawing: texts of files, by numbers from 1, and `<number>\n<path>` → number. Zero is the text itself. */
  let files = [], links = new Map();
  /** What it has come to: which files include a file. */
  let parents = new Map();
  /** What is not given, or includes itself: the answer, whatever the engine says. */
  let refused = null;
  /** Instead of all that: paths, when every file is empty, and in how many diagrams they have been looked for. */
  let collected = null, through = 0;

  /** Is the file one that includes `from`, or `from` itself? */
  function above(file, from, seen = new Set()) {
    if (file === from) return true;
    if (seen.has(from)) return false;
    seen.add(from);
    return [...parents.get(from) ?? []].some((p) => above(file, p, seen));
  }
  function include(from, path) {
    if (collected) { collected.add(path); return ''; }
    const to = links.get(`${from}\n${path}`);
    if (!to) { refused ??= ['ASKED', 0, path, from]; return null; }
    if (above(to, from)) { refused ??= ['CIRCLE', 0, '', to]; return null; }
    parents.set(to, (parents.get(to) ?? new Set()).add(from));
    return files[to - 1];
  }

  g.PLANTUML_FILE_LOADER = (path, from, ok, err) => {
    const name = path.startsWith(INSIDE) ? path.slice(INSIDE.length, -'.puml'.length) : atHome(path);
    const text = name && c4(name);
    // One includes another by its name in the library, and `!define C4 https://…` would change that name.
    if (text) { usedC4 = true; ok(path, text.replace(/^(\s*!include\w*\s+)<C4\/(\w+)>/gm, (_, start, name) => `${start}${INSIDE}${name.toLowerCase()}.puml`)); return; }
    from = Number(from) || 0;
    const its = include(from, path);
    if (its === null) err('it is not given'); else ok(String(links.get(`${from}\n${path}`) ?? 0), its);
  };
  const TABLES = { 'themes.js': 'themes', 'emoji.js': 'emoji', 'openiconic.js': 'openiconic' };
  g.PLANTUML_STDLIB_LOADER = (name, ok, err) => {
    if (Object.hasOwn(TABLES, name)) load(TABLES[name]);
    ok();
  };
  /** `library[name]`, whatever the name is. The engine looks for names in small letters. */
  const table = (get) => new Proxy({}, { has: (_, name) => typeof name === 'string', get: (_, name) => (typeof name === 'string' ? get(name) : undefined) });
  /** Files of a library as lines. PlantUML for computers takes names with `.puml` and without. */
  g.PLANTUML_STDLIB = table((library) => table((name) => {
    const file = name.toLowerCase().replace(/\.puml$/, '');
    const text = library === 'c4' ? c4(file) : include(0, `<${library}/${file}>`);
    if (library === 'c4') usedC4 ||= text !== undefined;
    return text === undefined || text === null ? undefined : library === 'c4' ? linesOf(text) : inside(text);
  }));
  /** The engine may ask for the same file line by line. */
  let split = new Map();
  function linesOf(text) {
    if (!split.has(text)) split.set(text, text.split(/\r\n|\r|\n/));
    return split.get(text);
  }
  /** Lines of a file between `@startuml` and `@enduml`: the engine takes these signs away itself only in other files. */
  let unwrapped = new Map();
  function inside(text) {
    if (!unwrapped.has(text)) {
      const lines = linesOf(text), start = lines.findIndex((l) => START.test(l));
      const end = lines.findIndex((l, i) => i > start && END.test(l));
      unwrapped.set(text, start < 0 ? lines : lines.slice(start + 1, end < 0 ? undefined : end));
    }
    return unwrapped.get(text);
  }
  // ---- What the engine is given and what it gives ----------------------------------------------------------------

  const START = /^\s*[@\\]start([a-z]+)/i, END = /^\s*[@\\]end[a-z]+/i;

  /**
   * All diagrams of a text. Lines before one are there too, so that numbers of lines stay as they are: before the first as
   * they are written, before the others empty. What is between two diagrams belongs to none.
   */
  function diagramsOf(text) {
    const lines = text.split(/\r\n|\r|\n/), out = [];
    for (let at = 0; ;) {
      const start = lines.findIndex((l, i) => i >= at && START.test(l));
      if (start < 0 && out.length) return out;
      const end = lines.findIndex((l, i) => i > Math.max(start, 0) && END.test(l));
      const its = lines.slice(out.length ? start : 0, end < 0 ? undefined : end + 1);
      const word = START.exec(lines[start] ?? '')?.[1].toLowerCase() ?? 'uml';
      out.push({ lines: out.length ? [...Array(start).fill(''), ...its] : its, word });
      if (end < 0 || start < 0) return out;
      at = end + 1;
    }
  }

  /** Words that give a diagram colors of its own, whatever the theme of znotes. C4 has its own always. */
  const COLORS = [
    /^\s*!theme\s+(?!_none_)\S/im, /^\s*skinparam\s+(\w*color\b|monochrome|handwritten)/im, /^\s*skinparam\b[^\n{]*\{[^}]*color/im,
    /<(style|color|back)\b/i, /#[\da-f]{6}\b/i, /\[[^\]\n]*#\w+/, /^\s*\S[^\n]*[ \t]#[a-z]\w*/im, /^\s*#\w+:.*[;|<>\/\]]\s*$/m,
    /\bC4(-PlantUML|_\w+|\/)/, /^\s*sprite\s/m,
  ];

  /** Red, green, blue as the engine writes them, or null for what cannot be seen. */
  function rgb(color) {
    const [, digits, alpha] = /^#([\da-f]{6})([\da-f]{2})?$/i.exec(color ?? '') ?? [];
    return digits && alpha !== '00' ? [0, 2, 4].map((i) => parseInt(digits.slice(i, i + 2), 16)) : null;
  }
  const light = ([r, g, b]) => r * 0.3 + g * 0.59 + b * 0.11 > 128;

  function* all(node) {
    yield node;
    for (const c of node.children) if (typeof c !== 'string') yield* all(c);
  }

  /** Does the picture need a dark sheet? By its own background, or by the letters that stand on nothing. */
  function isDark(root) {
    const own = rgb(/background-color:(#\w+)/.exec(root.getAttribute('style'))?.[1]);
    if (own) return !light(own);
    const boxes = [];
    let balance = 0;
    for (const node of all(root)) {
      const number = (name) => Number(node.getAttribute(name));
      const color = rgb(node.getAttribute('fill'));
      if (!color) continue;
      if (node.tagName === 'rect') boxes.push([number('x'), number('y'), number('x') + number('width'), number('y') + number('height')]);
      else if (node.tagName === 'circle') boxes.push([number('cx') - number('r'), number('cy') - number('r'), number('cx') + number('r'), number('cy') + number('r')]);
      else if (node.tagName === 'ellipse') boxes.push([number('cx') - number('rx'), number('cy') - number('ry'), number('cx') + number('rx'), number('cy') + number('ry')]);
      else if (node.tagName === 'polygon' || node.tagName === 'path') {
        const at = (node.getAttribute('points') ?? node.getAttribute('d') ?? '').match(/-?[\d.]+/g)?.map(Number) ?? [];
        // An arc has other numbers in it, and its box may come out larger. It is about most letters, not about each.
        const [x, y] = [at.filter((_, i) => i % 2 === 0), at.filter((_, i) => i % 2)];
        const least = (list) => list.reduce((a, b) => Math.min(a, b), Infinity), most = (list) => list.reduce((a, b) => Math.max(a, b), -Infinity);
        boxes.push([least(x), least(y), most(x), most(y)]);
      } else if (node.tagName === 'text') {
        const [x, y] = [number('x') + 1, number('y') - 1];
        if (!boxes.slice(-2000).some((b) => b[0] <= x && x <= b[2] && b[1] <= y && y <= b[3])) balance += light(color) ? 1 : -1;
      }
    }
    return balance > 0;
  }

  /** The background that the engine puts under everything. */
  function withoutBackground(root) {
    const color = /background-color:(#\w+)/.exec(root.getAttribute('style'))?.[1];
    if (!color) return;
    root.attributes.delete('style');
    const under = root.children.find((c) => c.tagName === 'rect');
    if (under?.getAttribute('fill') === color) root.removeChild(under);
  }

  /** The kind in the words of Mermaid where it has the same one: diagram.rs has names for them. */
  const KINDS = { gantt: 'gantt', mindmap: 'mindmap', wbs: 'WBS', json: 'JSON', yaml: 'YAML', salt: 'Salt', regex: 'Regex', ebnf: 'EBNF', chen: 'er', chart: 'Chart', nwdiag: 'nwdiag', files: 'Files', git: 'gitGraph' };
  const UML = [
    ['stateDiagram', /^\s*(state\s+["\p{L}_]|\[\*\]\s*[-<])/mu], ['er', /^\s*entity\b[^\n]*\{/m], ['classDiagram', /^\s*((abstract|final|static)\s+)?((class|enum|annotation|abstract)\s+["\p{L}_]|interface\s[^\n]*\{)/mu],
    ['flowchart-v2', /^\s*(start\s*$|:[^\n]*;\s*$)/m],
  ];
  function kind(word, text, root) {
    if (word !== 'uml') return KINDS[word] ?? word;
    if (usedC4) return 'c4';
    for (const node of all(root)) if (node.getAttribute('class')?.startsWith('participant')) return 'sequence';
    return UML.find((k) => k[1].test(text))?.[0] ?? 'PlantUML';
  }

  /**
   * Errors come as pictures. `null`: it is not one. The author may write the same words, so one line is not enough to
   * know an error by. Its lines are right in the picture, and most of what the author writes is in groups. A title, which
   * is a group too, may stand before them.
   */
  function mistake(root, word) {
    const parts = root.children.find((c) => c.tagName === 'g')?.children.filter((c) => c.tagName && c.tagName !== 'g') ?? [];
    const texts = parts.filter((n) => n.tagName === 'text').map((n) => ({ text: n.textContent.replace(/\u00a0/g, ' ').trim(), color: n.getAttribute('fill') }));
    const start = texts[0]?.text ?? '';
    const has = (line) => texts.some((t) => line.test(t.text));
    if (/^Diagram not supported by this release/.test(start) && has(/^Sorry, but the following directive/)) return ['UNSUPPORTED_DIAGRAM', 0, start];
    // Real data are in a frame.
    if (/^(json|yaml)$/.test(word) && parts.length === 1 && /^Your data does not sound like /.test(start)) return ['SYNTAX', 0, start];
    // What has been drawn before a crash may stay there.
    const crash = texts.findIndex((t, i) => /^An error has occurred/.test(t.text) && /^PlantUML \(.*\) has crashed\.$/.test(texts[i + 2]?.text ?? ''));
    if (crash >= 0) return ['INTERNAL', 0, texts[crash].text];
    if (!start.startsWith('PlantUML version ') || texts[0].color !== '#33FF02' || !has(/^\[From /)) return null;
    const line = texts.map((t) => /^\[From textarea \(line (\d+)\)/.exec(t.text)?.[1]).filter(Boolean).at(-1) ?? 0;
    const reason = texts.filter((t) => t.color === '#FF0000' && t.text).map((t) => t.text).join(' ');
    const address = /^cannot include (.+)$/i.exec(reason)?.[1] ?? /^Cannot load theme \S+ in (.+)$/.exec(reason)?.[1];
    return address ? ['MISSING', line, address] : ['SYNTAX', line, reason];
  }

  /** What the engine says when it draws nothing. */
  function refusal(message) {
    if (/Unsupported diagram type/.test(message)) return ['UNSUPPORTED_DIAGRAM', 0, message];
    if (/Diagram too large/.test(message)) return ['LIMIT', 0, message];
    return ['INTERNAL', 0, message];
  }

  /**
   * `dark` is for a diagram without colors of its own. In a text with several all of them are, or none. The first diagram
   * is always drawn; another one only while there are fewer than `most`, and if it would be ready before `until` even
   * though it took as long as the slowest of them.
   */
  function draw(text, dark, until, most) {
    const diagrams = diagramsOf(text), whole = [text, ...files].join('\n');
    const count = Math.min(diagrams.length, MOST_DIAGRAMS, most);
    let began = 0, slowest = 0;
    const more = () => {
      const now = Date.now();
      slowest = Math.max(slowest, now - began);
      return done.length < count && now + slowest <= until;
    };
    let own = COLORS.some((c) => c.test(whole)), done = [];
    const finish = () => { answer = ['drawn', ...together(done, own), done.length, diagrams.length, done[0].kind, done.find((d) => d.title)?.title ?? '', done.svg]; };
    const next = () => {
      const { lines, word } = diagrams[done.length];
      const its = [...lines, ...files].join('\n');
      const failed = (failure) => {
        // Only paths are wanted: the others may have more of them.
        if (collected) {
          done.push(null);
          if (more()) { next(); return; }
          through = done.length < count ? done.length : ALL;
        }
        answer = ['failed', ...failure];
      };
      began = Date.now();
      usedC4 = false;
      parents = new Map();
      timers = [];
      renderToString(lines, (svg) => {
        const root = last;
        if (collected) { failed([]); return; }
        const wrong = mistake(root, word);
        if (wrong) { failed(wrong); return; }
        // Its name was put together from parts.
        if (usedC4 && !own) { own = true; done = []; next(); return; }
        if (!own) { withoutBackground(root); svg = new Serializer().serializeToString(root); }
        const named = [...all(root)].find((n) => n.getAttribute('class') === 'title');
        const title = named ? [...all(named)].filter((n) => n.tagName === 'text').map((n) => n.textContent).join(' ').replace(/\s+/g, ' ').trim() : '';
        const it = { root, svg, title, kind: kind(word, its, root), isDark: own && isDark(root), width: Number(root.getAttribute('width')), height: Number(root.getAttribute('height')) };
        if (done.length && !fits([...done, it])) { finish(); return; }
        done.push(it);
        if (more()) next(); else finish();
      }, (message) => failed(refusal(String(message))), { dark: dark && !own, maxSvgSize: MOST });
    };
    next();
  }

  /** The same number is in include_scan.rs: files of the others are not asked for. */
  const MOST_DIAGRAMS = 20;
  /** As in diagram_wire.rs. */
  const ALL = 0xffffffff;
  /** Between two diagrams, in points. */
  const GAP = 16;

  /** Several pictures as one are within the limits of diagram_wire.rs and svg_clean.rs. One is compared with them there. */
  function fits(list) {
    let [height, bytes, elements] = [0, 0, 0];
    for (const it of list) {
      it.bytes ??= it.svg.length + 2 * (it.svg.match(/[^\0-\x7f]/g)?.length ?? 0);
      it.elements ??= [...all(it.root)].length;
      height += it.height + GAP;
      bytes += it.bytes;
      elements += it.elements;
    }
    return height < MOST && bytes < 3 << 20 && elements < 80_000;
  }

  /** Width, height and backing of all pictures, one under another. The SVG is left in `list.svg`. */
  function together(list, own) {
    const dark = list.every((d) => d.isDark), backing = own ? (dark ? 2 : 1) : 0;
    if (list.length === 1) { list.svg = list[0].svg; return [list[0].width, list[0].height, backing]; }
    const sheet = new Element('svg');
    let y = 0;
    list.forEach(({ root, isDark, width, height }, i) => {
      if (i) y += GAP;
      // Names of elements are the same in each. This version of the engine refers to none of them; a reference follows its name.
      for (const node of all(root)) {
        for (const [name, value] of node.attributes) {
          if (name === 'id') node.setAttribute(name, `d${i}-${value}`);
          else if (name === 'href' || name === 'xlink:href') node.setAttribute(name, value.replace(/^#/, `#d${i}-`));
          else if (value.includes('url(')) node.setAttribute(name, value.replace(/url\((["']?)#/g, `url($1#d${i}-`));
        }
      }
      for (const name of ['xmlns', 'xmlns:xlink']) root.attributes.delete(name);
      root.setAttribute('y', y);
      // Light letters on nothing, next to a light diagram. The color is that of the dark sheet of znotes.
      if (isDark && !dark) {
        const under = new Element('rect');
        for (const [name, value] of Object.entries({ y, width, height, fill: '#1e1e1e' })) under.setAttribute(name, value);
        sheet.appendChild(under);
      }
      sheet.appendChild(root);
      y += height;
    });
    const width = Math.max(...list.map((d) => d.width));
    for (const [name, value] of Object.entries({ xmlns: SVG, width, height: y, viewBox: `0 0 ${width} ${y}` })) sheet.setAttribute(name, value);
    list.svg = new Serializer().serializeToString(sheet);
    return [width, y, backing];
  }
  /** Of a side of a picture, in points: more than `LARGEST_SIDE` of diagram_wire.rs is not shown anyway. */
  const MOST = 100_000;

  return {
    /** Before `draw`: a file that the text includes, and where it is named. */
    give(text) { files.push(text); },
    link(from, path, to) { links.set(`${from}\n${path.startsWith('<') ? path.toLowerCase().replace(/\.puml>$/, '>') : path}`, to); },
    draw(text, dark, font, until, most) { answer = null; draw(text, dark, until, most); },
    /** What the text includes, if every file is empty. The answer starts with the number of diagrams it is about. */
    collect(text, until) { answer = null; collected = new Set(); through = 0; draw(text, false, until, ALL); },
    /** Does the next part of the work. Zero: there is none. */
    step() {
      // A minute and more is how long the engine waits for what does not come.
      const next = timers.findIndex((t) => t[2] < 60_000);
      if (answer || next < 0) { timers = []; return 0; }
      timers.splice(next, 1)[0][1]();
      return 1;
    },
    take() {
      const out = collected ? [through, ...collected] : refused ? ['failed', ...refused] : answer ?? [];
      files = [];
      links = new Map();
      split = new Map();
      refused = collected = null;
      return out.map(String);
    },
  };
})
