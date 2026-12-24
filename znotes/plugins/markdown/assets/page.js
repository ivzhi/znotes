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
    a: 'href', abbr: '', article: '', aside: '', b: '', bdi: '', bdo: '', big: '', blockquote: '', br: '', caption: '', center: '',
    cite: '', code: '', col: 'span', colgroup: 'span', dd: '', del: '', details: 'open', dfn: '', div: '', dl: '', dt: '', em: '',
    figcaption: '', figure: '', footer: '', h1: '', h2: '', h3: '', h4: '', h5: '', h6: '', header: '', hr: '', i: '', ins: '',
    kbd: '', li: 'value', main: '', mark: '', nav: '', ol: 'start reversed type', p: '', pre: '', q: '', rp: '', rt: '', ruby: '',
    s: '', samp: '', section: '', small: '', span: '', strike: '', strong: '', sub: '', summary: '', sup: '', table: '', tbody: '',
    td: 'colspan rowspan', tfoot: '', th: 'colspan rowspan', thead: '', time: '', tr: '', tt: '', u: '', ul: '', var: '', wbr: '',
  }).map(([tag, own]) => [tag, ['data-l', 'data-n', 'data-more', 'title', 'align', 'dir', 'lang', ...own.split(' ').filter(Boolean)]]));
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
    if (tag === 'details') to.dataset.open = to.open;
    return to;
  }

  /** What the click does is up to links.rs; here only schemes that must not even be in the page are cut off. */
  function safeLink(href) {
    const scheme = /^([^/?#]*?):/.exec(href.replace(/[\u0000-\u0020]/g, ''));
    return !scheme || /^(https?|mailto)$/i.test(scheme[1]);
  }

  /** Images are not loaded yet: a frame with the text and the path. */
  function image(source) {
    const frame = document.createElement('span');
    frame.className = 'img';
    frame.setAttribute('role', 'img');
    const alt = source.getAttribute('alt') || '';
    let path = source.getAttribute('src') || '';
    try { path = decodeURI(path); } catch { /* shown as written */ }
    path = path.length > 200 ? path.slice(0, 200) + '…' : path;
    frame.setAttribute('aria-label', alt || path);
    if (alt) frame.appendChild(document.createElement('span')).textContent = alt;
    if (path) frame.appendChild(document.createElement('code')).textContent = path;
    return frame;
  }

  // Not "on": without content JavaScript the parser drops every attribute that starts like an event handler.
  function checkbox(source) {
    const box = document.createElement('input');
    box.type = 'checkbox';
    box.disabled = true;
    box.checked = source.hasAttribute('done');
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
  function remember() {
    known = scrollY;
    kept = place();
    aim = null;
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

  /** Colors the code on the screen. Colors do not change the layout. */
  function color() {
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
      const at_top = pin();
      for (const [at, remove, added] of splices) {
        const gone = sections.slice(at, at + remove);
        const made = added.map(section);
        const nodes = document.createDocumentFragment();
        made.forEach((s, i) => { if (gone[i]) keepOpen(gone[i], s); nodes.appendChild(s); });
        main.insertBefore(nodes, sections[at + remove] ?? null);
        gone.forEach((s) => s.remove());
        sections.splice(at, remove, ...made);
        if (at_top && at_top.index >= at + remove) at_top.index += made.length - remove;
        else if (at_top && at_top.index >= at) at_top.index = Math.max(0, Math.min(at_top.index, at + made.length - 1));
      }
      if (at_top) restore(at_top);
      remember();
      color();
      return words(kept);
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
    font(size) {
      look();
      document.documentElement.style.setProperty('--size', size + 'px');
      go(kept);
    },
  };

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

  /** `scroll user|self top|end|<section> <line>`. The source follows only what the user did. */
  const report = (who) => post(`scroll ${who} ${words(kept)}`);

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
      const a = linkOf(e);
      if (!a) return;
      e.preventDefault();
      if (type === 'click') post('link ' + a.getAttribute('href'));
    }, true);
  }
  // The menu of a link offers to open or download it past links.rs.
  document.addEventListener('contextmenu', (e) => { if (linkOf(e)) e.preventDefault(); }, true);
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape') post('escape'); });
})();
