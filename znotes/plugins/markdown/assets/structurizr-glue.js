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
  function block(rows, most) {
    const lines = [];
    let [w, h] = [0, 0];
    for (const [text, size, bold, gap] of rows) {
      if (!text) continue;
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
    const out = [`digraph{compound=true;rankdir=${direction};nodesep=0.7;ranksep=0.8;splines=polyline;node[shape=box,fixedsize=true,label=""];edge[arrowsize=0.8];`];
    // Rust has limited how deep they are.
    const write = (at) => {
      for (const [i, node] of inside.get(at)) {
        if (node) { out.push(`n${i}[width=${inches(node.w)},height=${inches(node.h)}];`); continue; }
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
    return viz.renderJSON(dot);
  }

  // ---- The picture -------------------------------------------------------------------------------------------

  const n1 = (n) => String(Math.round(n * 10) / 10);
  const words = ({ lines }, x, y, fill, anchor) => lines.map((l) => (
    `<text x="${n1(x)}" y="${n1(y + l.y)}" font-size="${l.size}"${l.bold ? ' font-weight="bold"' : ''} text-anchor="${anchor}" fill="${fill}">${escape(l.line)}</text>`)).join('');
  /** A label stands over lines, and what is under it is hardly seen. */
  const under = ({ w, h }, x, y, colors) => `<rect x="${n1(x - 3)}" y="${n1(y - 1)}" width="${n1(w + 6)}" height="${n1(h + 2)}" fill="${colors.back}" fill-opacity="0.88"/>`;
  /** `it`: what the scene says about it. The plugin decides which address is a link (diagram_map.rs). */
  const from = ({ line, url }, content) => {
    const part = `<g data-line="${Number(line)}">${content}</g>`;
    return url ? `<a href="${escape(url)}">${part}</a>` : part;
  };

  /** How much more place a shape needs than its text: at the sides, above and below. */
  const MORE = { box: [0, 0, 0], person: [0, 34, 0], cylinder: [0, 16, 6], pipe: [14, 0, 0] };
  function shape(kind, x, y, w, h, look) {
    const [l, t, r, b] = [x, y, x + w, y + h].map(n1);
    if (kind === 'person') {
      const middle = n1(x + w / 2);
      return `<rect x="${l}" y="${n1(y + 30)}" width="${n1(w)}" height="${n1(h - 30)}" rx="20" ${look}/><circle cx="${middle}" cy="${n1(y + 20)}" r="20" ${look}/>`;
    }
    if (kind === 'cylinder') {
      const [half, top, end] = [n1(w / 2), n1(y + 8), n1(y + h - 8)];
      return `<path d="M${l} ${top}A${half} 8 0 0 1 ${r} ${top}V${end}A${half} 8 0 0 1 ${l} ${end}Z" ${look}/><path d="M${l} ${top}A${half} 8 0 0 0 ${r} ${top}" ${look}/>`;
    }
    if (kind === 'pipe') {
      const [half, left, right] = [n1(h / 2), n1(x + 8), n1(x + w - 8)];
      return `<path d="M${right} ${t}A8 ${half} 0 0 1 ${right} ${b}H${left}A8 ${half} 0 0 1 ${left} ${t}Z" ${look}/><path d="M${right} ${t}A8 ${half} 0 0 0 ${right} ${b}" ${look}/>`;
    }
    return `<rect x="${l}" y="${t}" width="${n1(w)}" height="${n1(h)}" rx="3" ${look}/>`;
  }

  const DASHES = { solid: '', dashed: ' stroke-dasharray="7 5"', dotted: ' stroke-dasharray="2 4"' };

  /** How far below the top of its box a person is there: the head is only in the middle. */
  function down(node, [x, y], its) {
    if (node?.shape !== 'person') return 0;
    const [middle, center] = its.pos.split(',').map(Number), side = Math.abs(x - middle);
    return Math.abs(center + node.h / 2 - y) < 2 && side > 14 && side < node.w / 2 - 6 ? 30 : 0;
  }

  function draw(scene, dark) {
    count = 0;
    const colors = dark ? DARK : LIGHT;
    for (const n of scene.nodes) {
      n.shape = Object.hasOwn(MORE, n.shape) ? n.shape : 'box';
      n.block = block([[n.name, 14, true, 0], [n.about, 10, false, 2], [n.text, 11, false, 8]], 200);
      const [side, above, below] = MORE[n.shape];
      n.w = Math.max(150, n.block.w + 2 * (PADDING + side));
      n.h = Math.max(60, n.block.h + 2 * PADDING - 4) + above + below;
    }
    for (const f of scene.frames) f.block = block([[f.name, 13, true, 0], [f.about, 10, false, 2]], 260);
    for (const r of scene.relations) r.block = block([[r.text, 11, false, 0], [r.about, 9, false, 2]], 160);

    const result = layout(scene);
    const numbers = (text) => text.split(',').map(Number);
    const [, , W, H] = numbers(result.bb);
    const known = new Map((result.objects ?? []).map((o) => [o.name, o]));
    const [frames, lines, nodes, labels] = [[], [], [], []];

    scene.frames.forEach((f, i) => {
      const [x0, y0, x1, y1] = numbers(known.get(`cluster_${i}`).bb);
      const dash = f.group ? ' stroke-dasharray="6 4"' : '';
      const edge = f.edge ?? (f.back ? darker(f.back) : colors.dim), behind = { back: f.back ?? colors.back };
      // The look is meant for the page of Structurizr: what cannot be seen on this one gets another color.
      const isSeen = f.fore && Math.abs(light(f.fore) - light(behind.back)) > 60;
      const fore = isSeen ? f.fore : f.back ? readable(f.back) : colors.dim;
      frames.push(from(f, `<rect x="${n1(x0)}" y="${n1(H - y1)}" width="${n1(x1 - x0)}" height="${n1(y1 - y0)}" rx="4" fill="${f.back ?? 'none'}" stroke="${edge}"${dash}/>`));
      const [x, y] = [x0 + 10, H - y0 - f.block.h - 8];
      labels.push(from(f, under(f.block, x, y, behind) + words(f.block, x, y, fore, 'start')));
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
      lines.push(from(r, `<path d="M${point([start[0], start[1] - reach])}${reach ? `L${point(start)}` : ''}C${curve.slice(1).map(point).join(' ')}${more ? `L${point(touch)}L${point(last)}` : ''}" fill="none" stroke="${fore}" stroke-width="1.4"${DASHES[r.dash] ?? ''}/>`
        + `<path d="M${point(end)}L${point([last[0] - dx, last[1] + dy])}L${point([last[0] + dx, last[1] - dy])}Z" fill="${fore}"/>`));
      if (e.lp && r.block.lines.length) {
        const [x, y] = numbers(e.lp), { w, h } = r.block;
        labels.push(from(r, under(r.block, x - w / 2, H - y - h / 2, colors) + words(r.block, x, H - y - h / 2, r.fore ?? colors.dim, 'middle')));
      }
    }
    scene.nodes.forEach((n, i) => {
      const [x, y] = numbers(known.get(`n${i}`).pos);
      const [left, top] = [x - n.w / 2, H - y - n.h / 2], [, above, below] = MORE[n.shape];
      const back = n.back ?? colors.fill;
      const edge = n.edge ?? (n.back ? darker(n.back) : colors.edge);
      const fore = n.fore ?? (n.back ? readable(n.back) : colors.fore);
      const middle = top + above + (n.h - above - below - n.block.h) / 2;
      nodes.push(from(n, shape(n.shape, left, top, n.w, n.h, `fill="${back}" stroke="${edge}"`) + words(n.block, x, middle, fore, 'middle')));
    });

    // What the author says about the whole view.
    const about = block([[scene.title, 14, true, 0], [scene.text, 11, false, 4]], Math.max(W, 400));
    const more = about.lines.length ? about.h + MARGIN : 0;
    const [w, h] = [Math.max(W, about.w) + 2 * MARGIN, H + more + 2 * MARGIN];
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${n1(w)}" height="${n1(h)}" viewBox="${-MARGIN} ${-MARGIN} ${n1(w)} ${n1(h)}" font-family="${escape(font)}">`
      + [...frames, ...lines, ...nodes, ...labels].join('') + words(about, 0, H + MARGIN, colors.fore, 'start') + '</svg>';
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
