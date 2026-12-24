// The page of the preview. Runs in its own world: code from the document cannot run at all, and could not see this one.
// view.rs calls the functions of `zn`; messages go back through `post`.
'use strict';
(() => {
  const main = document.querySelector('main');
  const post = (m) => webkit.messageHandlers.zn.postMessage(m);
  /** One element per section of the document (html.rs), in order. */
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
  }).map(([tag, own]) => [tag, ['data-l', 'data-more', 'title', 'align', 'dir', 'lang', ...own.split(' ').filter(Boolean)]]));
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
  function section(html) {
    const out = document.createElement('div');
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

  /** Index of the first section that ends below the top of the panel. */
  function topSection() {
    let from = 0, to = sections.length;
    while (from < to) {
      const mid = (from + to) >> 1;
      if (sections[mid].getBoundingClientRect().bottom > 0) to = mid; else from = mid + 1;
    }
    return from;
  }

  const marked = (s) => s.querySelectorAll('[data-l]');
  const lineOf = (e) => Number(e.dataset.l) || 0;

  /** What is at the top: section, line inside it, and how far below the top edge that element starts. */
  function place() {
    const index = topSection();
    if (scrollY <= 0 || index >= sections.length) return null;
    let element = sections[index];
    for (const e of marked(element)) {
      if (e.getBoundingClientRect().top > 0) break;
      element = e;
    }
    return { index, element, line: lineOf(element), top: element.getBoundingClientRect().top };
  }

  function go(p) {
    let element = p.element;
    if (!element?.isConnected) {
      element = sections[p.index];
      if (!element) return;
      for (const e of marked(element)) {
        if (lineOf(e) > p.line) break;
        element = e;
      }
    }
    scrollBy(0, element.getBoundingClientRect().top - p.top);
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
    /** Splices of diff.rs: [at, how many to remove, [html, …]]. Sections that did not change stay the same nodes. */
    patch(splices) {
      const at_top = place();
      for (const [at, remove, htmls] of splices) {
        const gone = sections.slice(at, at + remove);
        const made = htmls.map(section);
        const nodes = document.createDocumentFragment();
        made.forEach((s, i) => { if (gone[i]) keepOpen(gone[i], s); nodes.appendChild(s); });
        main.insertBefore(nodes, sections[at + remove] ?? null);
        gone.forEach((s) => s.remove());
        sections.splice(at, remove, ...made);
        if (at_top && at_top.index >= at + remove) at_top.index += made.length - remove;
        else if (at_top && at_top.index >= at) at_top.index = Math.max(0, Math.min(at_top.index, at + made.length - 1));
      }
      if (at_top) go(at_top);
      color();
    },
    go: (index, line, top) => { go({ index, line, top }); color(); },
    font: (size) => document.documentElement.style.setProperty('--size', size + 'px'),
  };

  /** <details> the reader opened or closed stay so when something inside changes. */
  function keepOpen(old, made) {
    const next = made.querySelectorAll('details');
    old.querySelectorAll('details').forEach((d, i) => {
      if (next[i] && String(d.open) !== d.dataset.open) next[i].open = d.open;
    });
  }

  // ---- Reader ----------------------------------------------------------------------------------------------

  let reporting = false;
  addEventListener('scroll', () => {
    if (reporting) return;
    reporting = true;
    setTimeout(() => {
      reporting = false;
      const p = place();
      post(p ? `scroll ${p.index} ${p.line} ${p.top}` : 'scroll 0 0 0');
      color();
    }, 100);
  }, { passive: true });
  addEventListener('resize', color);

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
