// The page of the preview. Runs in its own world: code from the document cannot run at all, and could not see this one.
// view.rs calls the functions of `zn`; messages go back through `post`.
'use strict';
(() => {
  const main = document.querySelector('main');
  const post = (m) => webkit.messageHandlers.zn.postMessage(m);
  /** One element per section of the document (html.rs), in order. `lines`: how many lines of the source it takes. */
  const sections = [];

  // ---- HTML from the document ------------------------------------------------------------------------------

  /** Tags that are let through, with their attributes. Everything on the page is made here, nothing is moved over. */
  const TAGS = new Map(Object.entries({
    a: 'href data-back', abbr: '', article: '', aside: '', b: '', bdi: '', bdo: '', big: '', blockquote: '', br: '', caption: '', center: '',
    cite: '', code: '', col: 'span', colgroup: 'span', dd: '', del: '', details: 'open', dfn: '', div: '', dl: '', dt: '', em: '',
    figcaption: '', figure: '', footer: '', h1: '', h2: '', h3: '', h4: '', h5: '', h6: '', header: '', hr: '', i: '', ins: '',
    kbd: '', li: 'value', main: '', mark: '', nav: '', ol: 'start reversed type', p: '', pre: '', q: '', rp: '', rt: '', ruby: '',
    s: '', samp: '', section: '', small: '', span: '', strike: '', strong: '', sub: '', summary: '', sup: '', table: '', tbody: '',
    td: 'colspan rowspan', tfoot: '', th: 'colspan rowspan', thead: '', time: '', tr: '', tt: '', u: '', ul: '', var: '', wbr: '',
  }).map(([tag, own]) => [tag, ['data-l', 'data-n', 'data-more', 'data-note', 'title', 'align', 'dir', 'lang', ...own.split(' ').filter(Boolean)]]));
  /** Alerts of GitHub (alert.rs). */
  const ALERTS = new Set(['note', 'tip', 'important', 'warning', 'caution']);
  /** Dropped with everything inside. Of other tags the text stays. */
  const DROPPED = new Set(['script', 'style', 'iframe', 'frame', 'frameset', 'svg', 'math', 'link', 'meta', 'base', 'title',
    'object', 'embed', 'applet', 'template', 'audio', 'video', 'canvas']);

  function element(source) {
    const tag = source.localName;
    const to = document.createElement(tag);
    for (const name of TAGS.get(tag)) {
      const value = source.getAttribute(name);
      if (value !== null && (name !== 'href' || safeLink(value))) to.setAttribute(name, value);
    }
    if (tag === 'code') {
      const language = /^language-([\w+#.-]{1,40})$/.exec(source.className);
      if (language) to.dataset.language = language[1].toLowerCase();
    }
    if (tag === 'a') backLink(to);
    if (tag === 'blockquote' && ALERTS.has(source.getAttribute('data-alert'))) to.dataset.alert = source.getAttribute('data-alert');
    if (tag === 'details') to.dataset.open = to.open;
    return to;
  }

  /** From a footnote to the text (html.rs): the arrow alone says nothing to VoiceOver. */
  function backLink(a) {
    if (!a.hasAttribute('data-back')) return;
    a.title = images.back;
    a.setAttribute('aria-label', images.back);
  }

  /** The first line of an alert: the title of the author, always a text, or the name of the alert. */
  function alertTitle(source, kind) {
    const line = document.createElement('p');
    line.className = 'alert-title';
    line.textContent = source.textContent;
    if (!line.textContent) { line.dataset.label = kind; alertLabel(line); }
    return line;
  }

  function alertLabel(line) { line.textContent = images[`alert_${line.dataset.label}`] || ''; }

  /** What the click does is up to links.rs; here only schemes that must not even be in the page are cut off. */
  function safeLink(href) {
    const scheme = /^([^/?#]*?):/.exec(href.replace(/[\u0000-\u0020]/g, ''));
    return !scheme || /^(https?|mailto)$/i.test(scheme[1]);
  }

  // Not "on": without content JavaScript the parser drops every attribute that starts like an event handler.
  function checkbox(source) {
    const box = document.createElement('input');
    box.type = 'checkbox';
    box.checked = source.hasAttribute('done');
    box.at = source.getAttribute('at') || '';
    box.disabled = !/^\d+ \d+$/.test(box.at);
    box.tabIndex = 0; // otherwise Tab skips it, unless the system setting "Keyboard navigation" is on
    return box;
  }

  /** A section from its HTML. Parsed on its own, so an unclosed tag ends here. No recursion: the author sets the depth. */
  function section([html, lines]) {
    const out = document.createElement('div');
    out.lines = lines;
    const parsed = new DOMParser().parseFromString(html, 'text/html'); // runs no scripts, loads nothing
    const stack = [[parsed.body.firstChild, out]];
    while (stack.length) {
      const top = stack[stack.length - 1];
      const [node, to] = top;
      if (!node) { stack.pop(); continue; }
      top[0] = node.nextSibling;
      if (node.nodeType === Node.TEXT_NODE) { to.appendChild(document.createTextNode(node.data)); continue; }
      if (node.nodeType !== Node.ELEMENT_NODE || DROPPED.has(node.localName)) continue;
      if (node.localName === 'img') { to.appendChild(image(node)); continue; }
      if (node.localName === 'zn-diagram') { to.appendChild(diagram(node)); continue; }
      if (node.localName === 'zn-alert') { to.appendChild(alertTitle(node, to.dataset.alert)); continue; }
      if (node.localName === 'zn-check') {
        to.appendChild(checkbox(node));
        to.closest('li')?.classList.add('task'); // `:has()` would do, but makes long lists slow
        continue;
      }
      const inner = TAGS.has(node.localName) ? to.appendChild(element(node)) : to;
      if (node.firstChild) stack.push([node.firstChild, inner]);
    }
    return out;
  }

  // ---- Images ----------------------------------------------------------------------------------------------

  /**
   * Set by view.rs. folder: the document has one, so relative paths lead somewhere; web: images from the web are allowed;
   * version: another one means that files have to be read again; load, save, back, sends, alert_…: texts.
   */
  let images = { folder: false, web: false, version: 0, load: '', save: '', back: '', sends: '' };

  /** An image lives in a holder, which shows the image itself or a frame instead of it. */
  function image(source) {
    const holder = document.createElement('span');
    holder.className = 'pic';
    holder.image = Object.fromEntries(['src', 'alt', 'title', 'width', 'height', 'align'].map((n) => [n, source.getAttribute(n) ?? '']));
    return holder;
  }

  /** Instead of an image: its text, and its path or a note. */
  function frame({ alt, src }, note) {
    const box = document.createElement('span');
    box.className = 'img';
    box.setAttribute('role', 'img');
    let path = src;
    try { path = decodeURI(path); } catch { /* shown as written */ }
    path = path.length > 200 ? path.slice(0, 200) + '…' : path;
    box.setAttribute('aria-label', [alt || path, note].filter(Boolean).join('. '));
    if (alt) box.appendChild(document.createElement('span')).textContent = alt;
    if (note) box.appendChild(document.createElement('span')).textContent = note;
    else if (path) box.appendChild(document.createElement('code')).textContent = path;
    return box;
  }

  function loadButton(box) {
    box.setAttribute('role', 'group'); // what is inside of an image is not read aloud
    const button = box.appendChild(document.createElement('button'));
    button.type = 'button';
    button.textContent = images.load;
    button.tabIndex = 0;
    return box;
  }

  /** Not larger than the author says, than the panel and than the image itself. */
  function limit(img, width, height) {
    const size = (v) => { const m = /^\s*(\d+)(%?)/.exec(v); return m && m[1] + (m[2] || 'px'); };
    if (size(width)) img.style.maxWidth = `min(100%, ${size(width)})`;
    if (size(height) && !height.includes('%')) img.style.maxHeight = size(height);
  }

  // Images that are diagrams: the same ones as for picture.rs.
  const DIAGRAM_FILE = /\.(puml|plantuml|pu|mmd|mermaid|dsl)$/i;
  const ENCODED = /^\/plantuml\/(png|svg|img|uml|txt|utxt|pdf|eps|dpng|dsvg)\/./;
  const decoded = (s) => { try { return decodeURIComponent(s); } catch { return s; } };

  /** Host and path of an address from the web, as they would be asked for. */
  function server(path) {
    try {
      const { hostname, pathname } = new URL(path);
      return [hostname.replace(/\.$/, ''), pathname];
    } catch { return ['', '']; }
  }

  /** A file of a diagram, or an address of plantuml.com with the text in it: the server is never asked for it. */
  function isDiagram(path, scheme) {
    if (!scheme) return DIAGRAM_FILE.test(decoded(path.split(/[?#]/)[0])) || DIAGRAM_FILE.test(decoded(path));
    const [host, rest] = server(path);
    return (host === 'plantuml.com' || host === 'www.plantuml.com') && ENCODED.test(rest);
  }

  /** The warning for an address that has the text of a diagram in it, which loading would send. */
  function warning(path) {
    const [host, rest] = server(path);
    return host === 'mermaid.ink' && /^\/(img|svg|pdf)\//.test(rest) ? images.sends.replace('{}', host) : undefined;
  }

  /** The holder of such an image has a diagram, which reads its text before it asks for the drawing. */
  function picture(holder, path) {
    let made = holder.querySelector(':scope > .diagram');
    if (!made) {
      made = diagramHolder({ language: '', text: '' });
      made.picture = path;
      holder.replaceChildren(made);
    }
    made.measured = holder.image;
    // Also when files are to be read again: what is there stays until the answer.
    made.reread = true;
    made.asked = null;
  }

  /** What a holder shows now stays until the new image is loaded, so nothing blinks. */
  function draw(holder) {
    const { src, alt, title, width, height, align } = holder.image, path = src.trim();
    const turn = holder.turn = (holder.turn || 0) + 1;
    const show = (node) => { if (holder.turn === turn) put(holder, node); };
    const scheme = /^([a-z][a-z\d+.-]*):/i.exec(path)?.[1].toLowerCase();
    const web = scheme === 'http' || scheme === 'https';
    if ((web || !scheme) && isDiagram(path, scheme)) return picture(holder, path);
    if (web && !images.web) return show(loadButton(frame(holder.image, warning(path))));
    if (!path || (scheme && !web)) return show(frame(holder.image));
    if (!web && !images.folder && !path.startsWith('/')) return show(frame(holder.image, images.save));
    const img = new Image();
    img.alt = alt;
    if (title) img.title = title;
    if (align) img.align = align;
    limit(img, width, height);
    img.addEventListener('load', () => show(img));
    img.addEventListener('error', () => show(frame(holder.image)));
    img.src = web ? path : `znotes-md://page/image/${images.version}?${encodeURIComponent(path)}`;
  }

  /**
   * An image alone in a paragraph may be wider than the column of text (page.css): the paragraph gets its width. Not one
   * the author measured in the width of the text.
   */
  function widen(holder) {
    const p = holder.parentNode, img = holder.firstChild;
    if (p?.localName !== 'p' || !holder.image) return;
    const others = [...p.childNodes].some((n) => n !== holder && (n.nodeType !== Node.TEXT_NODE || n.data.trim()));
    const { width, height } = holder.image, lone = img instanceof HTMLImageElement && !others && !width.includes('%');
    p.classList.toggle('lone', lone);
    if (!lone) return;
    const limits = [img.naturalWidth, parseInt(width), height.includes('%') ? NaN : parseInt(height) * img.naturalWidth / img.naturalHeight];
    p.style.setProperty('--wide', Math.min(...limits.filter((n) => n > 0)) + 'px');
  }

  /** What has to appear in holders on the page. Together: every time the page is laid out again. */
  let ready = [], putting = 0;
  function put(holder, node) {
    if (!holder.isConnected) { holder.replaceChildren(node); widen(holder); return; }
    ready.push([holder, node]);
    putting ||= setTimeout(putAll, 10);
  }

  /** Images change the height of the page above and below. The reader must not notice. */
  function putAll() {
    putting = 0;
    look();
    // The start of a diagram stays where it is on the screen when the reader takes another view of it.
    const chosen = ready.find(([holder]) => holder.switched && holder.seen >= holder.switched)?.[0];
    const to = chosen ? null : aim ?? (typeof kept === 'string' ? kept : null);
    const at_top = chosen ? { element: chosen, top: topOf(chosen) } : stay ?? pin();
    const active = document.activeElement;
    for (const [holder, node] of ready) {
      const choosing = active instanceof HTMLSelectElement && holder.contains(active);
      holder.replaceChildren(node);
      if (choosing) holder.querySelector('select')?.focus({ preventScroll: true });
      widen(holder);
    }
    if (chosen) chosen.switched = 0;
    ready = [];
    if (to) go(to); else if (at_top) { restore(at_top); remember(); stay = chosen ? null : at_top; }
    color();
    report('self');
  }

  /** Images and diagrams that are in the old sections already go over to the new ones. */
  function takeOver(gone, made) {
    keepDiagrams(gone, made);
    const old = new Map(), key = (holder) => JSON.stringify(holder.image);
    for (const holder of gone.flatMap((s) => [...s.querySelectorAll('.pic')])) {
      if (!old.has(key(holder))) old.set(key(holder), []);
      old.get(key(holder)).push(holder);
    }
    for (const holder of made.flatMap((s) => [...s.querySelectorAll('.pic')])) {
      const same = old.get(key(holder))?.shift();
      if (same) { holder.replaceWith(same); widen(same); } else draw(holder);
    }
  }

  // ---- Diagrams --------------------------------------------------------------------------------------------

  /**
   * A diagram lives in a holder. `source`: its text and language; `good`: the last picture that was right, with what is
   * under it; `bad`: why there is no picture of the text as it is now; `turn`: the number of its last request; `seen`: the
   * last one that has been answered; `asked`: with what theme; `switched`: the first request for the view that the user has
   * chosen, until it is answered.
   */
  const holders = new Map();
  let lastHolder = 0;
  /** How long a question in the place of another one has to be there before it can be answered. As `READ` of question.rs. */
  const READ = 1000;
  const night = matchMedia('(prefers-color-scheme: dark)');

  function diagram(source) {
    const holder = diagramHolder({ language: source.getAttribute('lang') ?? '', text: source.textContent });
    for (const name of ['l', 'n']) if (source.dataset[name]) holder.dataset[name] = source.dataset[name];
    return holder;
  }

  function diagramHolder(source) {
    const holder = document.createElement('div');
    holder.className = 'diagram';
    Object.assign(holder, {
      source,
      number: ++lastHolder, turn: 0, seen: 0, good: null, bad: null, asked: null, tries: 0, switched: 0,
      question: { said: '', since: -Infinity }, // what can be allowed, and since when it stands in the place of another one
      zoom: null, // pixels of the page in a point of the picture; null: fitted
      sources: new Map(), // the source of each request that has no answer yet
    });
    holder.append(...parts(holder));
    return holder;
  }

  /** What is in a holder. Every text goes on the page as text. */
  function parts(holder) {
    const { number, question, source, good, bad, zoom, note, measured, picture } = holder;
    const out = [];
    const add = (tag, name, text, to) => {
      const node = document.createElement(tag);
      if (name) node.className = name;
      if (text) node.textContent = text;
      if (to) to.appendChild(node); else out.push(node);
      return node;
    };
    /** What can be allowed, each with its list and a button. */
    const asks = (needs, turn, box) => {
      for (const need of needs) {
        add('p', '', need.text, box);
        const list = add('ul', '', '', box);
        for (const name of need.list) add('code', '', name, add('li', '', '', list));
        const button = add('button', '', need.button, box);
        button.type = 'button';
        button.tabIndex = 0;
        button.disabled = Boolean(need.sent);
        // It says which list the reader has seen: another one may be on its way.
        button.press = () => {
          // The second click of a double click may come when the next question is already there.
          if (performance.now() - question.since < READ) return;
          need.sent = button.disabled = true;
          post(`include ${number} ${turn} ${need.what}`);
        };
      }
    };
    // A text with an error may have no list: then it is the one of the old picture, and there is nothing to choose.
    const list = bad?.views.length ? bad : good;
    if (list?.views.length) {
      const select = add('select', '', '', add('div', 'views'));
      select.setAttribute('aria-label', images.view);
      select.disabled = list !== (bad ?? good);
      list.views.forEach((name, i) => { add('option', '', name, select).value = i; });
      select.value = list.view;
      select.addEventListener('change', () => {
        // It says which list the reader has seen: another one may be on its way.
        post(`view ${number} ${list.turn} ${select.value}`);
        viewChanged(holder);
      });
    }
    if (bad) {
      const box = add('div', 'bad');
      if (good) add('p', 'old', bad.old, box);
      if (bad.error) {
        const said = add('p', '', '', box);
        // An image has no code on this page.
        if (bad.line && !picture) {
          const button = add('button', 'line', bad.at, said);
          button.type = 'button';
          button.tabIndex = 0;
          button.press = () => toCode(holder, bad.line, bad.source.text);
          said.append(bad.error.slice(bad.at.length));
        } else said.append(bad.error);
      }
      asks(bad.needs, bad.turn, box);
      add('p', 'engine', bad.engine, box);
    }
    if (good) {
      const figure = add('figure', bad ? 'outdated' : '');
      const sheet = add('div', ('sheet ' + good.back).trim(), '', figure);
      sheet.tabIndex = 0;
      sheet.setAttribute('role', 'group');
      sheet.setAttribute('aria-label', good.label);
      sheet.appendChild(good.image);
      size(good, zoom, measured);
      const tools = add('div', 'tools', '', figure);
      for (const [act, sign] of ACTS) {
        const button = add('button', '', sign, tools);
        button.type = 'button';
        button.tabIndex = 0;
        button.title = images[`act_${act}`];
        button.setAttribute('aria-label', button.title);
        button.dataset.act = act;
        button.dataset.holder = number;
      }
      for (const text of good.captions) add('figcaption', '', text, figure);
      if (note) add('figcaption', '', note, figure);
      // The picture is there without its theme or icons.
      if (good.offers.length && !bad) asks(good.offers, good.turn, add('div', 'offers', '', figure));
    } else if (source.text) {
      add('code', '', source.text, add('pre', ''));
    }
    return out;
  }

  // ---- What is done with a diagram -------------------------------------------------------------------------

  /** The names are those of figures.rs. */
  const ACTS = [['in', '+'], ['out', '−'], ['fit', '↔'], ['open', '⤢'], ['copy', '⧉'], ['save', '↓'], ['svg', '⤓']];
  const STEP = 1.25, LARGEST_ZOOM = 4, SMALLEST_ZOOM = 0.25;

  /** `measured`: what the author of an image says about its size. */
  function size(good, zoom, measured) {
    const { image } = good, sheet = image.parentElement;
    image.style.maxWidth = zoom ? 'none' : '';
    image.style.maxHeight = '';
    image.style.width = zoom ? good.width * zoom + 'px' : '';
    if (!measured) return;
    // A percentage is of the panel, and the sheet is as wide as its picture: it takes the percentage.
    const share = !zoom && measured.width.includes('%');
    if (sheet) sheet.style.width = share ? `${parseInt(measured.width) || 100}%` : '';
    if (zoom) return;
    limit(image, share ? '' : measured.width, measured.height);
    // Only a height: the attributes of the picture would keep its whole width.
    const { maxWidth, maxHeight } = image.style;
    if (!share && !maxWidth && maxHeight) image.style.width = Math.min(good.width, parseInt(maxHeight) * good.width / good.height) + 'px';
  }

  /** 'in', 'out' or 'fit'. The reader stays at the same place. */
  function zoomed(holder, act) {
    const { good } = holder, sheet = good.image.parentElement;
    if (!sheet) return;
    // Of a fitted picture.
    const fit = Math.min(1, sheet.parentElement.clientWidth / good.width);
    const now = holder.zoom ?? good.image.getBoundingClientRect().width / good.width;
    let next = null;
    if (act === 'in') next = Math.min(LARGEST_ZOOM, now * STEP);
    else if (act === 'out') next = Math.max(fit < 1 ? fit : SMALLEST_ZOOM, now / STEP);
    if (next !== null && Math.abs(next - fit) < 0.001) next = null;
    look();
    const at_top = pin();
    holder.zoom = next;
    size(good, next, holder.measured);
    if (at_top) restore(at_top);
    remember();
    color();
    report('self');
  }

  /**
   * The part of a picture under the mouse, as `spot` in diagram_map.rs finds it: the smallest one of those that are seen
   * there. A part: left, top, width and height in points of the picture, the line of the code or 0, the number of a link
   * or -1, how much of its sides around the middle hides what is before it in `spots`.
   */
  function partAt({ image, width, height, spots }, e) {
    const r = image.getBoundingClientRect();
    const x = (e.clientX - r.left) * width / r.width, y = (e.clientY - r.top) * height / r.height;
    const middle = ([left, top, w, h], part) => [left + w * (1 - part) / 2, top + h * (1 - part) / 2, w * part, h * part];
    const has = ([left, top, w, h], x, y) => x >= left && y >= top && x <= left + w && y <= top + h;
    let seen = [];
    for (const s of spots) {
      if (!has(s, x, y)) continue;
      const hides = s[6] > 0 && has(middle(s, s[6]), x, y);
      if (s[4] || s[5] >= 0) {
        if (hides) seen = [];
        seen.push(s);
      } else if (hides) {
        const [left, top, w, h] = middle(s, 0.5);
        seen = seen.filter((under) => has(under, left, top) && has(under, left + w, top + h));
      }
    }
    return seen.reduce((best, s) => (best && s[2] * s[3] > best[2] * best[3] ? best : s), null);
  }
  const linkAt = (holder, e) => {
    const { good } = holder;
    return good && e.target === good.image && !isPicture(holder) ? good.links[partAt(good, e)?.[5]] : undefined;
  };

  /** `line`: of `text`, from 1. When the block has another text by now, or there is no line, it is the first one. */
  function toCode(holder, line, text) {
    const section = sections.findIndex((s) => s.contains(holder));
    post(`source ${section} ${Number(holder.dataset.l) || 0} ${(holder.source.text === text && line) || 1}`);
  }

  /** The diagram that has been opened large last. */
  let opened = null;
  /** A click in the large window. There may be several diagrams with this text. */
  function fromLarge(text, line) {
    const all = [...document.getElementsByClassName('diagram')].filter((h) => !isPicture(h) && h.source.text === text);
    const holder = all.find((h) => h === opened?.deref()) ?? all[0];
    if (holder) toCode(holder, line, text);
  }

  /** `holder`: its number. Without a diagram the plugin says so. */
  function act(name, holder) {
    const it = typeof holder === 'number' ? holders.get(holder)?.deref() : holder;
    if (!it) post('figure none');
    else if (!it.good) post('figure unready');
    else if (name === 'in' || name === 'out' || name === 'fit') zoomed(it, name);
    else {
      const { text } = it.good.source;
      if (name === 'open') opened = new WeakRef(it);
      post(`figure ${name} ${Number(night.matches)} ${it.number} ${from(it.good.source)}\n${text}`);
    }
  }

  /** The language of a source, and where the file of a picture is. */
  const from = ({ language, base }) => (base ? `${language} ${encodeURIComponent(base)}` : language);
  const isPicture = (holder) => Boolean(holder.parentElement?.classList.contains('pic'));

  const holderOf = (node) => (node instanceof Element ? node.closest('.diagram') : null);

  /** For a command of the menu: the diagram with the keyboard, the one at the cursor, or the first one on the screen. */
  function chosen(at, keyboard) {
    // The element stays active when the keyboard leaves the page.
    const focused = keyboard && holderOf(document.activeElement);
    if (focused) return focused;
    if (at && sections[at[0]]) {
      for (const holder of sections[at[0]].getElementsByClassName('diagram')) {
        // The diagram of an image stands where the block of its text does.
        const place = holder.closest('[data-l]')?.dataset ?? {};
        const l = Number(place.l) || 0;
        if (at[1] >= l && at[1] < l + (Number(place.n) || 1)) return holder;
      }
    }
    return [...document.getElementsByClassName('diagram')].find((h) => {
      const r = h.getBoundingClientRect();
      return h.good && r.bottom > 0 && r.top < innerHeight;
    });
  }

  function redraw(holder) {
    const all = document.createDocumentFragment();
    all.append(...parts(holder));
    put(holder, all);
  }

  /** Asks for the pictures of diagrams on the screen and a screen around it. What is there stays until the answer. */
  function askNear() {
    const from = -innerHeight, to = 2 * innerHeight;
    let i = topSection();
    while (i > 0 && sections[i - 1].getBoundingClientRect().bottom > from) i--;
    for (; i < sections.length && sections[i].getBoundingClientRect().top < to; i++) {
      for (const holder of sections[i].getElementsByClassName('diagram')) {
        if (holder.asked === night.matches) continue;
        const r = holder.getBoundingClientRect();
        if (r.bottom > from && r.top < to) ask(holder);
      }
    }
  }

  /** Also of Structurizr: its themes and icons are files too. */
  const INCLUDES = /^\s*(!include|!theme|themes?\s|icon\s|workspace\s+"?extends\b)/im;
  function askAgain(which) {
    for (const holder of document.getElementsByClassName('diagram')) if (which(holder)) holder.asked = null;
    askNear();
  }

  function ask(holder) {
    holder.asked = night.matches;
    holders.set(holder.number, new WeakRef(holder));
    holder.sources.set(++holder.turn, holder.source);
    const request = `${holder.number} ${holder.turn} ${Number(night.matches)}`;
    if (holder.reread) post(`picture ${request} ${holder.picture}`);
    else post(`diagram ${request} ${nth(holder)} ${from(holder.source)}\n${holder.source.text}`);
  }

  /** Which of the diagrams with this text the holder is, from 0; -1: it is not on the page yet. Only for a list of views. */
  function nth(holder) {
    const { language, text } = holder.source;
    if (!/^structurizr/i.test(language)) return 0;
    const all = [...document.getElementsByClassName('diagram')];
    return all.filter((h) => h.source.text === text && h.source.language === language).indexOf(holder);
  }

  /** Another view has been chosen for this holder, on the page or elsewhere. */
  function viewChanged(holder) {
    holder.switched = holder.turn + 1;
    ask(holder);
  }
  night.addEventListener('change', askNear);

  /** The text of an image that is a diagram (picture.rs). */
  function read(number, turn, { note, ...source }) {
    const holder = holders.get(number)?.deref();
    if (!holder || turn !== holder.turn) return;
    Object.assign(holder, { reread: false, note, source });
    ask(holder);
  }

  /** Notes when a question has come to the place of another one. */
  function questioned(holder, needs) {
    const said = needs.length ? JSON.stringify(needs) : holder.question.said;
    if (said !== holder.question.said) {
      holder.question = { said, since: holder.question.said ? performance.now() : -Infinity };
    }
  }

  /** The answer of diagram.rs. One to an older text is better than nothing if it is a picture. */
  function drawn(number, turn, answer) {
    const holder = holders.get(number)?.deref();
    if (!holder) { holders.delete(number); return; }
    // Before the next answer arrives, the holder may have asked many times.
    const asked = holder.sources.get(turn);
    if (turn <= holder.seen || (answer.needs && turn < holder.turn)) return;
    holder.seen = turn;
    for (const old of holder.sources.keys()) if (old <= turn) holder.sources.delete(old);
    // Only what went wrong has it, maybe empty.
    const switched = holder.switched > 0 && turn >= holder.switched;
    if (answer.needs) {
      // The picture of another view is not an old one of this.
      if (switched) Object.assign(holder, { good: null, zoom: null });
      holder.bad = { ...answer, turn, source: asked };
      questioned(holder, answer.needs);
      redraw(holder);
      return;
    }
    const image = new Image(answer.width, answer.height);
    image.alt = answer.label;
    image.title = answer.engine;
    image.addEventListener('load', () => {
      if (holder.seen !== turn) return;
      if (switched) holder.zoom = null;
      holder.good = { ...answer, turn, image, source: asked };
      holder.bad = null;
      holder.tries = 0;
      questioned(holder, answer.offers);
      redraw(holder);
    });
    // The plugin does not keep pictures for ever.
    image.addEventListener('error', () => { if (holder.turn === turn && holder.tries++ < 2) ask(holder); });
    image.src = `znotes-md://page/diagram/${answer.number}`;
  }

  /** The same diagram stays as it is. One with a new text shows its old picture until there is a new one. */
  function keepDiagrams(gone, made) {
    // Those of images go over with their images.
    const all = (list) => list.flatMap((s) => [...s.getElementsByClassName('diagram')]).filter((h) => !isPicture(h));
    let old = all(gone);
    const left = [];
    for (const holder of all(made)) {
      const { language, text } = holder.source;
      const same = old.find((o) => o.source.text === text && o.source.language === language);
      if (!same) { left.push(holder); continue; }
      old = old.filter((o) => o !== same);
      for (const name of ['l', 'n']) if (holder.dataset[name]) same.dataset[name] = holder.dataset[name]; else delete same.dataset[name];
      holder.replaceWith(same);
    }
    for (const holder of left) {
      const before = old.shift();
      if (!before) break;
      // It is the same place for the plugin too: requests for the old text are not needed any more.
      const { number, turn, seen, good, bad, question, zoom, sources, switched } = before;
      Object.assign(holder, { number, turn, seen, good, bad, question, zoom, sources, switched });
      holder.replaceChildren(...parts(holder));
      // Now, with its new text: the reader is looking at it, or the picture is on its way there anyway.
      if (before.asked !== null) ask(holder);
    }
  }

  // ---- Place in the document -------------------------------------------------------------------------------

  /** Index of the first section that ends below the top of the panel, by more than a rounding error. */
  function topSection() {
    let from = 0, to = sections.length;
    while (from < to) {
      const mid = (from + to) >> 1;
      if (sections[mid].getBoundingClientRect().bottom > 1) to = mid; else from = mid + 1;
    }
    return from;
  }

  /**
   * Blocks of a section that know their place in the source: { element, l: first line, n: lines }, from top to bottom,
   * one for a line. Between them everything is in proportion.
   */
  const marks = (s) => {
    if (!s.marks) {
      s.marks = [{ element: s, l: 0, n: s.lines }];
      const closed = s.querySelector('details:not([open])');
      for (const element of s.querySelectorAll('[data-l]')) {
        if (closed && element.closest('details:not([open])')) continue; // not on the page
        const l = Number(element.dataset.l) || 0, n = Number(element.dataset.n) || 1, last = s.marks.at(-1);
        if (l === last.l) last.n = n; // an item and the paragraph in it
        else if (l > last.l) s.marks.push({ element, l, n });
      }
    }
    return s.marks;
  };
  addEventListener('toggle', (e) => {
    const s = sections.find((s) => s.contains(e.target));
    if (s) s.marks = null;
  }, true);

  const topOf = (e) => e.getBoundingClientRect().top;
  const lowest = () => document.documentElement.scrollHeight - innerHeight;

  /** Mark `k` of a section as lines from `l` to `l + n` between the points `top` and `bottom` of the panel. */
  function block(index, k) {
    const all = marks(sections[index]), { element, l, n } = all[k], next = all[k + 1];
    const after = next?.element ?? sections[index + 1];
    const bottom = after ? topOf(after) : sections[index].getBoundingClientRect().bottom;
    return { l, n: next ? Math.min(n, next.l - l) : n, top: topOf(element), bottom };
  }

  /** Index of the last mark for which `before` holds, at least 0. */
  function lastMark(all, before) {
    let from = 1, to = all.length;
    while (from < to) {
      const mid = (from + to) >> 1;
      if (before(all[mid])) from = mid + 1; else to = mid;
    }
    return from - 1;
  }

  /** The place at the top of the panel: 'top', 'end' or [section, line in it with a fraction]. */
  function place() {
    if (scrollY <= 0 || !sections.length) return 'top';
    const index = topSection();
    if (scrollY >= lowest() - 1 || index >= sections.length) return 'end';
    // A block within a point of the edge is at the edge: positions are rounded to pixels.
    const b = block(index, lastMark(marks(sections[index]), (m) => topOf(m.element) <= 1));
    const part = b.top > -1 || b.bottom <= b.top ? 0 : Math.min(1, -b.top / (b.bottom - b.top));
    return [index, b.l + part * b.n];
  }

  /** The point of the panel where a line of a section is, and the block around it. */
  function point(index, line) {
    const b = block(index, lastMark(marks(sections[index]), (m) => m.l <= line));
    const part = Math.max(0, Math.min(1, (line - b.l) / Math.max(1, b.n)));
    return { ...b, y: b.top + part * (b.bottom - b.top) };
  }

  /** Scroll position and place, as of the last look. A scroll event with the same position is not the user's. */
  let known = 0, kept = 'top', width = innerWidth;
  /** Where the page was sent, until something else moves it. Near the end it may not get there: the panel is too high. */
  let aim = null;
  /** The same for a place inside a block: a pin. Many small corrections of rounded positions would add up without it. */
  let stay = null;
  function remember() {
    known = scrollY;
    kept = place();
    aim = stay = null;
  }

  function go(to) {
    if (to === 'top') scrollTo(0, 0);
    else if (to === 'end') scrollTo(0, lowest());
    else if (sections[to[0]]) scrollBy(0, point(...to).y);
    remember();
    aim = to;
  }

  /** The block at the top and how far from the edge it starts: a change of other blocks must not move it by a pixel. */
  function pin() {
    const index = topSection();
    if (scrollY <= 0 || index >= sections.length) return null;
    const all = marks(sections[index]), mark = all[lastMark(all, (m) => topOf(m.element) <= 0)];
    return { index, element: mark.element, l: mark.l, top: topOf(mark.element) };
  }

  function restore(p) {
    let element = p.element;
    if (!element.isConnected) {
      if (!sections[p.index]) return;
      const all = marks(sections[p.index]);
      element = all[lastMark(all, (m) => m.l <= p.l)].element;
    }
    scrollBy(0, topOf(element) - p.top);
  }

  // ---- Code colors -----------------------------------------------------------------------------------------

  /** Longer blocks stay plain: coloring runs on the page's only thread. */
  const LONGEST_CODE = 100_000;

  /** Colors the code on the screen, which does not change the layout, and asks for diagrams. */
  function color() {
    askNear();
    for (let i = topSection(); i < sections.length; i++) {
      if (sections[i].getBoundingClientRect().top > innerHeight) break;
      for (const code of sections[i].querySelectorAll('pre > code[data-language]')) {
        const r = code.getBoundingClientRect();
        if (r.bottom < 0) continue;
        if (r.top > innerHeight) break;
        const language = code.dataset.language;
        delete code.dataset.language;
        if (!hljs.getLanguage(language) || code.textContent.length > LONGEST_CODE) continue;
        // highlight.js escapes the text; what it returns is its own <span class="hljs-…">.
        code.innerHTML = hljs.highlight(code.textContent, { language, ignoreIllegals: true }).value;
      }
    }
  }

  // ---- Called from view.rs ---------------------------------------------------------------------------------

  globalThis.zn = {
    /**
     * Splices of diff.rs: [at, how many to remove, [[html, lines], …]]. Sections that did not change stay the same nodes.
     * Returns the place, as `report` does.
     */
    patch(splices) {
      look();
      patches++;
      const at_top = pin();
      for (const [at, remove, added] of splices) {
        const gone = sections.slice(at, at + remove);
        const made = added.map(section);
        const focus = focused(gone);
        takeOver(gone, made);
        const nodes = document.createDocumentFragment();
        made.forEach((s, i) => { if (gone[i]) keepOpen(gone[i], s); nodes.appendChild(s); });
        main.insertBefore(nodes, sections[at + remove] ?? null);
        gone.forEach((s) => s.remove());
        if (focus) focusable(made[focus[0]])[focus[1]]?.focus({ preventScroll: true });
        sections.splice(at, remove, ...made);
        if (at_top && at_top.index >= at + remove) at_top.index += made.length - remove;
        else if (at_top && at_top.index >= at) at_top.index = Math.max(0, Math.min(at_top.index, at + made.length - 1));
      }
      if (at_top) restore(at_top);
      remember();
      color();
      return words(kept);
    },
    setup(settings) {
      images = settings;
      document.querySelectorAll('.pic').forEach(draw);
      document.querySelectorAll('a[data-back]').forEach(backLink);
      document.querySelectorAll('.alert-title[data-label]').forEach(alertLabel);
      askAgain((holder) => holder.bad || INCLUDES.test(holder.source.text));
    },
    /** Something that diagrams waited for is there. */
    again() { askAgain((holder) => holder.bad || holder.good?.offers.length); },
    act,
    /** A command of the menu; `at`: where the cursor is, or null; `keyboard`: the page has it. */
    command: (name, at, keyboard) => act(name, chosen(at, keyboard)),
    source: fromLarge,
    /** A short message at the bottom of the panel. */
    say(text) {
      const note = document.getElementById('note');
      note.textContent = text;
      clearTimeout(noting);
      noting = setTimeout(() => { note.textContent = ''; }, 4000);
    },
    go: (to) => { go(to); color(); report('self'); },
    /** Scrolls to a part of the document, from one place to another, unless it is visible already. */
    show(from, to) {
      if (!sections[from[0]] || !sections[to[0]]) return;
      const a = point(...from), b = point(...to), line = 2 * parseFloat(getComputedStyle(document.body).fontSize);
      // Places inside a block are a guess, so there must be some room around them, as far as the block goes.
      const top = Math.max(a.top, a.y - line), bottom = Math.max(Math.min(b.bottom, b.y + line), top + 1);
      const seen = Math.min(bottom, innerHeight) - Math.max(top, 0);
      if (seen >= Math.min(bottom - top, 2 * line) - 1) return;
      scrollBy(0, a.y - innerHeight / 4);
      remember();
      color();
      report('self');
    },
    drawn,
    read,
    view(number) {
      const holder = holders.get(number)?.deref();
      // One that is gone from the page has a text of before.
      if (holder?.isConnected) viewChanged(holder);
    },
    /** The keyboard goes to the list of views; `at` and `keyboard` as for `command`. */
    list(at, keyboard) {
      const holder = chosen(at, keyboard);
      (holder?.querySelector('select') ?? document.querySelector('.diagram select'))?.focus();
    },
    /** Size of the font and the margins, as in the editor; the width of the text, in 'characters', 'percent' or 'none'. */
    sizes(font, margin, unit = 'none', width = 0) {
      look();
      document.documentElement.classList.toggle('column', unit !== 'none');
      // An average character of a text is narrower than a digit, which is what `ch` means.
      document.documentElement.style.setProperty('--column', unit === 'percent' ? `${width}cqi` : `calc(${width} * 0.78ch)`);
      document.documentElement.style.setProperty('--size', font + 'px');
      document.documentElement.style.setProperty('--margin', margin + 'px');
      go(kept);
    },
  };

  let noting = 0;

  /** Which section and what in it has the keyboard: after an update the same place gets it again. */
  const focusable = (s) => (s ? [...s.querySelectorAll('a[href], button, input, select, summary, .sheet')] : []);
  function focused(gone) {
    const i = gone.findIndex((s) => s.contains(document.activeElement));
    return i < 0 ? null : [i, focusable(gone[i]).indexOf(document.activeElement)];
  }

  /** <details> the reader opened or closed stay so when something inside changes. */
  function keepOpen(old, made) {
    const next = made.querySelectorAll('details');
    old.querySelectorAll('details').forEach((d, i) => {
      if (next[i] && String(d.open) !== d.dataset.open) next[i].open = d.open;
    });
  }

  // ---- Reader ----------------------------------------------------------------------------------------------

  const words = (p) => (typeof p === 'string' ? p : p.join(' '));
  let coloring = 0;

  /** How many times the page was patched. */
  let patches = 0;
  /**
   * `scroll user|self <patches> top|end|<section> <line>`. The source follows only what the user did. The message may come
   * before the answer of the last patch, and the number tells which sections it means.
   */
  const report = (who) => post(`scroll ${who} ${patches} ${words(kept)}`);

  /** Has the user scrolled? The event, one in a frame, may still be on its way when a call comes. */
  function look() {
    if (Math.abs(scrollY - known) < 1) return;
    // The page got shorter or the panel higher, and WebKit moved the page to its new end.
    if (known > lowest() + 1 && scrollY >= lowest() - 1) { known = scrollY; return; }
    remember();
    report('user');
    coloring ||= setTimeout(() => { coloring = 0; color(); }, 100);
  }
  addEventListener('scroll', look, { passive: true });

  addEventListener('resize', () => {
    look();
    // With another width lines break at other places; with another height the page may get closer to its aim, or not so close.
    if (innerWidth !== width) { width = innerWidth; go(aim ?? kept); } else if (aim) go(aim);
    color();
  });

  const linkOf = (e) => (e.target instanceof Element ? e.target.closest('a[href]') : null);
  for (const type of ['click', 'auxclick']) {
    document.addEventListener(type, (e) => {
      // The browser has changed the box already; it goes back, and the text decides.
      if (type === 'click' && e.target instanceof HTMLInputElement) {
        const box = e.target;
        post(`check ${box.checked ? 0 : 1} ${sections.findIndex((s) => s.contains(box))} ${box.at}`);
        e.preventDefault();
        return;
      }
      const holder = holderOf(e.target);
      const button = holder && e.target.closest('button[data-act]');
      // A click on the picture opens a link or goes to the code; one on a button does only what the button says. Other
      // things in a diagram, such as «Allow», are like anywhere else.
      // An image that is a diagram has no code to go to.
      if (holder && (button || (e.target.closest('.sheet') && !isPicture(holder)))) {
        if (type === 'click' && button) act(button.dataset.act, holder);
        else if (type === 'click') {
          const { good } = holder, link = linkAt(holder, e);
          if (link !== undefined) post('link ' + link);
          else toCode(holder, e.target === good.image ? partAt(good, e)?.[4] : 0, good.source.text);
        }
        e.preventDefault();
        return;
      }
      // An image may be in a link.
      if (e.target instanceof HTMLButtonElement) {
        if (type === 'click') { if (e.target.press) e.target.press(); else post('load'); }
        e.preventDefault();
        return;
      }
      const a = linkOf(e);
      if (!a) return;
      e.preventDefault();
      if (type === 'click') post('link ' + a.getAttribute('href'));
    }, true);
  }
  // Where a link leads is seen before the click.
  document.addEventListener('mousemove', (e) => {
    const holder = holderOf(e.target);
    if (!holder?.good || e.target !== holder.good.image) return;
    const title = linkAt(holder, e) ?? holder.good.engine;
    if (e.target.title !== title) e.target.title = title;
  }, { passive: true });
  // The menu of a link offers to open or download it past links.rs.
  document.addEventListener('contextmenu', (e) => { if (linkOf(e)) e.preventDefault(); }, true);
  document.addEventListener('contextmenu', (e) => {
    const holder = holderOf(e.target);
    if (holder?.good && e.target.closest('figure')) post(`context ${holder.number}`);
  }, true);
  const KEYS = { '=': 'in', '+': 'in', '-': 'out', 0: 'fit' };
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') post('escape');
    const holder = holderOf(e.target);
    if (!holder) return;
    // Return on a button presses it.
    if (e.key === 'Enter' && e.target.classList.contains('sheet')) act('open', holder);
    else if (e.metaKey && !e.ctrlKey && !e.altKey && Object.hasOwn(KEYS, e.key)) act(KEYS[e.key], holder);
    else return;
    // Otherwise the menu of the app takes it: it changes the font of the editor.
    e.preventDefault();
  });
})();
