"use strict";
globalThis.__publr = (() => {
  const host = globalThis.__publr_host;
  const nodes = new WeakSet();
  const node = value => { nodes.add(value); return value; };
  const element = (name, attributes, children) => node({ kind: "element", name, attributes, children });
  const text = value => node({ kind: "text", value });
  const component = (index, attributes, children) => node({ kind: "component", index, attributes, children });
  // A PJSX component: drawn by its own compiled code, its props given as they are.
  const interactive = (index, attributes, children) => node({ kind: "interactive", index, attributes, children });
  // A plugin kind's value keeps its fields and prints as the kind's text.
  const texts = new WeakMap();
  const texted = (value, words) => {
    if (value === null || typeof value !== "object") return value;
    texts.set(value, words);
    Object.defineProperty(value, "toString", { value: () => words });
    return value;
  };
  const api = scope => Object.freeze({
    getEntry: (...args) => host(scope + ".getEntry", args),
    getCollection: (...args) => host(scope + ".getCollection", args),
    getReferences: (...args) => host(scope + ".getReferences", args),
    getReference: (...args) => host(scope + ".getReference", args),
    now: () => host(scope + ".now", []),
    // The language the page is in (`pl`), and the page in every language for a switch.
    locale: () => host(scope + ".locale", []),
    languages: () => host(scope + ".languages", []),
    // Where the app's links start (`/learn`), the same as a whole address, and whether
    // Publr Cloud runs the site.
    base: () => host(scope + ".base", []),
    baseUrl: () => host(scope + ".baseUrl", []),
    managed: () => host(scope + ".managed", []),
    money: (price, currency) => host(scope + ".money", [price, currency]),
    get session() { return host(scope + ".session", []); },
    get visitor() { return host(scope + ".visitor", []); },
    header: name => host(scope + ".header", [name]),
    cookie: name => host(scope + ".cookie", [name]),
    param: name => host(scope + ".param", [name]),
    query: (text, params) => host(scope + ".query", [text, JSON.stringify(params ?? {})]),
    random: bound => host(scope + ".random", [bound]),
    userField: name => host(scope + ".userField", [name]),
    call: (name, input) => host(scope + ".call", [name, input === undefined ? "" : JSON.stringify(input)]),
    get: (type, id) => host(scope + ".get", [type, id]),
    findOne: (type, field, value) => host(scope + ".findOne", [type, field, String(value)]),
    find: (type, where, page) => host(scope + ".find", [type, JSON.stringify(where ?? {}), JSON.stringify(page ?? {})]),
    redirect: path => host(scope + ".redirect", [path]),
    // The file a media field holds: { url, alt, title, width, height, ... } or null.
    media: id => (typeof id === "string" && id !== "" ? host(scope + ".media", [id]) : null),
    // Its address, resized: mediaUrl(record.photo, { w: 800, h: 600, fit: "cover", q: 80 }).
    mediaUrl: (id, size) => {
      const file = typeof id === "string" && id !== "" ? host(scope + ".media", [id]) : null;
      if (!file) return "";
      const pairs = ["w", "h", "fit", "q"].filter(key => size && size[key] != null)
        .map(key => key + "=" + encodeURIComponent(String(size[key])));
      return pairs.length > 0 ? file.url + "?" + pairs.join("&") : file.url;
    },
  });
  // `Publr.t`, `Publr.tn`, `Publr.tx`: the words in the page's language, as components say them.
  const words = values => JSON.stringify(values ?? {});
  const t = (id, values) => host("build.t", ["", id, "", 0, false, words(values)]);
  const tx = (context, id, values) => host("build.t", [context, id, "", 0, false, words(values)]);
  const tn = (one, other, count, values) =>
    host("build.t", ["", one, other, Number(count), true, words(values)]);
  return Object.freeze({ element, text, component, interactive, isNode: value => nodes.has(value),
    texted, textOf: value => texts.get(value),
    api: Object.freeze({ build: api("build"), request: api("request"), t, tn, tx }) });
})();
// Static computations use explicit, tracked time and randomness.
Math.random = () => { throw new Error("Use a seeded generator or Publr.request.random(n)"); };
(() => {
  const NativeDate = Date;
  const trackedTime = () => { throw new Error("Use Publr.build.now() or Publr.request.now()"); };
  globalThis.Date = new Proxy(NativeDate, {
    apply: trackedTime,
    construct(target, args, newTarget) {
      if (args.length === 0) return trackedTime();
      return Reflect.construct(target, args, newTarget);
    }
  });
  Date.now = trackedTime;
  NativeDate.prototype.constructor = Date;
})();
