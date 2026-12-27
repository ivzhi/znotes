// Runs in znotes-diagram after mermaid.min.js, before any text of a document. engine.rs calls what it returns.
'use strict';
(({ width, metrics }) => {
  const { mermaid } = globalThis;
  mermaid.initialize({
    startOnLoad: false,
    securityLevel: 'strict',
    output: { cssVariables: false, dataAst: true },
    measurer: { id: 'coretext', width: (text, f, style) => width(text, f.family, f.size, f.weight, style), metrics: (f) => metrics(f.family, f.size, f.weight) },
    // Those of the engine, written down: an update must not change them unnoticed.
    limits: { maxSourceLength: 50_000, maxEdges: 5_000, maxNodes: 10_000, maxDepth: 100, maxOutputLength: 4_000_000, maxLayoutWork: 1_500_000 },
  });

  // Nothing makes code out of a string from here on. The text of a document is data for the engine, and this keeps it so
  // even if the engine has a mistake.
  const refuse = () => { throw new TypeError('no code from strings'); };
  const lock = (object, name, value) => Object.defineProperty(object, name, { value, writable: false, enumerable: false, configurable: false });
  for (const f of [function () {}, async function () {}, function* () {}, async function* () {}]) {
    lock(Object.getPrototypeOf(f), 'constructor', refuse);
  }
  for (const name of ['eval', 'Function']) lock(globalThis, name, refuse);
  // There are no timers either: the engine does not need them to draw.
  for (const name of ['WebAssembly', 'ShadowRealm', 'setTimeout', 'setInterval', 'setImmediate']) lock(globalThis, name, undefined);

  /** Words that give a diagram colors of its own, whatever the theme. */
  const COLORS = [
    /^[ \t]*(classDef|style|linkStyle)\b.*\b(fill|stroke|color|background)/m, /\bUpdate(Element|Rel)Style\s*\(/, /^[ \t]*rect\s+(rgb|hsl|#)/m,
    /^[ \t]*box\s+(rgb|hsl|#)/m,
  ];
  /** Lines that start a diagram. */
  const STARTS = /^[ \t]*(sequenceDiagram|flowchart|graph|classDiagram(-v2)?|stateDiagram(-v2)?|erDiagram|C4(Context|Container|Component|Dynamic|Deployment)|gantt|pie|mindmap|timeline|journey|gitGraph|quadrantChart|requirementDiagram)\b[^\n]*$/gm;

  /** Red, green and blue of a color as it is mostly written, or null. */
  function rgb(color) {
    const hex = /^#([\da-f]{3}|[\da-f]{6})$/i.exec(color)?.[1];
    if (hex) return [0, 1, 2].map((i) => parseInt(hex.length === 3 ? hex[i] + hex[i] : hex.slice(i * 2, i * 2 + 2), 16));
    const parts = /^rgba?\(\s*(\d+)[\s,]+(\d+)[\s,]+(\d+)/i.exec(color)?.slice(1).map(Number);
    return parts ?? (/^black$/i.test(color) ? [0, 0, 0] : null);
  }

  /** What the author says about the look: in the front matter and in directives, for all diagrams or for this kind. */
  function look(config) {
    const all = [config, ...Object.values(config).filter((v) => v && typeof v === 'object')];
    const theme = all.map((c) => c.theme).filter((t) => typeof t === 'string').at(-1);
    const variables = all.map((c) => c.themeVariables).find((v) => v && typeof v === 'object');
    if (!theme && !variables) return null;
    const back = rgb(String(variables?.background ?? ''));
    const dark = back ? back[0] * 0.3 + back[1] * 0.59 + back[2] * 0.11 < 110 : /dark/.test(theme ?? '') || variables?.darkMode === true;
    return { dark };
  }

  async function one(text, dark, font) {
    const { config: own, diagramType } = await mermaid.parse(text);
    const theirs = look(own) ?? (COLORS.some((c) => c.test(text)) ? { dark: false } : null);
    const config = { theme: !theirs && dark ? 'dark' : 'default', ...(font ? { fontFamily: font } : {}) };
    const { model } = (await mermaid.prepare(text, { config })).parse;
    const { svg, width, height, warnings } = mermaid.renderSync(text, { config });
    const title = model?.accTitle || model?.title || '';
    return { svg, width, height, kind: diagramType, title: String(title), warnings, backing: theirs ? (theirs.dark ? 2 : 1) : 0 };
  }

  /** More words that may start a diagram are not looked at: each costs a parse. */
  const MOST_STARTS = 50;

  /** Is it a whole diagram? One line is not, unless `;` divides it: some kinds take any words after their name. */
  async function whole(text) {
    if (!/[\n;]\s*[^\s;]/.test(text.trim())) return false;
    return mermaid.parse(text).then(() => true, () => false);
  }

  /**
   * Several diagrams in one block: the engine takes one. The first is drawn if all of them are right. Otherwise a word such
   * as `graph` below a mistake, or in it, would hide the mistake.
   */
  async function draw(text, dark, font) {
    try {
      return { ...await one(text, dark, font), total: 1 };
    } catch (e) {
      const starts = [...text.matchAll(STARTS)].map((m) => m.index).slice(1);
      if (e?.code !== 'SYNTAX' || starts.length > MOST_STARTS) throw e;
      let end = text.length, total = 1;
      for (const start of starts.reverse()) {
        if (await whole(text.slice(start, end))) { end = start; total++; }
      }
      if (total === 1) throw e;
      try {
        return { ...await one(text.slice(0, end), dark, font), total };
      } catch { throw e; }
    }
  }

  let answer = null;
  return {
    /** The answer is there when all promises are done, that is when the call returns to engine.rs. */
    draw(text, dark, font) {
      answer = null;
      draw(text, dark, font).then(
        (d) => { answer = ['drawn', d.width, d.height, d.backing, d.total, d.kind, d.title, d.svg, ...d.warnings.flatMap((w) => [w.code, w.message])]; },
        (e) => { answer = ['failed', e?.code ?? 'INTERNAL', e?.line ?? 0, String(e?.shortMessage ?? e?.message ?? e)]; },
      );
    },
    take: () => answer?.map(String) ?? [],
  };
})
