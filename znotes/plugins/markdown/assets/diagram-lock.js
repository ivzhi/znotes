// Runs in znotes-diagram after the engine is loaded and before any text of a document.
'use strict';
(() => {
  // Nothing makes code out of a string from here on. The text of a document is data for the engine, and this keeps it so
  // even if the engine has a mistake.
  const refuse = () => { throw new TypeError('no code from strings'); };
  const lock = (object, name, value) => Object.defineProperty(object, name, { value, writable: false, enumerable: false, configurable: false });
  for (const f of [function () {}, async function () {}, function* () {}, async function* () {}]) {
    lock(Object.getPrototypeOf(f), 'constructor', refuse);
  }
  for (const name of ['eval', 'Function']) lock(globalThis, name, refuse);
  // There are no timers either: Mermaid does not need them to draw, and PlantUML has its own.
  for (const name of ['WebAssembly', 'ShadowRealm', 'setTimeout', 'setInterval', 'setImmediate']) lock(globalThis, name, undefined);
})()
