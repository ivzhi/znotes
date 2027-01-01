// Runs in znotes-diagram before any text of a document, and loads Graphviz there. engine.rs calls what it returns.
// The text of Structurizr itself is read in Rust (src/bin/znotes-diagram/structurizr): here is only how a view looks.
'use strict';
(({ width, metrics, load }) => {
  const g = globalThis;

  // Graphviz is WebAssembly in a string. Its script looks for all this only when it starts. As in plantuml-glue.js.
  const own = {
    location: { href: '' }, console: { log() {}, info() {}, warn() {}, error() {} },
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
    // For its /dev/random, which nobody reads. The same text must give the same picture.
    crypto: { getRandomValues: (to) => to.fill(4) },
  };
  Object.assign(g, own);
  const { WebAssembly } = g;
  // At once: there is nobody to wait for a background thread.
  WebAssembly.instantiate = async (bytes, imports) => ({ instance: new WebAssembly.Instance(new WebAssembly.Module(bytes), imports) });
  load('viz');
  let viz = null;
  g.Viz.instance().then((it) => { viz = it; for (const name of Object.keys(own)) delete g[name]; });

  // ---- Texts -------------------------------------------------------------------------------------------------

  const FONT = 'Helvetica, sans-serif';
  /** Around the picture, and inside of a shape. */
  const MARGIN = 16, PADDING = 16;
  /** Lines of text in one picture: svg_clean.rs takes 100 000 elements. */
  const MOST_LINES = 20_000;
  class Limit extends Error { code = 'LIMIT'; }

  const escape = (text) => String(text).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
  let font = FONT, count = 0;
  const wide = (text, size, bold) => width(text, font, size, bold ? 700 : 400, 0);

  /** As many characters of a word as go into a line, at least one. */
  function fitting(all, size, bold, most) {
    let from = 1, to = all.length;
    while (from < to) {
      const middle = (from + to + 1) >> 1;
      if (wide(all.slice(0, middle).join(''), size, bold) <= most) from = middle; else to = middle - 1;
    }
    return from;
  }

  function wrapped(text, size, bold, most) {
    const out = [];
    for (const part of text.split('\n')) {
      let line = '';
      for (let word of part.split(/\s+/)) {
        const next = line ? `${line} ${word}` : word;
        if (wide(next, size, bold) <= most) { line = next; continue; }
        if (line) out.push(line);
        while (word && wide(word, size, bold) > most) {
          const all = [...word], end = fitting(all, size, bold, most);
          if (end >= all.length) break;
          out.push(all.slice(0, end).join(''));
          if (count + out.length > MOST_LINES) throw new Limit('too many lines');
          word = all.slice(end).join('');
        }
        line = word;
      }
      if (line) out.push(line);
      if (count + out.length > MOST_LINES) throw new Limit('too many lines');
    }
    count += out.length;
    return out;
  }

  /** Lines under each other. `rows`: a text, its size, is it bold, how far it is from the one before it. */
  function block(rows, most, scale = 1) {
    const lines = [];
    let [w, h] = [0, 0];
    for (const [text, plain, bold, gap] of rows) {
      if (!text) continue;
      const size = Math.round(plain * scale * 10) / 10;
      const { ascent, lineHeight } = metrics(font, size, bold ? 700 : 400);
      if (lines.length) h += gap;
      for (const line of wrapped(text, size, bold, most)) {
        lines.push({ line, size, bold, y: h + ascent });
        h += lineHeight;
        w = Math.max(w, wide(line, size, bold));
      }
    }
    return { lines, w, h };
  }

  // ---- Colors ------------------------------------------------------------------------------------------------

  /** Those of the app, when the author has not given any. `back` is what the picture stands on (page.css). */
  const LIGHT = { back: '#ffffff', fill: '#f6f8fa', edge: '#59636e', fore: '#1f2328', dim: '#59636e' };
  const DARK = { back: '#1e1e1e', fill: '#2a2a2c', edge: '#9da5ae', fore: '#e6e6e6', dim: '#9da5ae' };
  const parts = (color) => [1, 3, 5].map((i) => parseInt(color.slice(i, i + 2), 16));
  const darker = (color) => '#' + parts(color).map((n) => Math.floor(n * 0.7).toString(16).padStart(2, '0')).join('');
  /** Can be read on this color. */
  const light = (color) => { const [r, green, b] = parts(color); return r * 0.3 + green * 0.59 + b * 0.11; };
  const readable = (color) => (light(color) < 140 ? '#ffffff' : '#1f2328');

  // ---- The layout --------------------------------------------------------------------------------------------

  /** Everything that a text for Graphviz may consist of. No text and no color of a document is ever in it. */
  const DOT = /^digraph\{(?:[\w=.,;{}[\]>"\n -]|<<TABLE BORDER="0" FIXEDSIZE="TRUE" WIDTH="\d+" HEIGHT="\d+"><TR><TD><\/TD><\/TR><\/TABLE>>)*\}$/;
  const DIRECTIONS = ['TB', 'BT', 'LR', 'RL'];
  let dot = '';

  const inches = (n) => (n / 72).toFixed(4);
  /** Room for a label that is drawn here. */
  const room = ({ w, h }) => `<<TABLE BORDER="0" FIXEDSIZE="TRUE" WIDTH="${Math.ceil(w + 6)}" HEIGHT="${Math.ceil(h + 4)}"><TR><TD></TD></TR></TABLE>>`;

  /** Lines between frames go between elements in them, and end at the frames. The first one in each. */
  function leaves(scene) {
    const out = [];
    scene.nodes.forEach((n, i) => {
      for (let f = n.in; f >= 0 && out[f] === undefined; f = scene.frames[f].in) out[f] = `n${i}`;
    });
    return out;
  }

  function layout(scene) {
    const inside = new Map([[-1, []]]);
    scene.frames.forEach((_, i) => inside.set(i, []));
    scene.frames.forEach((f, i) => inside.get(f.in).push([i, null]));
    scene.nodes.forEach((n, i) => inside.get(n.in).push([i, n]));
    const direction = DIRECTIONS.includes(scene.direction) ? scene.direction : 'TB';
    const leaf = leaves(scene);
    // A line from a frame to itself needs something in it to go around.
    const loops = new Set(scene.relations.filter((r) => r.tail >= 0 && r.tail === r.head).map((r) => r.tail));
    // Of autoLayout: 300 of Structurizr is what is there without it.
    const distance = (asked, usual) => (asked === undefined ? usual : Math.max(0.1, Math.round((usual * Number(asked)) / 0.3) / 1000));
    const [ranks, gaps] = [distance(scene.ranks, 0.8), distance(scene.gaps, 0.7)];
    const out = [`digraph{compound=true;rankdir=${direction};nodesep=${gaps};ranksep=${ranks};splines=polyline;node[shape=box,fixedsize=true,label=""];edge[arrowsize=0.8];`];
    // Rust has limited how deep they are.
    const write = (at) => {
      for (const [i, node] of inside.get(at)) {
        // Lines end at a round outline or a slanting one, not at the box around it.
        const form = node && Object.hasOwn(OUTLINES, node.shape) ? `,shape=${OUTLINES[node.shape]}` : '';
        if (node) { out.push(`n${i}[width=${inches(node.w)},height=${inches(node.h)}${form}];`); continue; }
        out.push(`subgraph cluster_${i}{margin=18;labelloc=b;labeljust=l;label=${room(scene.frames[i].block)};`);
        if (loops.has(i)) out.push(`a${i}[width=0.0100,height=0.0100];`);
        write(i);
        out.push('}');
      }
    };
    write(-1);
    scene.relations.forEach((r, i) => {
      const label = r.block.lines.length ? `,label=${room(r.block)}` : '';
      const [from, to] = r.tail >= 0 && r.tail === r.head ? [`a${r.tail}`, `a${r.tail}`]
        : [r.tail < 0 ? `n${Number(r.from)}` : leaf[r.tail], r.head < 0 ? `n${Number(r.to)}` : leaf[r.head]];
      const ends = from === to ? '' : (r.tail < 0 ? '' : `,ltail=cluster_${Number(r.tail)}`) + (r.head < 0 ? '' : `,lhead=cluster_${Number(r.head)}`);
      out.push(`${from}->${to}[id="${i}"${label}${ends}${r.back ? ',dir=back' : ''}];`);
    });
    out.push('}');
    dot = out.join('\n');
    if (!DOT.test(dot)) throw new Error('a wrong layout');
    const result = viz.renderJSON(dot);
    // Beside a very high element Graphviz may find no way for a line, and gives it no coordinates. A straight one needs
    // no way to be found: only such lines are taken from the second answer. The whole of it may stand aside of the first
    // one, so they are moved by as much as an element is.
    const lost = (result.edges ?? []).filter((e) => !e.pos);
    if (lost.length) {
      const straight = viz.renderJSON(dot.replace('splines=polyline', 'splines=line'));
      const node = straight.objects.find((o) => o.pos);
      const [there, here] = [node, result.objects.find((o) => o.name === node.name)].map((o) => o.pos.split(',').map(Number));
      // `pos` is points, some of them after `e,` or `s,`; `lp` is one point.
      const moved = (points) => points?.replace(/([^ ,]+),([^ ,]+)(?= |$)/g, (_, x, y) => `${x - there[0] + here[0]},${y - there[1] + here[1]}`);
      for (const e of lost) {
        const { pos, lp } = straight.edges.find((other) => other.id === e.id);
        Object.assign(e, { pos: moved(pos), lp: moved(lp) });
      }
    }
    return result;
  }

  // ---- The picture -------------------------------------------------------------------------------------------

  const n1 = (n) => String(Math.round(n * 10) / 10);
  const words = ({ lines }, x, y, fill, anchor) => lines.map((l) => (
    `<text x="${n1(x)}" y="${n1(y + l.y)}" font-size="${l.size}"${l.bold ? ' font-weight="bold"' : ''} text-anchor="${anchor}" fill="${fill}">${escape(l.line)}</text>`)).join('');
  /** A label stands over lines, and what is under it is hardly seen. */
  const under = ({ w, h }, x, y, colors) => `<rect x="${n1(x - 3)}" y="${n1(y - 1)}" width="${n1(w + 6)}" height="${n1(h + 2)}" fill="${colors.back}" fill-opacity="0.88"/>`;
  /** The first one is what the scene says about it. The plugin decides which address is a link (diagram_map.rs). */
  const from = ({ line, url }, content, more = '') => {
    const part = `<g data-line="${Number(line)}"${more}>${content}</g>`;
    return url ? `<a href="${escape(url)}">${part}</a>` : part;
  };

  /** How much more place a shape needs than its text: at the sides, above and below. */
  const MORE = {
    box: [0, 0, 0], roundedbox: [0, 0, 0], circle: [0, 0, 0], ellipse: [0, 0, 0], diamond: [0, 0, 0], hexagon: [20, 0, 0],
    person: [0, 34, 0], robot: [0, 34, 0], cylinder: [0, 16, 6], bucket: [12, 8, 0], pipe: [14, 0, 0], folder: [0, 16, 0],
    webbrowser: [0, 22, 0], window: [0, 22, 0], terminal: [0, 22, 0], shell: [0, 22, 0],
    mobiledeviceportrait: [6, 20, 24], mobiledevicelandscape: [24, 6, 6], component: [16, 0, 0],
  };
  /** How many times wider and higher than the box of its text is a shape that has no straight sides. */
  const GROWN = { circle: Math.SQRT2, ellipse: Math.SQRT2, diamond: 2 };
  const OUTLINES = { circle: 'ellipse', ellipse: 'ellipse', diamond: 'diamond' };
  /** What a width, a height, a font, a line or a label of Structurizr is here. */
  const SIZE = 0.5, FONT_SIZE = 24, THICKNESS = 0.7, LABEL = 0.8;
  const scaled = (size) => (size === undefined ? 1 : Number(size) / FONT_SIZE);

  /** An icon is so large on its longer side, and so far from the texts. */
  const ICON = 40, FRAME_ICON = 24, BESIDE = 8;

  /** What is in an element or in the corner of a frame: its texts, and the icon above, below or to the left of them. */
  function content(texts, icon, side, most) {
    if (!icon) return { w: texts.w, h: texts.h, texts, dx: 0, dy: 0 };
    const scale = most / Math.max(icon.w, icon.h), [iw, ih] = [icon.w * scale, icon.h * scale];
    const gap = texts.lines.length ? BESIDE : 0;
    const beside = side === 'left';
    const w = beside ? iw + gap + texts.w : Math.max(iw, texts.w), h = beside ? Math.max(ih, texts.h) : ih + gap + texts.h;
    const at = beside ? [0, (h - ih) / 2] : [(w - iw) / 2, side === 'top' ? 0 : texts.h + gap];
    return {
      w, h, texts, dx: beside ? iw + gap : 0, dy: beside ? (h - texts.h) / 2 : side === 'top' ? ih + gap : 0,
      icon: { address: icon.address, x: at[0], y: at[1], w: iw, h: ih },
    };
  }

  const pictured = ({ icon }, x, y) => (icon
    ? `<image href="${escape(icon.address)}" x="${n1(x + icon.x)}" y="${n1(y + icon.y)}" width="${n1(icon.w)}" height="${n1(icon.h)}"/>` : '');

  /** The size of an element and the lines of its texts. What the author asks for is never less than the texts need. */
  function sized(n, icon) {
    const [side, above, below] = MORE[n.shape], grown = GROWN[n.shape] ?? 1;
    const [wide, high] = [n.wide, n.high].map((size) => (size === undefined ? 0 : Number(size) * SIZE));
    const beside = icon && n.side === 'left' ? ICON + BESIDE : 0;
    const most = wide ? Math.max(40, wide / grown - 2 * (PADDING + side) - beside) : (grown > 1 ? 150 : 200);
    const texts = block([[n.name, 14, true, 0], [n.about, 10, false, 2], [n.text, 11, false, 8]], most, scaled(n.size));
    n.block = content(texts, icon, n.side, ICON);
    const w = n.block.w + 2 * (PADDING + side), h = n.block.h + 2 * PADDING - 4;
    if (n.shape === 'circle') {
      n.w = n.h = Math.max(Math.hypot(w, h), wide || high ? Math.max(wide, high) : 100);
    } else {
      n.w = Math.max(wide || 150, w * grown);
      n.h = Math.max(high || 60, h * grown + above + below);
    }
  }

  function shape(kind, x, y, w, h, look) {
    const [l, t, r, b] = [x, y, x + w, y + h].map(n1);
    const rect = (left, top, width, height, radius) => `<rect x="${n1(left)}" y="${n1(top)}" width="${n1(width)}" height="${n1(height)}" rx="${radius}" ${look}/>`;
    const path = (d) => `<path d="${d}" ${look}/>`;
    const poly = (...points) => path(`M${points.map(([px, py]) => `${n1(px)} ${n1(py)}`).join('L')}Z`);
    const round = (px, py, radius) => `<circle cx="${n1(px)}" cy="${n1(py)}" r="${radius}" ${look}/>`;
    if (kind === 'person') return rect(x, y + 30, w, h - 30, 20) + round(x + w / 2, y + 20, 20);
    if (kind === 'robot') {
      return rect(x, y + 30, w, h - 30, 6) + rect(x + w / 2 - 28, y + 14, 56, 10, 3) + rect(x + w / 2 - 20, y, 40, 40, 6)
        + round(x + w / 2 - 8, y + 18, 3) + round(x + w / 2 + 8, y + 18, 3);
    }
    if (kind === 'cylinder') {
      const [half, top, end] = [n1(w / 2), n1(y + 8), n1(y + h - 8)];
      return path(`M${l} ${top}A${half} 8 0 0 1 ${r} ${top}V${end}A${half} 8 0 0 1 ${l} ${end}Z`) + path(`M${l} ${top}A${half} 8 0 0 0 ${r} ${top}`);
    }
    if (kind === 'pipe') {
      const [half, left, right] = [n1(h / 2), n1(x + 8), n1(x + w - 8)];
      return path(`M${right} ${t}A8 ${half} 0 0 1 ${right} ${b}H${left}A8 ${half} 0 0 1 ${left} ${t}Z`) + path(`M${right} ${t}A8 ${half} 0 0 0 ${right} ${b}`);
    }
    if (kind === 'bucket') {
      const [half, top] = [n1(w / 2), n1(y + 8)];
      return path(`M${l} ${top}A${half} 8 0 0 1 ${r} ${top}L${n1(x + w - 12)} ${b}H${n1(x + 12)}Z`) + path(`M${l} ${top}A${half} 8 0 0 0 ${r} ${top}`);
    }
    if (kind === 'circle' || kind === 'ellipse') {
      return `<ellipse cx="${n1(x + w / 2)}" cy="${n1(y + h / 2)}" rx="${n1(w / 2)}" ry="${n1(h / 2)}" ${look}/>`;
    }
    if (kind === 'diamond') return poly([x + w / 2, y], [x + w, y + h / 2], [x + w / 2, y + h], [x, y + h / 2]);
    if (kind === 'hexagon') {
      return poly([x, y + h / 2], [x + 20, y], [x + w - 20, y], [x + w, y + h / 2], [x + w - 20, y + h], [x + 20, y + h]);
    }
    if (kind === 'folder') return rect(x, y, w * 0.6, 24, 3) + rect(x, y + 12, w, h - 12, 3);
    if (['webbrowser', 'window', 'terminal', 'shell'].includes(kind)) {
      const bar = rect(x, y, w, h, 6) + path(`M${l} ${n1(y + 20)}H${r}`);
      if (kind === 'terminal' || kind === 'shell') return bar + path(`M${n1(x + 8)} ${n1(y + 6)}l6 4l-6 4M${n1(x + 18)} ${n1(y + 15)}h8`);
      const address = kind === 'webbrowser' && w > 48 ? rect(x + 40, y + 5, w - 48, 10, 3) : '';
      return bar + [10, 20, 30].map((dx) => round(x + dx, y + 10, 3)).join('') + address;
    }
    if (kind === 'mobiledeviceportrait') {
      return rect(x, y, w, h, 14) + path(`M${l} ${n1(y + 18)}H${r}M${l} ${n1(y + h - 22)}H${r}`) + round(x + w / 2, y + h - 11, 6);
    }
    if (kind === 'mobiledevicelandscape') {
      return rect(x, y, w, h, 14) + path(`M${n1(x + 20)} ${t}V${b}M${n1(x + w - 22)} ${t}V${b}`) + round(x + w - 11, y + h / 2, 6);
    }
    if (kind === 'component') return rect(x + 8, y, w - 8, h, 3) + rect(x, y + 10, 18, 8, 1) + rect(x, y + 24, 18, 8, 1);
    return rect(x, y, w, h, kind === 'roundedbox' ? 16 : 3);
  }

  const DASHES = { solid: '', dashed: ' stroke-dasharray="7 5"', dotted: ' stroke-dasharray="2 4"' };
  /** The outline of an element or a frame. `usual`: the dashes it has if the author says nothing. */
  const outline = ({ stroke, border }, usual = '') => (stroke === undefined ? '' : ` stroke-width="${n1(Number(stroke) / 2)}"`)
    + (DASHES[border] ?? usual);
  const seen = ({ alpha }) => (alpha === undefined ? '' : ` opacity="${Number(alpha) / 100}"`);

  /** The point at so many percents of a line that is made of straight pieces and curves of Bézier. */
  function along(pieces, percent) {
    const points = [pieces[0][0]];
    for (const piece of pieces) {
      for (let i = 1; i <= 16; i++) {
        let at = piece;
        while (at.length > 1) at = at.slice(1).map((p, j) => [0, 1].map((k) => at[j][k] + (p[k] - at[j][k]) * (i / 16)));
        points.push(at[0]);
      }
    }
    const lengths = points.slice(1).map((p, i) => Math.hypot(p[0] - points[i][0], p[1] - points[i][1]));
    let left = (lengths.reduce((a, b) => a + b, 0) * percent) / 100;
    for (let i = 0; i < lengths.length; i++) {
      if (lengths[i] > 0 && left <= lengths[i]) return [0, 1].map((k) => points[i][k] + (points[i + 1][k] - points[i][k]) * (left / lengths[i]));
      left -= lengths[i];
    }
    return points.at(-1);
  }

  /** How far below the top of its box a person is there: the head is only in the middle. */
  function down(node, [x, y], its) {
    if (node?.shape !== 'person' && node?.shape !== 'robot') return 0;
    const [middle, center] = its.pos.split(',').map(Number), side = Math.abs(x - middle);
    return Math.abs(center + node.h / 2 - y) < 2 && side > 14 && side < node.w / 2 - 6 ? 30 : 0;
  }

  function draw(scene, dark) {
    count = 0;
    const colors = dark ? DARK : LIGHT;
    for (const n of scene.nodes) {
      n.shape = Object.hasOwn(MORE, n.shape) ? n.shape : 'box';
      sized(n, scene.icons[n.icon]);
    }
    for (const f of scene.frames) {
      const texts = block([[f.name, 13, true, 0], [f.about, 10, false, 2]], 260, scaled(f.size));
      f.block = content(texts, scene.icons[f.icon], 'left', FRAME_ICON);
    }
    for (const r of scene.relations) {
      const most = r.wide === undefined ? 160 : Number(r.wide) * LABEL;
      r.block = block([[r.text, 11, false, 0], [r.about, 9, false, 2]], most, scaled(r.size));
    }

    const result = layout(scene);
    const numbers = (text) => text.split(',').map(Number);
    const [, , W, H] = numbers(result.bb);
    const known = new Map((result.objects ?? []).map((o) => [o.name, o]));
    const [frames, lines, nodes, labels] = [[], [], [], []];
    // What is drawn: Graphviz has not kept room for words of a line that the author puts elsewhere on it.
    let [west, north, east, south] = [0, 0, W, H];

    scene.frames.forEach((f, i) => {
      const [x0, y0, x1, y1] = numbers(known.get(`cluster_${i}`).bb);
      const dash = outline(f, f.group ? ' stroke-dasharray="6 4"' : '');
      const edge = f.edge ?? (f.back ? darker(f.back) : colors.dim), behind = { back: f.back ?? colors.back };
      // The look is meant for the page of Structurizr: what cannot be seen on this one gets another color.
      const isSeen = f.fore && Math.abs(light(f.fore) - light(behind.back)) > 60;
      const fore = isSeen ? f.fore : f.back ? readable(f.back) : colors.dim;
      frames.push(from(f, `<rect x="${n1(x0)}" y="${n1(H - y1)}" width="${n1(x1 - x0)}" height="${n1(y1 - y0)}" rx="4" fill="${f.back ?? 'none'}" stroke="${edge}"${dash}/>`, seen(f)));
      const [x, y] = [x0 + 10, H - y0 - f.block.h - 8];
      const { texts, dx, dy } = f.block;
      labels.push(from(f, under(f.block, x, y, behind) + pictured(f.block, x, y) + words(texts, x + dx, y + dy, fore, 'start'), seen(f)));
    });
    for (const e of result.edges ?? []) {
      const r = scene.relations[Number(e.id)];
      const fore = r.fore ?? colors.edge;
      // `e,x,y` is where the arrow ends, or `s,x,y` if it goes back. The rest is a curve of Bézier.
      const all = e.pos.split(' '), tip = all.find((p) => p.startsWith(r.back ? 's,' : 'e,'));
      const curve = all.filter((p) => !/^[se],/.test(p)).map(numbers);
      if (r.back) curve.reverse();
      const [source, target] = r.back ? [r.to, r.from] : [r.from, r.to];
      const point = ([x, y]) => `${n1(x)} ${n1(H - y)}`;
      // Beside the head of a person a line goes on down to the shoulders.
      const start = curve[0], reach = down(scene.nodes[source], start, known.get(`n${source}`));
      const touch = tip ? numbers(tip.slice(2)) : curve.at(-1), more = down(scene.nodes[target], touch, known.get(`n${target}`));
      const last = more ? [touch[0], touch[1] - more + 8] : curve.at(-1), end = [touch[0], touch[1] - more];
      const [dx, dy] = [(end[1] - last[1]) * 0.4, (end[0] - last[0]) * 0.4];
      const thick = r.thick === undefined ? 1.4 : Number(r.thick) * THICKNESS;
      // The head of a thick line is as wide as the line at least.
      const spread = Math.max(1, thick / (0.4 * Math.hypot(end[0] - last[0], end[1] - last[1]) || 1));
      lines.push(from(r, `<path d="M${point([start[0], start[1] - reach])}${reach ? `L${point(start)}` : ''}C${curve.slice(1).map(point).join(' ')}${more ? `L${point(touch)}L${point(last)}` : ''}" fill="none" stroke="${fore}" stroke-width="${n1(thick)}"${DASHES[r.dash] ?? ''}/>`
        + `<path d="M${point(end)}L${point([last[0] - dx * spread, last[1] + dy * spread])}L${point([last[0] + dx * spread, last[1] - dy * spread])}Z" fill="${fore}"/>`, seen(r)));
      if (e.lp && r.block.lines.length) {
        // Where Graphviz has kept room for the words, or where the author wants them.
        const pieces = [[[start[0], start[1] - reach], start]];
        for (let i = 0; i + 3 < curve.length; i += 3) pieces.push(curve.slice(i, i + 4));
        if (more) pieces.push([curve.at(-1), touch], [touch, last]);
        pieces.push([last, end]);
        const [x, y] = r.at === undefined ? numbers(e.lp) : along(pieces, Number(r.at)), { w, h } = r.block;
        [west, north] = [Math.min(west, x - w / 2 - 3), Math.min(north, H - y - h / 2 - 1)];
        [east, south] = [Math.max(east, x + w / 2 + 3), Math.max(south, H - y + h / 2 + 1)];
        labels.push(from(r, under(r.block, x - w / 2, H - y - h / 2, colors) + words(r.block, x, H - y - h / 2, r.fore ?? colors.dim, 'middle'), seen(r)));
      }
    }
    scene.nodes.forEach((n, i) => {
      const [x, y] = numbers(known.get(`n${i}`).pos);
      const [left, top] = [x - n.w / 2, H - y - n.h / 2], [, above, below] = MORE[n.shape];
      const back = n.back ?? colors.fill;
      const edge = n.edge ?? (n.back ? darker(n.back) : colors.edge);
      const fore = n.fore ?? (n.back ? readable(n.back) : colors.fore);
      const middle = top + above + (n.h - above - below - n.block.h) / 2;
      const look = `fill="${back}" stroke="${edge}"${outline(n)}`, { texts, dx, dy, w } = n.block;
      nodes.push(from(n, shape(n.shape, left, top, n.w, n.h, look) + pictured(n.block, x - w / 2, middle)
        + words(texts, x - w / 2 + (dx ? dx + texts.w / 2 : w / 2), middle + dy, fore, 'middle'), seen(n)));
    });

    // What the author says about the whole view.
    const about = block([[scene.title, 14, true, 0], [scene.text, 11, false, 4]], Math.max(W, 400));
    const more = about.lines.length ? about.h + MARGIN : 0;
    const [w, h] = [Math.max(east, about.w) - west + 2 * MARGIN, south - north + more + 2 * MARGIN];
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${n1(w)}" height="${n1(h)}" viewBox="${n1(west - MARGIN)} ${n1(north - MARGIN)} ${n1(w)} ${n1(h)}" font-family="${escape(font)}">`
      + [...frames, ...lines, ...nodes, ...labels].join('') + words(about, 0, south + MARGIN, colors.fore, 'start') + '</svg>';
    return ['drawn', w, h, 0, 1, 1, '', '', svg];
  }

  let answer = null;
  return {
    /** `text`: the scene (scene.rs). */
    draw(text, dark, family) {
      font = family || FONT;
      try {
        answer = draw(JSON.parse(text), dark);
      } catch (e) {
        answer = ['failed', e?.code ?? 'INTERNAL', 0, String(e?.message ?? e)];
      }
    },
    step: () => 0,
    take: () => { const it = answer?.map(String) ?? []; answer = null; return it; },
    /** For tests: what Graphviz has got last. */
    dot: () => [dot],
  };
})
