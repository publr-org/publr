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
  // `money(price)`: its text as a String, printing as the text everywhere, its code and value
  // kept beside it for the writer.
  const amounts = new WeakMap();
  const amount = answer => {
    if (!Array.isArray(answer)) return answer;
    const [words, code, value] = answer;
    const written = new String(words);
    texts.set(written, words);
    amounts.set(written, { code, value });
    Object.defineProperty(written, "toJSON", { value: () => words });
    return written;
  };
  const moment_ms = moment => typeof moment === "number" ? moment
    : typeof moment === "string" ? Date.parse(moment)
    : typeof moment?.getTime === "function" ? moment.getTime() : NaN;
  const api = scope => Object.freeze({
    getEntry: (...args) => host(scope + ".getEntry", args),
    getCollection: (...args) => host(scope + ".getCollection", args),
    settings: (...args) => host(scope + ".settings", args),
    getReferences: (...args) => host(scope + ".getReferences", args),
    getReference: (...args) => host(scope + ".getReference", args),
    // The language the page is in (`pl`), and the page in every language for a switch.
    locale: () => host(scope + ".locale", []),
    languages: () => host(scope + ".languages", []),
    // Where the app's links start (`/learn`), the same as a whole address, and whether
    // Publr Cloud runs the site.
    base: () => host(scope + ".base", []),
    baseUrl: () => host(scope + ".baseUrl", []),
    managed: () => host(scope + ".managed", []),
    // The amount as the site writes it, a text that keeps its code and value: a page of
    // markup writes it as `<data value="9.25" data-currency="GBP">£9.25</data>`.
    money: (price, currency) => amount(host(scope + ".money", [price, currency])),
    // A moment (ms, a Date or an ISO text) on a zone's clock, the site's unless one is named:
    // date(post.publishedAt, { zone: "Europe/Warsaw", format: "D MMMM YYYY, HH:mm" }).
    date: (moment, options) => host(scope + ".date", [moment_ms(moment), `${options?.zone ?? ""}`,
      `${options?.format ?? ""}`]),
    get session() { return host(scope + ".session", []); },
    get visitor() { return host(scope + ".visitor", []); },
    header: name => host(scope + ".header", [name]),
    cookie: name => host(scope + ".cookie", [name]),
    param: name => host(scope + ".param", [name]),
    query: (text, params) => host(scope + ".query", [text, params ?? {}]),
    userField: name => host(scope + ".userField", [name]),
    call: (name, input) => host(scope + ".call", [name, input === undefined ? {} : input]),
    get: (type, id) => host(scope + ".get", [type, id]),
    findOne: (type, field, value) => host(scope + ".findOne", [type, field, String(value)]),
    find: (type, where, page) => host(scope + ".find", [type, where ?? {}, page ?? {}]),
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
  const words = values => values ?? {};
  const t = (id, values) => host("build.t", ["", id, "", 0, false, words(values)]);
  const tx = (context, id, values) => host("build.t", [context, id, "", 0, false, words(values)]);
  const tn = (one, other, count, values) =>
    host("build.t", ["", one, other, Number(count), true, words(values)]);
  const publr = Object.freeze({ build: api("build"), request: api("request"), t, tn, tx });
  // A helper module is no function of the template's, so it finds `Publr` as a global: the
  // reads of whichever template is being drawn.
  Object.defineProperty(globalThis, "Publr", { value: publr });
  return Object.freeze({ element, text, component, interactive, isNode: value => nodes.has(value),
    texted, textOf: value => texts.get(value), amountOf: value => amounts.get(value),
    api: publr });
})();
// "Now" is the clock the page is drawn by: the build's for a page built ahead, the
// request's for one drawn per request.
(() => {
  const NativeDate = Date;
  const host = globalThis.__publr_host;
  const now = () => host("clock.now", []);
  globalThis.Date = new Proxy(NativeDate, {
    apply: () => new NativeDate(now()).toString(),
    construct(target, args, newTarget) {
      if (args.length === 0) return Reflect.construct(target, [now()], newTarget);
      return Reflect.construct(target, args, newTarget);
    }
  });
  Date.now = now;
  NativeDate.prototype.constructor = Date;
})();
