// The test runner's API, run by the engine Publr carries. Zig holds the browser, the clock
// and the files (`run.zig`); everything a test touches is here, under the names Playwright
// gave it. `host(name, text)` is the one way out; `__publr` is how Zig comes in.
(() => {
  const host = globalThis.__host;
  delete globalThis.__host;
  const pageSource = host("page-source", "");
  const given = JSON.parse(host("options", ""));

  // ---- time ----
  const now = () => Number(host("now", ""));
  let timerId = 0;
  const timers = new Map();
  globalThis.setTimeout = (run, ms = 0, ...rest) => {
    timers.set(++timerId, { at: now() + Math.max(0, ms), run: () => run(...rest) });
    return timerId;
  };
  globalThis.clearTimeout = (id) => void timers.delete(id);
  const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
  globalThis.console = Object.fromEntries(
    ["log", "info", "warn", "error", "debug"].map((name) => [name, (...said) => host("print", said.map((one) => (typeof one === "string" ? one : show(one))).join(" ") + "\n")]),
  );

  // What the run was started with, as `process.env` (a test for Playwright reads it so).
  globalThis.process = { env: given.env };

  // ---- the browser's protocol ----
  let messageId = 0;
  const waiting = new Map();
  const listeners = new Map();
  class ProtocolError extends Error {}
  class Gone extends ProtocolError {}

  const send = (method, params = {}, sessionId) =>
    new Promise((resolve, reject) => {
      const id = ++messageId;
      waiting.set(id, { resolve, reject, method, sessionId });
      host("send", JSON.stringify({ id, method, params, sessionId }));
    });

  const gone = /Cannot find context|context was destroyed|Inspected target navigated|Session with given id|not attached to an active page|No frame|Frame with the given id|Could not find node|does not belong to the document|Cannot find object|Could not find object|Target closed|No target with given id|uniqueContextId not found|Node is detached/;

  const receive = (text) => {
    const message = JSON.parse(text);
    if (message.id !== undefined) {
      const asked = waiting.get(message.id);
      if (!asked) return;
      waiting.delete(message.id);
      if (message.error) asked.reject(new (gone.test(message.error.message) ? Gone : ProtocolError)(`${asked.method}: ${message.error.message}`));
      else asked.resolve(message.result);
      return;
    }
    listeners.get(message.sessionId ?? "")?.(message.method, message.params);
  };

  const dropSession = (sessionId) => {
    listeners.delete(sessionId);
    for (const [id, asked] of waiting) {
      if (asked.sessionId !== sessionId) continue;
      waiting.delete(id);
      asked.reject(new Gone(`${asked.method}: the page closed`));
    }
  };

  // ---- words ----
  const show = (value, depth = 0) => {
    if (typeof value === "string") return JSON.stringify(value);
    if (value instanceof RegExp || typeof value === "function" || typeof value === "symbol") return String(value);
    if (value instanceof Error) return `${value.name}: ${value.message}`;
    if (value === null || typeof value !== "object") return String(value);
    if (depth > 4) return "…";
    if (Array.isArray(value)) return `[${value.map((one) => show(one, depth + 1)).join(", ")}]`;
    return `{ ${Object.entries(value).map(([name, one]) => `${name}: ${show(one, depth + 1)}`).join(", ")} }`;
  };
  // A whole page's text helps nobody: its start says which part it is.
  const shortened = (text) => (text.length > 300 ? `${text.slice(0, 300)}…` : text);
  const clean = (text) => text.replace(/[​­]/g, "").replace(/\s+/g, " ").trim();
  const asName = (name, options = {}) => (name instanceof RegExp ? { pattern: name.source, flags: name.flags } : { text: String(name), exact: Boolean(options.exact) });
  const nameOf = (name) => (name.pattern !== undefined ? `/${name.pattern}/${name.flags}` : JSON.stringify(name.text));
  const nameMatches = (asked, text) => {
    if (asked.pattern !== undefined) return new RegExp(asked.pattern, asked.flags).test(text);
    return asked.exact ? clean(text) === clean(asked.text) : clean(text).toLowerCase().includes(clean(asked.text).toLowerCase());
  };
  // `*` one path part, `**` any, as in Playwright's addresses.
  const globToPattern = (glob) =>
    new RegExp("^" + glob.replace(/\*\*\/?|\*|\{[^}]*\}|[.+^$()|[\]\\?]/g, (one) => (one === "**" || one === "**/" ? ".*" : one === "*" ? "[^/]*" : one[0] === "{" ? `(${one.slice(1, -1).split(",").join("|")})` : "\\" + one)) + "$");
  const resolveUrl = (url, base) => {
    if (/^[a-z][a-z0-9+.-]*:/i.test(url)) return url;
    if (!base) throw new Error(`"${url}" is not a whole address, and there is no site to take it from`);
    const origin = /^([a-z]+:\/\/[^/]+)(\/[^?#]*)?/i.exec(base);
    return url.startsWith("/") ? origin[1] + url : origin[1] + (origin[2] ?? "/").replace(/[^/]*$/, "") + url;
  };
  const urlMatches = (asked, url, base) => {
    if (typeof asked === "function") return asked(addressOf(url));
    if (asked instanceof RegExp) return new RegExp(asked.source, asked.flags.replace("g", "")).test(url);
    if (asked.includes("*")) return globToPattern(asked.startsWith("*") ? asked : resolveUrl(asked, base)).test(url);
    const whole = resolveUrl(asked, base);
    return url === whole || url === whole + "/" || url + "/" === whole;
  };
  const addressOf = (url) => {
    const part = /^([a-z][a-z0-9+.-]*:)(?:\/\/([^/?#]*))?([^?#]*)(\?[^#]*)?(#.*)?$/i.exec(url) ?? [];
    const pairs = (part[4] ?? "").slice(1).split("&").filter(Boolean).map((one) => one.split("=").map((half) => decodeURIComponent((half ?? "").replace(/\+/g, " "))));
    return { href: url, protocol: part[1] ?? "", host: part[2] ?? "", origin: `${part[1]}//${part[2] ?? ""}`, pathname: part[3] || "/", search: part[4] ?? "", hash: part[5] ?? "", searchParams: { get: (name) => pairs.find(([key]) => key === name)?.[1] ?? null, has: (name) => pairs.some(([key]) => key === name) }, toString: () => url };
  };

  // ---- where in the test a call was made ----
  class TestError extends Error {
    constructor(message, where) {
      super(message);
      this.name = "TestError";
      this.where = where;
    }
  }
  const whereNow = () => {
    for (const line of (new Error().stack ?? "").split("\n")) {
      const place = /\(?([^\s()]+):(\d+):(\d+)\)?\s*$/.exec(line);
      if (place && !place[1].startsWith("publr:")) return { file: place[1], line: Number(place[2]) };
    }
    return null;
  };

  let running = null; // the test now: {deadline, calls, steps}
  const deadlineOf = (timeout, otherwise) => {
    const end = running?.deadline ?? Infinity;
    const limit = timeout ?? otherwise;
    return limit === undefined || limit === 0 ? end : Math.min(end, now() + limit);
  };

  // ---- what a person reads of a test: its steps in plain words ----
  const roleNouns = { textbox: "field", checkbox: "box", radio: "option", combobox: "list", img: "picture", navigation: "menu", complementary: "side part", contentinfo: "footer", banner: "header", main: "main part", listitem: "item", row: "row", cell: "cell" };
  // A pattern as close to the words it stands for as it goes.
  const plainName = (name) => `"${name.pattern === undefined ? name.text : name.pattern.replace(/\(\?<?[=!][^)]*\)/g, "").replace(/^\^|\$$/g, "").replace(/\\s[+*]?/g, " ").replace(/\\(.)/g, "$1").split("|").join('" or "')}"`;
  const which = (index) => (index === 0 ? "the first " : index === -1 ? "the last " : `number ${index + 1} of `);
  const plainTarget = (steps) => {
    let noun = "";
    let place = "";
    const next = (words) => {
      if (noun) place = ` in ${noun}${place}`;
      noun = words;
    };
    for (const step of steps) {
      if (step.kind === "role") next(step.name ? `the ${plainName(step.name)} ${roleNouns[step.role] ?? step.role}` : `the ${roleNouns[step.role] ?? step.role}`);
      else if (step.kind === "text") next(plainName(step.name));
      else if (step.kind === "label") next(`the ${plainName(step.name)} field`);
      else if (step.kind === "attribute") next(step.attribute === "alt" ? `the ${plainName(step.name)} picture` : step.attribute === "placeholder" ? `the ${plainName(step.name)} field` : `the ${plainName(step.name)} part`);
      else if (step.kind === "css") next(/\[title="([^"]+)"\]/.test(step.selector) ? `the "${/\[title="([^"]+)"\]/.exec(step.selector)[1]}" part` : `the part ${step.selector}`);
      else if (step.kind === "pick") noun = `${which(step.index)}${noun.replace(/^the /, "")}`;
      else if (step.kind === "keep" && step.name) noun = `${noun} ${step.not ? "without" : "with"} ${plainName(step.name)}`;
    }
    return `${noun || "the page"}${place}`;
  };
  const plainActions = {
    click: (at) => `Presses ${at}`, dblclick: (at) => `Presses ${at} twice`, hover: (at) => `Points at ${at}`,
    fill: (at, value) => (value === '""' ? `Empties ${at}` : `Types ${value} into ${at}`), pressSequentially: (at, value) => `Types ${value} into ${at}`,
    press: (at, keys) => `Presses the ${keys.replace(/"/g, "")} key in ${at}`, check: (at) => `${/ box( |$)/.test(at) ? "Ticks" : "Chooses"} ${at}`, uncheck: (at) => `Unticks ${at}`,
    selectOption: (at, value) => `Chooses ${value || "a value"} in ${at}`, setInputFiles: (at) => `Adds a file to ${at}`, focus: (at) => `Goes to ${at}`,
    blur: (at) => `Leaves ${at}`, waitFor: (at) => `Waits for ${at}`, scrollIntoViewIfNeeded: (at) => `Scrolls to ${at}`,
    count: (at) => `Counts ${at}`, textContent: (at) => `Reads ${at}`, innerText: (at) => `Reads ${at}`, inputValue: (at) => `Reads ${at}`, getAttribute: (at) => `Reads ${at}`,
  };
  const plainPage = {
    goto: (value) => `Opens ${value.replace(/^"|"$/g, "")}`, reload: () => "Loads the page again", goBack: () => "Goes back", goForward: () => "Goes forward",
    waitForURL: (value) => `Waits until the address ${value[0] === "/" ? `has ${plainName({ pattern: value.slice(1, value.lastIndexOf("/")) })}` : `is ${value}`}`, setViewportSize: (value) => `Makes the window ${value}`, screenshot: () => "Takes a picture", title: () => "Reads the page's title",
    evaluate: () => "Runs a script in the page", waitForFunction: () => "Waits for the page's own script", waitForLoadState: () => "Waits until the page has loaded",
    waitForEvent: (value) => `Waits for ${value.replace(/"/g, "")}`, waitForSelector: (value) => `Waits for ${value}`, content: () => "Reads the whole page", setContent: () => "Writes a page", close: () => "Closes the page", bringToFront: () => "Goes to this page",
  };
  const plainChecks = {
    toBeVisible: "is shown", toBeHidden: "is not shown", toBeAttached: "is on the page", toBeEnabled: "can be used", toBeDisabled: "cannot be used", toBeEditable: "can be typed in",
    toBeChecked: "is chosen", toBeFocused: "has the cursor", toBeEmpty: "is empty", toBeInViewport: "is in the window", toHaveText: "says", toContainText: "has the words",
    toHaveValue: "holds", toHaveValues: "holds", toHaveCount: "is there this many times:", toHaveURL: "is", toHaveTitle: "is",
  };
  const plainCheck = (about, name, not, args) => {
    const pattern = args[0] instanceof RegExp && name === "toHaveURL";
    const words = pattern ? "has" : plainChecks[name] ?? name.replace(/^toBe/, "is").replace(/^toHave/, "has").replace(/^toContain/, "contains").replace(/^to/, "").replace(/([A-Z])/g, " $1").toLowerCase().trim();
    const values = args.filter((one) => one !== undefined && (typeof one !== "object" || one instanceof RegExp || Array.isArray(one))).map((one) => (one instanceof RegExp ? plainName({ pattern: one.source }) : show(one))).join(", ");
    return `Checks that ${about} ${not ? words.replace(/^is\b/, "is not").replace(/^(?!is not)/, "never ") : words}${values ? ` ${values}` : ""}`;
  };

  // ---- the picture of a step ----
  // Only an action scrolls to its element, as it would have anyway: a picture moves nothing.
  const pictureOf = async (entry, page, frame, element, acts) => {
    entry.page = page;
    entry.loader = page._main.loader;
    if (element) {
      try {
        if (acts) {
          await frame.ask("scrollTo", [element, 0]);
          for (let outer = frame; outer.parent; outer = outer.parent) await outer.parent.ask("scrollTo", [await ownerOf(outer), 0]);
        }
        entry.box = await boxInWindow(page, frame, element, entry.words);
      } catch {
        // It left the page meanwhile: the picture says so without a mark.
      }
    }
    const { data } = await send("Page.captureScreenshot", { format: "jpeg", quality: 72 }, page._session);
    Object.assign(entry, { picture: data, at: page._main.url, size: page._size, top: await page._main.ask("top", []), pieces: await page._main.ask("pieces", []) });
  };
  // With the test over, a step whose piece lay outside the window has its picture taken again
  // where the piece is. Never sooner: to scroll, or to take more than the window, changes the
  // page a test is in.
  const retake = async (entry, top) => {
    const page = entry.page;
    if (!entry.picture || page._closed || page._main.loader !== entry.loader) return;
    const main = page._main;
    const was = await main.ask("top", []);
    await main.ask("goTop", [Math.max(0, top)]);
    await sleep(120);
    const now = await main.ask("top", []);
    const { data } = await send("Page.captureScreenshot", { format: "jpeg", quality: 72 }, page._session);
    if (entry.box) entry.box = { ...entry.box, y: entry.box.y + entry.top - now };
    Object.assign(entry, { picture: data, top: now, pieces: await main.ask("pieces", []) });
    await main.ask("goTop", [was]);
  };
  const everyStep = (steps) => steps.flatMap((one) => [one, ...everyStep(one.steps ?? [])]);
  // A step by its line and which of that line's it is: what it types may differ each time.
  const byLine = (steps, lineOf) => {
    const seen = new Map();
    return new Map(everyStep(steps).map((one) => {
      const at = lineOf(one);
      seen.set(at, (seen.get(at) ?? 0) + 1);
      return [`${at}:${seen.get(at)}`, one];
    }));
  };
  const lookAgain = async (steps, before) => {
    const then = byLine(before ?? [], (one) => one.line);
    for (const [key, entry] of byLine(steps, (one) => one.where.line)) {
      if (!entry.picture || entry.steps?.length) continue;
      const earlier = then.get(key);
      // What failed is shown where it was when it passed.
      if (entry.why && earlier?.top !== undefined) {
        if (Math.abs(earlier.top - entry.top) > 1) await retake(entry, earlier.top);
        continue;
      }
      const outside = entry.box && (entry.box.y < 0 || entry.box.y + Math.min(entry.box.height, entry.size.height) > entry.size.height);
      if (outside) await retake(entry, entry.top + entry.box.y - entry.size.height / 3);
    }
  };
  // The page as it was at this step, its element marked. A picture is never why a test fails.
  const snap = async (entry, page, frame, element, acts) => {
    if (!given.record || !entry?.kept || entry.picture || page._closed) return false;
    await Promise.race([pictureOf(entry, page, frame, element, acts), sleep(3000)]).catch(() => {});
    return true;
  };
  // Before an action: its picture, and with a window to watch, the element marked and a pause.
  const showing = async (entry, page, frame, element, acts) => {
    if (!entry || entry.shown || !(given.record || given.slow > 0)) return false;
    entry.shown = true;
    await snap(entry, page, frame, element, acts);
    if (given.slow > 0 && acts) {
      const box = await boxInWindow(page, frame, element);
      // Drawn on the page itself, over everything and in nobody's way: the browser's own
      // highlight did not show in the window (2026-12-15).
      const place = `left:${Math.round(box.x) - 3}px;top:${Math.round(box.y) - 3}px;width:${Math.round(box.width) + 6}px;height:${Math.round(box.height) + 6}px`;
      const style = `position:fixed;${place};box-sizing:border-box;border:2px solid #2563eb;border-radius:4px;background:rgba(37,99,235,.18);z-index:2147483647;pointer-events:none`;
      const draw = `(() => { const mark = document.createElement("publr-mark"); mark.setAttribute("style", ${JSON.stringify(style)}); document.documentElement.append(mark); })()`;
      await send("Runtime.evaluate", { expression: draw }, page._session).catch(() => {});
      await sleep(given.slow);
      await send("Runtime.evaluate", { expression: `document.querySelectorAll("publr-mark").forEach((mark) => mark.remove())` }, page._session).catch(() => {});
    }
    return true;
  };
  const stepOf = (entry) => ({ words: entry.plain ?? entry.said, code: entry.said, file: entry.where.file, line: entry.where.line, ms: entry.ms ?? 0, status: entry.why ? "failed" : "passed", why: entry.why, tries: entry.tries, url: entry.at, size: entry.size, top: entry.top, box: entry.box, text: entry.text, picture: entry.file, steps: entry.steps?.map(stepOf) });
  // A step kept for whoever walks through the test; what a helper does inside one is not.
  const keep = (test, entry) => {
    if (!entry.where) return entry;
    entry.kept = true;
    (test.inside?.steps ?? test.steps).push(entry);
    return entry;
  };
  // Steps taken inside another: `test.step`, and each try of `toPass`.
  const within = async (entry, run) => {
    const test = running;
    const outer = test?.inside;
    if (!test) return run();
    Object.assign(entry, { steps: [], tries: (entry.tries ?? 0) + 1 });
    test.inside = entry;
    try {
      return await run();
    } finally {
      test.inside = outer;
    }
  };
  // What a check of a plain value said: it has no page of its own.
  const noted = (plain, said, where, why) => {
    if (running && where) keep(running, { said, plain, where, why, ms: 0 });
  };

  // A call of the API: named, its place remembered, and noticed when nobody awaits it.
  const call = (said, run, plain, page) => {
    const where = whereNow();
    const test = running;
    const started = now();
    const entry = { said, plain, where, awaited: false, done: false };
    if (test) {
      test.calls.add(entry);
      keep(test, entry);
    }
    const work = (async () => {
      try {
        if (test && test !== running) throw new TestError(`${said}: the test was already over`, where);
        return await run(entry);
      } catch (error) {
        entry.why = error.message;
        if (page ?? test?.page) await snap(entry, page ?? test.page, entry.about?.frame, entry.about?.element);
        if (!error.where) {
          const told = new TestError(error instanceof TestError || error instanceof ProtocolError ? `${said}: ${error.message}` : `${said}: ${error.message}`, where);
          throw told;
        }
        throw error;
      } finally {
        entry.done = true;
        entry.ms = now() - started;
        test?.calls.delete(entry);
      }
    })();
    work.catch(() => {});
    return {
      then(yes, no) {
        entry.awaited = true;
        return work.then(yes, no);
      },
      catch(no) {
        entry.awaited = true;
        return work.catch(no);
      },
      finally(run) {
        entry.awaited = true;
        return work.finally(run);
      },
      [Symbol.toStringTag]: "Promise",
    };
  };

  // A name this runner does not have says so, with what to use.
  const instead = {
    waitForNavigation: "await page.waitForURL(address)", $: "page.locator(selector)", $$: "page.locator(selector).all()",
    route: "nothing: a test copy of a site calls nobody outside", type: "pressSequentially(text)", tap: "click()",
    pause: "nothing: a test runs to its end", pdf: "page.screenshot()", and: "filter({ has })",
  };
  const teach = (type, name) =>
    Object.setPrototypeOf(type.prototype, new Proxy(Object.create(null), {
      get(_, key) {
        if (typeof key !== "string" || key.startsWith("_") || ["then", "toJSON", "constructor", "valueOf", "toString", "nodeType", "asymmetricMatch"].includes(key)) return undefined;
        throw new TestError(`${name}.${key} is not in Publr's test runner${instead[key] ? `; use ${instead[key]}` : `. It has: ${Object.getOwnPropertyNames(type.prototype).filter((one) => !one.startsWith("_") && one !== "constructor").join(", ")}`}`, whereNow());
      },
    }));

  // ---- frames ----
  const world = "publr-test";

  class FrameState {
    constructor(page, id, parent, sessionId) {
      Object.assign(this, { page, id, parent, sessionId, url: "about:blank", loader: null, reached: new Set(), helper: null, main: null });
    }
    moved(url, loader) {
      this.url = url;
      if (loader && loader !== this.loader) {
        this.loader = loader;
        this.reached = new Set();
      }
      this.helper = null;
    }
    async getHelper() {
      if (this.helper) return this.helper;
      const made = (async () => {
        const { executionContextId } = await send("Page.createIsolatedWorld", { frameId: this.id, worldName: world }, this.sessionId);
        const { result, exceptionDetails } = await send("Runtime.evaluate", { expression: pageSource, contextId: executionContextId }, this.sessionId);
        if (exceptionDetails) throw new ProtocolError(`the page helper did not start: ${exceptionDetails.exception?.description}`);
        const root = await send("Runtime.evaluate", { expression: "document", contextId: executionContextId }, this.sessionId);
        return { id: result.objectId, context: executionContextId, document: root.result.objectId };
      })();
      this.helper = made;
      made.catch(() => {
        if (this.helper === made) this.helper = null;
      });
      return made;
    }
    // One of the helper's functions, elements given as {objectId}.
    async ask(name, args, { handle = false } = {}) {
      const helper = await this.getHelper();
      return this.run(`function(...given) { return this.${name}(...given); }`, helper.id, args, handle);
    }
    async run(declaration, objectId, args, handle) {
      const answer = await send("Runtime.callFunctionOn", {
        functionDeclaration: declaration, objectId, awaitPromise: true, returnByValue: !handle, userGesture: true,
        arguments: args.map((one) => (one instanceof Handle ? { objectId: one.id } : { value: one })),
      }, this.sessionId);
      if (answer.exceptionDetails) throw new PageError(answer.exceptionDetails);
      return handle ? answer.result : answer.result.value;
    }
    // A list in the page as handles here.
    async spread(listId) {
      const { result } = await send("Runtime.getProperties", { objectId: listId, ownProperties: true }, this.sessionId);
      return result.filter((one) => /^\d+$/.test(one.name) && one.value?.objectId).map((one) => new Handle(one.value.objectId));
    }
    async list(elements) {
      const helper = await this.getHelper();
      return new Handle((await this.run("function(...given) { return given; }", helper.id, elements, true)).objectId);
    }
  }

  class Handle {
    constructor(id) {
      this.id = id;
    }
  }

  class PageError extends Error {
    constructor(details) {
      const said = details.exception?.description ?? details.exception?.value ?? details.text;
      super(String(said).split("\n    at ")[0].replace(/^Error: /, ""));
      this.name = "PageError";
    }
  }

  const axRoles = { img: ["img", "image"], image: ["img", "image"] };

  // The elements a locator finds now: {frame, elements: [Handle]}.
  const find = async (page, steps, from) => {
    if (running) running.page = page;
    let frame = from ?? page._main;
    let elements = null; // null: the document
    for (const step of steps) {
      const helper = await frame.getHelper();
      const roots = elements ?? [new Handle(helper.document)];
      if (step.kind === "frame") {
        if (roots.length === 0) return { frame, elements: [] };
        if (roots.length > 1) throw new Many(await describeAll(frame, roots));
        const { node } = await send("DOM.describeNode", { objectId: roots[0].id }, frame.sessionId);
        const inner = page._frames.get(node.frameId);
        if (!inner) return { frame, elements: [], why: "it is not a frame, or its page has not started" };
        frame = inner;
        elements = null;
      } else if (step.kind === "role") {
        const found = [];
        for (const root of roots) found.push(...(await byRole(frame, root, step)));
        elements = found.length < 2 ? found : await frame.spread((await frame.ask("inOrder", [await frame.list(found)], { handle: true })).objectId);
      } else if (step.kind === "pick") {
        const index = step.index < 0 ? roots.length + step.index : step.index;
        elements = roots[index] ? [roots[index]] : [];
      } else if (step.kind === "keep") {
        if (roots.length === 0) return { frame, elements: [] };
        elements = await frame.spread((await frame.ask("keep", [await frame.list(roots), step], { handle: true })).objectId);
      } else if (step.kind === "has") {
        const kept = [];
        for (const root of roots) {
          const inner = await findWithin(page, frame, root, step.steps);
          if (inner.length > 0 !== step.not) kept.push(root);
        }
        elements = kept;
      } else if (step.kind === "or") {
        const other = await find(page, step.steps);
        if (other.frame !== frame) throw new Error("or() takes locators in the same frame");
        const both = [...roots, ...other.elements];
        elements = both.length < 2 ? both : await frame.spread((await frame.ask("inOrder", [await frame.list(both)], { handle: true })).objectId);
      } else {
        elements = roots.length === 0 ? [] : await frame.spread((await frame.ask("find", [await frame.list(roots), step], { handle: true })).objectId);
      }
      if (elements !== null && elements.length === 0 && step.kind !== "or" && !steps.slice(steps.indexOf(step) + 1).some((one) => one.kind === "or")) return { frame, elements };
    }
    return { frame, elements: elements ?? [] };
  };

  const findWithin = async (page, frame, root, steps) => {
    let elements = [root];
    for (const step of steps) {
      if (elements.length === 0) return elements;
      if (step.kind === "role") {
        const found = [];
        for (const one of elements) found.push(...(await byRole(frame, one, step)));
        elements = found;
      } else if (step.kind === "pick") {
        const index = step.index < 0 ? elements.length + step.index : step.index;
        elements = elements[index] ? [elements[index]] : [];
      } else if (step.kind === "keep") {
        elements = await frame.spread((await frame.ask("keep", [await frame.list(elements), step], { handle: true })).objectId);
      } else if (step.kind === "frame" || step.kind === "has" || step.kind === "or") {
        throw new Error("a locator given to has cannot hold frames, has or or()");
      } else {
        elements = await frame.spread((await frame.ask("find", [await frame.list(elements), step], { handle: true })).objectId);
      }
    }
    return elements;
  };

  // By role and name as the browser itself tells a screen reader.
  const byRole = async (frame, root, step) => {
    const helper = await frame.getHelper();
    const found = [];
    for (const role of axRoles[step.role] ?? [step.role]) {
      const { nodes } = await send("Accessibility.queryAXTree", { objectId: root.id, role }, frame.sessionId);
      for (const node of nodes) {
        if (node.ignored && !step.options.includeHidden) continue;
        if (!node.backendDOMNodeId) continue;
        if (step.name && !nameMatches(step.name, node.name?.value ?? "")) continue;
        const has = Object.fromEntries((node.properties ?? []).map((one) => [one.name, one.value.value]));
        const wanted = step.options;
        const same = (name, value) => wanted[name] === undefined || wanted[name] === value;
        if (!same("checked", has.checked === "true" || has.checked === true)) continue;
        if (!same("pressed", has.pressed === "true" || has.pressed === true)) continue;
        if (!same("selected", Boolean(has.selected))) continue;
        if (!same("expanded", Boolean(has.expanded))) continue;
        if (!same("disabled", Boolean(has.disabled))) continue;
        if (!same("level", has.level)) continue;
        const { object } = await send("DOM.resolveNode", { backendNodeId: node.backendDOMNodeId, executionContextId: helper.context }, frame.sessionId);
        found.push(new Handle(object.objectId));
      }
    }
    if (found.length === 0) return found;
    return frame.spread((await frame.ask("inside", [root, await frame.list(found)], { handle: true })).objectId);
  };

  class Many extends Error {
    constructor(described) {
      super(`${described.length} elements match, and it needs one:\n${described.slice(0, 5).map((one, at) => `      ${at + 1}. ${one}`).join("\n")}${described.length > 5 ? `\n      … and ${described.length - 5} more` : ""}\n    Narrow it down: a name, a locator around it, or .first()`);
      this.final = false;
    }
  }
  const describeAll = async (frame, elements) => frame.ask("readAll", [await frame.list(elements), "describe", null]);

  // ---- waiting ----
  const pauses = [0, 20, 50, 100, 100, 250, 500];

  // `attempt` until it answers; what kept it from doing so is told when time is up.
  const until = async (deadline, attempt) => {
    let last = "nothing was found";
    let more = null;
    for (let turn = 0; ; turn++) {
      if (turn > 0) {
        const pause = pauses[Math.min(turn, pauses.length - 1)];
        await sleep(Math.max(0, Math.min(pause, deadline - now())));
      }
      try {
        const answer = await attempt(turn);
        if (answer.done) return answer.value;
        last = answer.why;
        more = answer.more ?? null;
      } catch (error) {
        more = null;
        if (error instanceof Gone) last = "the page changed while it was looked at";
        else if (error instanceof Many) last = error.message;
        else throw error;
      }
      if (now() >= deadline) throw new TestError(last + (more ? await Promise.race([more(), sleep(1000).then(() => "")]).catch(() => "") : ""));
    }
  };

  // Where else it is: a locator looks in the page, never inside its frames by itself.
  const inFrames = async (page, steps) => {
    if (steps.some((one) => one.kind === "frame")) return "";
    for (const frame of page._frames.values()) {
      if (!frame.parent) continue;
      const { elements } = await find(page, steps, frame).catch(() => ({ elements: [] }));
      if (elements.length === 0) continue;
      const title = await frame.parent.ask("read", [await ownerOf(frame), "attribute", "title"]).catch(() => null);
      return `. It is inside a frame: use page.frameLocator(${title ? `'iframe[title="${title}"]'` : '"iframe"'}) first`;
    }
    return "";
  };
  const ownerOf = async (frame) => {
    const owner = await send("DOM.getFrameOwner", { frameId: frame.id }, frame.parent.sessionId);
    const helper = await frame.parent.getHelper();
    const { object } = await send("DOM.resolveNode", { backendNodeId: owner.backendNodeId, executionContextId: helper.context }, frame.parent.sessionId);
    return new Handle(object.objectId);
  };

  const notFound = (found, locator) => ({ done: false, why: found.why ?? "nothing on the page matches", more: () => inFrames(locator._page, locator._steps) });

  const one = async (page, steps) => {
    const found = await find(page, steps);
    if (found.elements.length > 1) throw new Many(await describeAll(found.frame, found.elements));
    return found;
  };

  // An element ready to be acted on, then `act`.
  const actOn = (locator, needs, options, act) => {
    const page = locator._page;
    const entry = locator._entry;
    return until(deadlineOf(options?.timeout, page._context._options.actionTimeout), async (turn) => {
      const found = await one(page, locator._steps);
      if (found.elements.length === 0) return notFound(found, locator);
      const element = found.elements[0];
      if (!options?.force && needs.length > 0) {
        const why = await found.frame.ask("ready", [element, needs]);
        if (entry) entry.about = { frame: found.frame, element };
        if (why) return { done: false, why: `${await found.frame.ask("read", [element, "describe"])} is there, but ${why}` };
      }
      // Time went by for the picture: the element is found and judged again before the act.
      if (await showing(entry, page, found.frame, element, needs.length > 0)) return { done: false, why: "the page changed while it was shown" };
      return act(found.frame, element, turn);
    });
  };

  // ---- input ----
  const boxInWindow = async (page, frame, element, words) => {
    const box = (words && (await frame.ask("read", [element, "piece", words]))) ?? (await frame.ask("read", [element, "box"]));
    let x = box.x;
    let y = box.y;
    for (let at = frame; at.parent; at = at.parent) {
      const place = await at.parent.ask("read", [await ownerOf(at), "inner"]);
      x += place.x;
      y += place.y;
    }
    return { x, y, width: box.width, height: box.height };
  };

  // A point on the element: {x, y} in its frame, and how far the frame is into the window.
  const pointOn = async (page, frame, element, position) => {
    const box = await frame.ask("read", [element, "box"]);
    const whole = await boxInWindow(page, frame, element);
    const shift = { x: whole.x - box.x, y: whole.y - box.y };
    if (position) return { x: box.x + position.x, y: box.y + position.y, shift };
    // Text over two lines, or turned: the middle of its first real piece, not of its box.
    const { quads } = await send("DOM.getContentQuads", { objectId: element.id }, frame.sessionId).catch(() => ({ quads: [] }));
    const size = (quad) => Math.abs((quad[4] - quad[0]) * (quad[5] - quad[1]));
    const first = quads.find((quad) => size(quad) > 1);
    if (first && quads.length > 1) {
      const middle = { x: (first[0] + first[2] + first[4] + first[6]) / 4, y: (first[1] + first[3] + first[5] + first[7]) / 4 };
      if (middle.x >= box.x - 1 && middle.x <= box.x + box.width + 1 && middle.y >= box.y - 1 && middle.y <= box.y + box.height + 1) return { ...middle, shift };
    }
    return { x: box.x + box.width / 2, y: box.y + box.height / 2, shift };
  };

  const modifierBits = { Alt: 1, Control: 2, Meta: 4, Shift: 8 };
  const mainModifier = given.mac ? "Meta" : "Control";
  const bitsOf = (names = []) => names.reduce((bits, name) => bits | modifierBits[name === "ControlOrMeta" ? mainModifier : name], 0);

  const press = async (page, x, y, { button = "left", clickCount = 1, modifiers, delay = 0 } = {}) => {
    const base = { x, y, modifiers: bitsOf(modifiers) | page._held, button };
    const buttons = { left: 1, right: 2, middle: 4 }[button];
    for (let count = 1; count <= clickCount; count++) {
      await send("Input.dispatchMouseEvent", { ...base, type: "mousePressed", buttons, clickCount: count }, page._session);
      if (delay) await sleep(delay);
      await send("Input.dispatchMouseEvent", { ...base, type: "mouseReleased", buttons: 0, clickCount: count }, page._session);
    }
  };

  // A press on the element where a person would make it, stopped when something else is there.
  const pressOn = (locator, options = {}) =>
    actOn(locator, options._hover ? ["visible", "still"] : ["visible", "enabled", "still"], options, async (frame, element, turn) => {
      const page = locator._page;
      await frame.ask("scrollTo", [element, turn]);
      for (let outer = frame; outer.parent; outer = outer.parent) await outer.parent.ask("scrollTo", [await ownerOf(outer), turn]);
      const point = await pointOn(page, frame, element, options.position);
      if (!options.force) {
        const taken = await frame.ask("watch", [element, point.x, point.y]);
        if (taken) return { done: false, why: `${await frame.ask("read", [element, "describe"])} is covered by ${taken}` };
      }
      if (options.trial) {
        await frame.ask("unwatch", []);
        return { done: true };
      }
      const x = point.x + point.shift.x;
      const y = point.y + point.shift.y;
      const started = page._startWatch();
      try {
        await send("Input.dispatchMouseEvent", { type: "mouseMoved", x, y, modifiers: bitsOf(options.modifiers) | page._held }, page._session);
        page._mouse = { x, y };
        if (options._hover) {
          await frame.ask("unwatch", []);
          return { done: true };
        }
        await press(page, x, y, options);
      } catch (error) {
        // The page it pressed went away: the press did its work.
        if (!(error instanceof Gone)) throw error;
      }
      if (!options.force) {
        const state = await frame.ask("unwatch", []).catch((error) => {
          if (error instanceof Gone) return null;
          throw error;
        });
        if (state?.taken) return { done: false, why: `the press landed on ${state.taken}` };
      }
      await page._settled(started);
      return { done: true };
    });

  // ---- keys ----
  const named = {
    Enter: ["Enter", 13, "\r"], Tab: ["Tab", 9], Escape: ["Escape", 27], Backspace: ["Backspace", 8], Delete: ["Delete", 46], Space: ["Space", 32, " ", " "],
    ArrowLeft: ["ArrowLeft", 37], ArrowUp: ["ArrowUp", 38], ArrowRight: ["ArrowRight", 39], ArrowDown: ["ArrowDown", 40],
    Home: ["Home", 36], End: ["End", 35], PageUp: ["PageUp", 33], PageDown: ["PageDown", 34], Insert: ["Insert", 45],
    Shift: ["ShiftLeft", 16], Control: ["ControlLeft", 17], Alt: ["AltLeft", 18], Meta: ["MetaLeft", 91],
  };
  for (let at = 1; at <= 12; at++) named[`F${at}`] = [`F${at}`, 111 + at];
  const keyOf = (name) => {
    if (name === "ControlOrMeta") name = mainModifier;
    if (named[name]) {
      const [code, number, text, key] = named[name];
      return { key: key ?? name, code, windowsVirtualKeyCode: number, text };
    }
    if ([...name].length !== 1) throw new Error(`"${name}" is not a key. Keys are one character, or: ${Object.keys(named).join(", ")}, ControlOrMeta`);
    const upper = name.toUpperCase();
    const code = /[A-Z]/.test(upper) ? `Key${upper}` : /\d/.test(name) ? `Digit${name}` : "";
    return { key: name, code, windowsVirtualKeyCode: code ? upper.charCodeAt(0) : 0, text: name };
  };
  const editing = { a: "selectAll", c: "copy", x: "cut", v: "paste", z: "undo" };

  const keyDown = async (page, name) => {
    const key = keyOf(name);
    const bit = modifierBits[key.key] ?? 0;
    page._held |= bit;
    const plain = (page._held & (modifierBits.Control | modifierBits.Alt | modifierBits.Meta)) === 0;
    const text = plain && key.text ? (page._held & modifierBits.Shift && key.text.length === 1 ? key.text.toUpperCase() : key.text) : undefined;
    const commands = page._held & modifierBits[mainModifier] && editing[key.key.toLowerCase()] ? [editing[key.key.toLowerCase()]] : undefined;
    await send("Input.dispatchKeyEvent", { type: text ? "keyDown" : "rawKeyDown", ...key, text, unmodifiedText: text, modifiers: page._held, commands }, page._session);
  };
  const keyUp = async (page, name) => {
    const key = keyOf(name);
    page._held &= ~(modifierBits[key.key] ?? 0);
    await send("Input.dispatchKeyEvent", { type: "keyUp", key: key.key, code: key.code, windowsVirtualKeyCode: key.windowsVirtualKeyCode, modifiers: page._held }, page._session);
  };
  const pressKeys = async (page, combination, delay = 0) => {
    const keys = combination === "+" ? ["+"] : combination.split(/(?<=.)\+/);
    const started = page._startWatch();
    try {
      for (const key of keys) await keyDown(page, key);
      if (delay) await sleep(delay);
      for (const key of keys.reverse()) await keyUp(page, key);
    } catch (error) {
      page._held = 0;
      if (!(error instanceof Gone)) throw error;
    }
    await page._settled(started);
  };
  const typeText = async (page, text, delay = 0) => {
    for (const letter of text) {
      if (letter === "\n") await pressKeys(page, "Enter");
      else if (/^[\x20-\x7e]$/.test(letter)) {
        const key = keyOf(letter);
        await send("Input.dispatchKeyEvent", { type: "keyDown", ...key, unmodifiedText: letter, modifiers: page._held }, page._session);
        await send("Input.dispatchKeyEvent", { type: "keyUp", key: key.key, code: key.code, windowsVirtualKeyCode: key.windowsVirtualKeyCode, modifiers: page._held }, page._session);
      } else await send("Input.insertText", { text: letter }, page._session);
      if (delay) await sleep(delay);
    }
  };

  // ---- locators ----
  const roleStep = (role, options = {}) => ({ kind: "role", role, name: options.name === undefined ? null : asName(options.name, options), options: { ...options, name: undefined }, said: `getByRole('${role}'${options.name === undefined ? "" : `, { name: ${nameOf(asName(options.name, options))} }`})` });
  const textStep = (name, options) => ({ kind: "text", name: asName(name, options), said: `getByText(${nameOf(asName(name, options))})` });
  const labelStep = (name, options) => ({ kind: "label", name: asName(name, options), said: `getByLabel(${nameOf(asName(name, options))})` });
  const attributeStep = (method, attribute, name, options) => ({ kind: "attribute", attribute, name: asName(name, options), said: `${method}(${nameOf(asName(name, options))})` });
  const cssSteps = (selector) => {
    if (typeof selector !== "string" || selector.trim() === "") throw new TestError("locator() takes a CSS selector", whereNow());
    if (/^(xpath=|\/\/|text=|role=|css=)|>>|:(has-text|visible|text|nth-match)\b/.test(selector)) throw new TestError(`locator(${JSON.stringify(selector)}): the runner's locators are plain CSS. Use getByRole, getByText, or .filter({ hasText, visible })`, whereNow());
    return [{ kind: "css", selector, said: `locator(${JSON.stringify(selector)})` }];
  };
  const filterSteps = (options = {}) => {
    const steps = [];
    if (options.hasText !== undefined) steps.push({ kind: "keep", name: asName(options.hasText), said: `filter({ hasText: ${nameOf(asName(options.hasText))} })` });
    if (options.hasNotText !== undefined) steps.push({ kind: "keep", name: asName(options.hasNotText), not: true, said: `filter({ hasNotText: ${nameOf(asName(options.hasNotText))} })` });
    if (options.visible !== undefined) steps.push({ kind: "keep", visible: options.visible, said: `filter({ visible: ${options.visible} })` });
    if (options.has) steps.push({ kind: "has", steps: options.has._steps, not: false, said: `filter({ has: ${options.has} })` });
    if (options.hasNot) steps.push({ kind: "has", steps: options.hasNot._steps, not: true, said: `filter({ hasNot: ${options.hasNot} })` });
    return steps;
  };

  const finding = (type) => {
    const add = {
      locator(selector, options) {
        return this._next([...(selector instanceof Locator ? selector._steps : cssSteps(selector)), ...filterSteps(options)]);
      },
      getByRole(role, options) {
        return this._next([roleStep(role, options)]);
      },
      getByText(text, options) {
        return this._next([textStep(text, options)]);
      },
      getByLabel(text, options) {
        return this._next([labelStep(text, options)]);
      },
      getByPlaceholder(text, options) {
        return this._next([attributeStep("getByPlaceholder", "placeholder", text, options)]);
      },
      getByAltText(text, options) {
        return this._next([attributeStep("getByAltText", "alt", text, options)]);
      },
      getByTitle(text, options) {
        return this._next([attributeStep("getByTitle", "title", text, options)]);
      },
      getByTestId(id) {
        return this._next([attributeStep("getByTestId", "data-testid", id, { exact: true })]);
      },
      frameLocator(selector) {
        return new FrameLocator(this._page ?? this, [...(this._steps ?? []), ...cssSteps(selector), { kind: "frame", said: "contentFrame()" }]);
      },
    };
    Object.assign(type.prototype, add);
  };

  class FrameLocator {
    constructor(page, steps) {
      this._page = page;
      this._steps = steps;
    }
    _next(steps) {
      return new Locator(this._page, [...this._steps, ...steps]);
    }
    _which(index, said) {
      return new FrameLocator(this._page, [...this._steps.slice(0, -1), { kind: "pick", index, said }, this._steps.at(-1)]);
    }
    first() {
      return this._which(0, "first()");
    }
    last() {
      return this._which(-1, "last()");
    }
    nth(index) {
      return this._which(index, `nth(${index})`);
    }
    owner() {
      return new Locator(this._page, this._steps.slice(0, -1));
    }
  }

  class Locator {
    constructor(page, steps) {
      this._page = page;
      this._steps = steps;
    }
    _next(steps) {
      return new Locator(this._page, [...this._steps, ...steps]);
    }
    _do(name, run, said = "") {
      const about = plainTarget(this._steps);
      const secret = name === "fill" && /password|has[lł]o|secret|pin\b|cvc/i.test(about);
      const words = secret ? '"••••••"' : said;
      return call(`${this}.${name}(${words})`, (entry) => {
        this._entry = entry;
        if (running) running.page = this._page;
        return this._page._settle().then(run);
      }, plainActions[name]?.(about, words) ?? `${name} on ${about}`, this._page);
    }
    toString() {
      return this._steps.map((step) => step.said).join(".");
    }
    page() {
      return this._page;
    }
    first() {
      return this._next([{ kind: "pick", index: 0, said: "first()" }]);
    }
    last() {
      return this._next([{ kind: "pick", index: -1, said: "last()" }]);
    }
    nth(index) {
      return this._next([{ kind: "pick", index, said: `nth(${index})` }]);
    }
    filter(options) {
      return this._next(filterSteps(options));
    }
    or(other) {
      return this._next([{ kind: "or", steps: other._steps, said: `or(${other})` }]);
    }
    contentFrame() {
      return new FrameLocator(this._page, [...this._steps, { kind: "frame", said: "contentFrame()" }]);
    }
    count() {
      return this._do("count", async () => (await this._look()).elements.length);
    }
    all() {
      return this._do("all", async () => Array.from({ length: (await this._look()).elements.length }, (_, at) => this.nth(at)));
    }
    // What is there now, looked at again when the page changed under the look.
    _look() {
      return until(deadlineOf(), async () => ({ done: true, value: await find(this._page, this._steps) }));
    }
    click(options) {
      return this._do("click", () => pressOn(this, options));
    }
    dblclick(options) {
      return this._do("dblclick", () => pressOn(this, { ...options, clickCount: 2 }));
    }
    hover(options) {
      return this._do("hover", () => pressOn(this, { ...options, _hover: true }));
    }
    fill(value, options) {
      return this._do("fill", async () => {
        if (typeof value !== "string") throw new Error(`fill takes a text, and got ${show(value)}`);
        await actOn(this, ["visible", "enabled", "editable"], options, async (frame, element) => {
          if ((await frame.ask("startFill", [element, value])) === "type") {
            if (value === "") await pressKeys(this._page, "Delete");
            else await send("Input.insertText", { text: value }, this._page._session);
          }
          return { done: true };
        });
      }, show(value));
    }
    clear(options) {
      return this.fill("", options);
    }
    pressSequentially(text, options) {
      return this._do("pressSequentially", async () => {
        await actOn(this, ["visible", "enabled"], options, async (frame, element) => ({ done: true, value: await frame.ask("focus", [element]) }));
        await typeText(this._page, text, options?.delay);
      }, show(text));
    }
    press(keys, options) {
      return this._do("press", async () => {
        await actOn(this, [], options, async (frame, element) => ({ done: true, value: await frame.ask("focus", [element]) }));
        await pressKeys(this._page, keys, options?.delay);
      }, show(keys));
    }
    focus(options) {
      return this._do("focus", () => actOn(this, [], options, async (frame, element) => ({ done: true, value: await frame.ask("focus", [element]) })));
    }
    blur(options) {
      return this._do("blur", () => actOn(this, [], options, async (frame, element) => ({ done: true, value: await frame.ask("blur", [element]) })));
    }
    setChecked(wanted, options) {
      return this._do(wanted ? "check" : "uncheck", async () => {
        const is = () => actOn(this, [], options, async (frame, element) => ({ done: true, value: await frame.ask("read", [element, "checked"]) }));
        if ((await is()) === wanted) return;
        await pressOn(this, options);
        if ((await is()) !== wanted) throw new Error(`it was clicked, and it is still ${wanted ? "not checked" : "checked"}`);
      });
    }
    check(options) {
      return this.setChecked(true, options);
    }
    uncheck(options) {
      return this.setChecked(false, options);
    }
    selectOption(values, options) {
      return this._do("selectOption", () => {
        const wanted = (Array.isArray(values) ? values : values === null ? [] : [values]);
        return actOn(this, ["visible", "enabled"], options, async (frame, element) => {
          const answer = await frame.ask("select", [element, wanted]);
          if (answer.missing) return { done: false, why: `there is no option ${answer.missing}. It has: ${answer.options.map((one) => JSON.stringify(one)).join(", ")}` };
          return { done: true, value: answer.values };
        });
      }, show(values));
    }
    setInputFiles(files, options) {
      return this._do("setInputFiles", () => {
        const list = Array.isArray(files) ? files : [files];
        return actOn(this, [], options, async (frame, element) => {
          if (list.every((one) => typeof one === "string")) await send("DOM.setFileInputFiles", { objectId: element.id, files: list.map((one) => host("path", one)) }, frame.sessionId);
          else await frame.ask("giveFiles", [element, list.map((one) => ({ name: one.name, mimeType: one.mimeType ?? "", base64: one.base64 ?? toBase64(one.buffer) }))]);
          return { done: true };
        });
      });
    }
    dispatchEvent(type, init, options) {
      return this._do("dispatchEvent", () => actOn(this, [], options, async (frame, element) => ({ done: true, value: await frame.ask("send", [element, type, init ?? {}]) })), show(type));
    }
    scrollIntoViewIfNeeded(options) {
      return this._do("scrollIntoViewIfNeeded", () => actOn(this, ["visible", "still"], options, async (frame, element) => ({ done: true, value: await frame.ask("scrollTo", [element, 0]) })));
    }
    _read(name, what, argument, options) {
      return this._do(name, () => actOn(this, [], options, async (frame, element) => ({ done: true, value: await frame.ask("read", [element, what, argument]) })));
    }
    textContent(options) {
      return this._read("textContent", "textContent", null, options);
    }
    innerText(options) {
      return this._read("innerText", "innerText", null, options);
    }
    innerHTML(options) {
      return this._read("innerHTML", "innerHTML", null, options);
    }
    inputValue(options) {
      return this._read("inputValue", "value", null, options);
    }
    getAttribute(name, options) {
      return this._read("getAttribute", "attribute", name, options);
    }
    isEnabled(options) {
      return this._read("isEnabled", "enabled", null, options);
    }
    isDisabled(options) {
      return this._do("isDisabled", async () => !(await this.isEnabled(options)));
    }
    isEditable(options) {
      return this._read("isEditable", "editable", null, options);
    }
    isChecked(options) {
      return this._read("isChecked", "checked", null, options);
    }
    isVisible() {
      return this._do("isVisible", () => until(deadlineOf(), async () => {
        const found = await one(this._page, this._steps);
        return { done: true, value: found.elements.length > 0 && (await found.frame.ask("read", [found.elements[0], "visible"])) };
      }));
    }
    isHidden() {
      return this._do("isHidden", async () => !(await this.isVisible()));
    }
    _readAll(name, what) {
      return this._do(name, () => until(deadlineOf(), async () => {
        const { frame, elements } = await find(this._page, this._steps);
        return { done: true, value: elements.length === 0 ? [] : await frame.ask("readAll", [await frame.list(elements), what, null]) };
      }));
    }
    allTextContents() {
      return this._readAll("allTextContents", "textContent");
    }
    allInnerTexts() {
      return this._readAll("allInnerTexts", "innerText");
    }
    boundingBox(options) {
      return this._do("boundingBox", () => actOn(this, [], options, async (frame, element) => ({ done: true, value: await boxInWindow(this._page, frame, element) })));
    }
    evaluate(work, argument, options) {
      return this._do("evaluate", () => actOn(this, [], options, async (frame, element) => ({ done: true, value: await inMain(frame, [element], (names) => `(${work})(${names[0]}, argument)`, argument) })));
    }
    evaluateAll(work, argument) {
      return this._do("evaluateAll", () => until(deadlineOf(), async () => {
        const { frame, elements } = await find(this._page, this._steps);
        return { done: true, value: await inMain(frame, elements, (names) => `(${work})([${names.join(", ")}], argument)`, argument) };
      }));
    }
    waitFor(options = {}) {
      const state = options.state ?? "visible";
      return this._do("waitFor", () => until(deadlineOf(options.timeout, this._page._context._options.actionTimeout), async () => {
        const found = await one(this._page, this._steps);
        const there = found.elements.length > 0;
        const seen = there && (state === "visible" || state === "hidden") && (await found.frame.ask("read", [found.elements[0], "visible"]));
        const done = { visible: seen, hidden: !seen, attached: there, detached: !there }[state];
        return done ? { done } : { done, why: there ? (seen ? "it is visible" : "it is there, but not visible") : "nothing on the page matches" };
      }), state === "visible" ? "" : `{ state: '${state}' }`);
    }
    screenshot(options = {}) {
      return this._do("screenshot", () => actOn(this, ["visible", "still"], options, async (frame, element) => {
        await frame.ask("scrollTo", [element, 0]);
        const box = await boxInWindow(this._page, frame, element);
        return { done: true, value: await this._page._capture(options.path, box) };
      }));
    }
  }
  finding(FrameLocator);
  finding(Locator);

  const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  const toBase64 = (given) => {
    if (typeof given !== "string" && !(given instanceof Uint8Array)) throw new Error("a file's buffer is a text or a Uint8Array");
    const bytes = typeof given === "string" ? Uint8Array.from(unescape(encodeURIComponent(given)), (one) => one.charCodeAt(0)) : given;
    let out = "";
    for (let at = 0; at < bytes.length; at += 3) {
      const three = (bytes[at] << 16) | ((bytes[at + 1] ?? 0) << 8) | (bytes[at + 2] ?? 0);
      out += letters[three >> 18] + letters[(three >> 12) & 63] + (at + 1 < bytes.length ? letters[(three >> 6) & 63] : "=") + (at + 2 < bytes.length ? letters[three & 63] : "=");
    }
    return out;
  };
  globalThis.Buffer = { from: (given, kind) => (kind === "base64" ? { base64: given } : typeof given === "string" ? Uint8Array.from(unescape(encodeURIComponent(given)), (one) => one.charCodeAt(0)) : Uint8Array.from(given)) };

  // A test's own function run among the page's scripts, the elements it is about given.
  const inMain = async (frame, elements, body, argument) => {
    const { result: root } = await send("Runtime.evaluate", { expression: "globalThis", ...(frame.main ? { contextId: frame.main } : {}) }, frame.sessionId);
    const moved = [];
    for (const element of elements) {
      const { node } = await send("DOM.describeNode", { objectId: element.id }, frame.sessionId);
      const { object } = await send("DOM.resolveNode", { backendNodeId: node.backendNodeId, ...(frame.main ? { executionContextId: frame.main } : {}) }, frame.sessionId);
      moved.push(new Handle(object.objectId));
    }
    const names = moved.map((_, at) => `element${at}`);
    return frame.run(`async function(argument, ${names.join(", ")}) { return ${body(names)}; }`, root.objectId, [argument, ...moved], false);
  };

  // ---- pages ----
  class Keyboard {
    constructor(page) {
      this._page = page;
    }
    press(keys, options) {
      return call(`keyboard.press(${show(keys)})`, () => pressKeys(this._page, keys, options?.delay));
    }
    type(text, options) {
      return call(`keyboard.type(${show(text)})`, () => typeText(this._page, text, options?.delay));
    }
    insertText(text) {
      return call(`keyboard.insertText(${show(text)})`, () => send("Input.insertText", { text }, this._page._session));
    }
    down(key) {
      return call(`keyboard.down(${show(key)})`, () => keyDown(this._page, key));
    }
    up(key) {
      return call(`keyboard.up(${show(key)})`, () => keyUp(this._page, key));
    }
  }

  class Mouse {
    constructor(page) {
      this._page = page;
    }
    _send(type, more) {
      const page = this._page;
      return send("Input.dispatchMouseEvent", { type, ...page._mouse, modifiers: page._held, ...more }, page._session);
    }
    move(x, y, { steps = 1 } = {}) {
      return call(`mouse.move(${x}, ${y})`, async () => {
        const from = this._page._mouse;
        for (let step = 1; step <= steps; step++) {
          this._page._mouse = { x: from.x + ((x - from.x) * step) / steps, y: from.y + ((y - from.y) * step) / steps };
          await this._send("mouseMoved", { button: this._page._down ? "left" : "none", buttons: this._page._down ? 1 : 0 });
        }
      });
    }
    down() {
      return call("mouse.down()", async () => {
        this._page._down = true;
        await this._send("mousePressed", { button: "left", buttons: 1, clickCount: 1 });
      });
    }
    up() {
      return call("mouse.up()", async () => {
        this._page._down = false;
        await this._send("mouseReleased", { button: "left", buttons: 0, clickCount: 1 });
      });
    }
    click(x, y, options) {
      return call(`mouse.click(${x}, ${y})`, async () => {
        const started = this._page._startWatch();
        this._page._mouse = { x, y };
        await this._send("mouseMoved");
        await press(this._page, x, y, options);
        await this._page._settled(started);
      });
    }
    wheel(deltaX, deltaY) {
      return call(`mouse.wheel(${deltaX}, ${deltaY})`, () => this._send("mouseWheel", { deltaX, deltaY }));
    }
  }

  class Request {
    constructor(page, sent) {
      Object.assign(this, { _page: page, _sent: sent, _answer: null, _failure: null, _done: deferred() });
    }
    url() {
      return this._sent.request.url;
    }
    method() {
      return this._sent.request.method;
    }
    postData() {
      return this._sent.request.postData ?? null;
    }
    postDataJSON() {
      return JSON.parse(this._sent.request.postData ?? "null");
    }
    headers() {
      return lowered(this._sent.request.headers);
    }
    resourceType() {
      return this._sent.type?.toLowerCase();
    }
    failure() {
      return this._failure === null ? null : { errorText: this._failure };
    }
  }

  class Response {
    constructor(request, answer, sessionId) {
      Object.assign(this, { _request: request, _answer: answer, _session: sessionId });
    }
    url() {
      return this._answer.url;
    }
    status() {
      return this._answer.status;
    }
    statusText() {
      return this._answer.statusText;
    }
    ok() {
      return this._answer.status === 0 || (this._answer.status >= 200 && this._answer.status < 300);
    }
    headers() {
      return lowered(this._answer.headers);
    }
    request() {
      return this._request;
    }
    text() {
      return call("response.text()", async () => {
        await this._request._done.promise;
        const { body, base64Encoded } = await send("Network.getResponseBody", { requestId: this._request._sent.requestId }, this._session);
        if (base64Encoded) throw new Error("the answer is not text");
        return body;
      });
    }
    json() {
      return call("response.json()", async () => JSON.parse(await this.text()));
    }
  }
  const lowered = (headers) => Object.fromEntries(Object.entries(headers).map(([name, value]) => [name.toLowerCase(), value]));
  const deferred = () => {
    const made = {};
    made.promise = new Promise((resolve, reject) => Object.assign(made, { resolve, reject }));
    made.promise.catch(() => {});
    return made;
  };

  class Dialog {
    constructor(page, opened) {
      Object.assign(this, { _page: page, _opened: opened, _answered: false });
    }
    type() {
      return this._opened.type;
    }
    message() {
      return this._opened.message;
    }
    defaultValue() {
      return this._opened.defaultPrompt ?? "";
    }
    accept(text) {
      return call("dialog.accept()", () => this._answer(true, text));
    }
    dismiss() {
      return call("dialog.dismiss()", () => this._answer(false));
    }
    async _answer(accept, promptText) {
      if (this._answered) throw new Error("the dialog was answered already");
      this._answered = true;
      await send("Page.handleJavaScriptDialog", { accept, promptText }, this._page._session);
    }
  }

  const loadStates = { load: "load", domcontentloaded: "DOMContentLoaded", networkidle: "networkIdle", commit: "commit" };

  // How long a step waits at most for the page to be done, how often it looks, and how old a
  // request is before it counts as a long poll.
  const settleMaxMs = 10000;
  const settleStepMs = 25;
  const fetchLongMs = 10000;

  // What a frame's page still has to do, read among its own scripts: its islands' loader says
  // (`Publr.islands.busy`); before the loader has run, a placeholder is work to come.
  const busyExpression = `(() => {
    const islands = window.Publr?.islands;
    if (typeof islands?.busy === "function") return islands.busy();
    return document.readyState !== "complete" && document.querySelector("publr-island:not([defer])") ? 1 : 0;
  })()`;
  const busyIn = async (frame) => {
    const { result } = await send("Runtime.evaluate", { expression: busyExpression, returnByValue: true, ...(frame.main ? { contextId: frame.main } : {}) }, frame.sessionId);
    return Number(result?.value ?? 0);
  };

  class Page {
    constructor(context, targetId, sessionId, opener) {
      Object.assign(this, { _context: context, _target: targetId, _session: sessionId, _opener: opener, _frames: new Map(), _requests: new Map(), _waits: new Set(), _handlers: new Map(), _closed: false, _held: 0, _mouse: { x: 0, y: 0 }, _down: false, _moves: 0, _coming: new Map(), _errors: [], _said: [], _answers: new Map(), _fetching: new Map() });
      this._main = new FrameState(this, targetId, null, sessionId);
      this._frames.set(targetId, this._main);
      this.keyboard = new Keyboard(this);
      this.mouse = new Mouse(this);
    }

    async _start(options) {
      listeners.set(this._session, (method, params) => this._heard(this._session, method, params));
      const tell = (method, params) => send(method, params, this._session);
      // All sent at once: a page another one opened answers nothing until it may go on.
      const [tree] = await Promise.all([
        tell("Page.enable").then(() => tell("Page.getFrameTree")),
        tell("Runtime.enable"),
        tell("Network.enable"),
        tell("DOM.enable"),
        tell("Accessibility.enable"),
        tell("Page.setLifecycleEventsEnabled", { enabled: true }),
        tell("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: true, flatten: true }),
        tell("Emulation.setFocusEmulationEnabled", { enabled: true }),
        ...this._look(options),
        tell("Runtime.runIfWaitingForDebugger"),
      ]);
      // It may have gone further since it answered.
      if (this._moves === 0) this._tree(tree.frameTree, null, this._session);
    }
    _look(options) {
      const tell = (method, params) => send(method, params, this._session);
      const size = options.viewport ?? { width: 1280, height: 720 };
      this._size = size;
      const work = [
        tell("Emulation.setDeviceMetricsOverride", { width: size.width, height: size.height, deviceScaleFactor: options.deviceScaleFactor ?? 1, mobile: Boolean(options.isMobile) }),
        tell("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: options.colorScheme ?? "light" }, { name: "prefers-reduced-motion", value: options.reducedMotion ?? "no-preference" }] }),
      ];
      if (options.hasTouch) work.push(tell("Emulation.setTouchEmulationEnabled", { enabled: true }));
      if (options.locale) work.push(tell("Emulation.setLocaleOverride", { locale: options.locale }), tell("Network.setExtraHTTPHeaders", { headers: { "Accept-Language": options.locale } }));
      if (options.timezoneId) work.push(tell("Emulation.setTimezoneOverride", { timezoneId: options.timezoneId }));
      return work;
    }
    _tree(tree, parent, sessionId) {
      const frame = this._frame(tree.frame.id, parent, sessionId);
      frame.moved(tree.frame.url + (tree.frame.urlFragment ?? ""), tree.frame.loaderId);
      for (const child of tree.childFrames ?? []) this._tree(child, frame, sessionId);
    }
    _frame(id, parent, sessionId) {
      let frame = this._frames.get(id);
      if (!frame) {
        frame = new FrameState(this, id, parent, sessionId);
        this._frames.set(id, frame);
      }
      return frame;
    }
    _heard(sessionId, method, params) {
      switch (method) {
        case "Page.frameAttached":
          this._frame(params.frameId, this._frames.get(params.parentFrameId) ?? null, sessionId);
          break;
        case "Page.frameNavigated": {
          const frame = this._frame(params.frame.id, this._frames.get(params.frame.parentId) ?? null, sessionId);
          frame.sessionId = sessionId;
          frame.moved(params.frame.url + (params.frame.urlFragment ?? ""), params.frame.loaderId);
          this._coming.delete(params.frame.id);
          if (frame === this._main) {
            this._moves++;
            // Where the test went, for whoever compares the site's pages later (`visited`).
            running?.visited.add(params.frame.url);
          }
          break;
        }
        case "Page.navigatedWithinDocument": {
          const frame = this._frames.get(params.frameId);
          if (frame) frame.url = params.url;
          this._coming.delete(params.frameId);
          break;
        }
        case "Page.frameRequestedNavigation":
          if (params.disposition === "currentTab") this._coming.set(params.frameId, params.url);
          break;
        case "Page.frameStartedNavigating":
          if (params.navigationType !== "sameDocument") this._coming.set(params.frameId, params.url);
          break;
        case "Page.frameStoppedLoading":
        case "Page.frameClearedScheduledNavigation":
          this._coming.delete(params.frameId);
          break;
        case "Page.downloadWillBegin":
          this._coming.delete(params.frameId);
          break;
        case "Page.frameDetached":
          if (params.reason !== "swap") this._dropFrame(params.frameId);
          break;
        case "Page.lifecycleEvent": {
          const frame = this._frames.get(params.frameId);
          if (!frame) break;
          if (params.name === "init" || params.name === "commit") {
            if (params.loaderId !== frame.loader) frame.moved(frame.url, params.loaderId);
          }
          if (params.loaderId === frame.loader) frame.reached.add(params.name);
          break;
        }
        case "Runtime.executionContextCreated": {
          const about = params.context.auxData;
          const frame = this._frames.get(about?.frameId);
          if (frame && about.isDefault) {
            frame.main = params.context.id;
            frame.sessionId = sessionId;
          }
          break;
        }
        case "Runtime.executionContextsCleared":
          for (const frame of this._frames.values()) if (frame.sessionId === sessionId) Object.assign(frame, { helper: null, main: null });
          break;
        case "Runtime.consoleAPICalled":
          this._said.push({ type: params.type, text: params.args.map((one) => (one.value !== undefined ? String(one.value) : (one.description ?? one.type))).join(" ") });
          this._tell("console", consoleMessage(this._said.at(-1)));
          break;
        case "Runtime.exceptionThrown": {
          const error = new PageError(params.exceptionDetails);
          this._errors.push(error.message);
          this._tell("pageerror", error);
          break;
        }
        case "Page.javascriptDialogOpening": {
          const dialog = new Dialog(this, params);
          const heard = this._tell("dialog", dialog);
          if (!heard) dialog._answer(params.type === "beforeunload").catch(() => {});
          break;
        }
        case "Network.requestWillBeSent": {
          const before = this._requests.get(params.requestId);
          if (params.type === "Fetch" || params.type === "XHR") this._fetching.set(params.requestId, now());
          // What the test asked of the site's logic, for the list of what no test reached.
          if (/\/_(actions|islands)\//.test(params.request.url)) running?.reached.add(params.request.url.replace(/^[a-z]+:\/\/[^/]+/i, ""));
          if (before && params.redirectResponse) this._answered(before, params.redirectResponse, sessionId, true);
          const request = new Request(this, params);
          this._requests.set(params.requestId, request);
          this._tell("request", request);
          break;
        }
        case "Network.responseReceived": {
          const request = this._requests.get(params.requestId);
          if (request) this._answered(request, params.response, sessionId, false);
          break;
        }
        case "Network.loadingFinished":
          this._fetching.delete(params.requestId);
          this._requests.get(params.requestId)?._done.resolve();
          this._tell("requestfinished", this._requests.get(params.requestId));
          break;
        case "Network.loadingFailed": {
          this._fetching.delete(params.requestId);
          const request = this._requests.get(params.requestId);
          if (!request) break;
          request._failure = params.errorText;
          request._done.resolve();
          this._tell("requestfailed", request);
          break;
        }
        case "Target.attachedToTarget":
          this._attached(sessionId, params);
          break;
        case "Target.detachedFromTarget":
          dropSession(params.sessionId);
          break;
        case "Inspector.targetCrashed":
          this._closed = true;
          this._crashed = true;
          dropSession(this._session);
          break;
      }
      this._wake();
    }
    _answered(request, answer, sessionId, done) {
      const response = new Response(request, answer, sessionId);
      request._answer = response;
      if (done) request._done.resolve();
      if (request._sent.type === "Document") this._answers.set(request._sent.loaderId, response);
      this._tell("response", response);
    }
    _dropFrame(id) {
      this._frames.delete(id);
      this._coming.delete(id);
      for (const frame of [...this._frames.values()]) if (frame.parent?.id === id) this._dropFrame(frame.id);
    }
    // A frame from another site runs in a process of its own, spoken to on its own session.
    _attached(parentSession, { sessionId, targetInfo, waitingForDebugger }) {
      const tell = (method, params) => send(method, params, sessionId).catch(() => {});
      listeners.set(sessionId, (method, params) => this._heard(sessionId, method, params));
      if (targetInfo.type === "iframe") {
        const frame = this._frame(targetInfo.targetId, null, sessionId);
        Object.assign(frame, { sessionId, helper: null, main: null });
        tell("Page.enable");
        tell("Runtime.enable");
        tell("Network.enable");
        tell("DOM.enable");
        tell("Accessibility.enable");
        tell("Page.setLifecycleEventsEnabled", { enabled: true });
        tell("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: true, flatten: true });
        tell("Emulation.setFocusEmulationEnabled", { enabled: true });
        tell("Page.getFrameTree").then((answer) => {
          if (answer) this._tree(answer.frameTree, frame.parent, sessionId);
        });
      }
      if (waitingForDebugger) tell("Runtime.runIfWaitingForDebugger");
    }
    _tell(event, value) {
      const handlers = this._handlers.get(event);
      if (!handlers || handlers.size === 0) return false;
      for (const handler of [...handlers]) {
        try {
          const answer = handler(value);
          if (answer?.then) answer.then(undefined, (error) => running?.failures.push(error));
        } catch (error) {
          running?.failures.push(error);
        }
      }
      return true;
    }
    _wake() {
      for (const wait of [...this._waits]) wait();
    }
    // Waits for something the page's events change.
    _until(deadline, test, why) {
      return new Promise((resolve, reject) => {
        let timer;
        const finish = (settle, value) => {
          this._waits.delete(look);
          clearTimeout(timer);
          settle(value);
        };
        const look = () => {
          try {
            const answer = test();
            if (answer) finish(resolve, answer);
            else if (this._closed) finish(reject, new TestError(this._crashed ? "the page crashed" : "the page was closed"));
          } catch (error) {
            finish(reject, error);
          }
        };
        this._waits.add(look);
        if (deadline !== Infinity) timer = setTimeout(() => finish(reject, new TestError(typeof why === "function" ? why() : why)), Math.max(0, deadline - now()));
        look();
      });
    }
    // Around an input: when it sends the page elsewhere, the next call starts there.
    _startWatch() {
      return { moves: this._moves };
    }
    async _settled(started) {
      if (this._closed) return;
      try {
        await send("Runtime.evaluate", { expression: "0" }, this._session);
      } catch (error) {
        if (!(error instanceof Gone)) throw error;
      }
      if (!this._coming.has(this._main.id)) return;
      const deadline = deadlineOf(10000);
      await this._until(deadline, () => this._moves > started.moves || !this._coming.has(this._main.id), "the page it led to did not answer").catch((error) => {
        if (!this._closed) throw error;
      });
    }
    async _reach(state, deadline, loader) {
      const name = loadStates[state];
      if (!name) throw new Error(`"${state}" is not a load state: load, domcontentloaded, networkidle or commit`);
      await this._until(deadline, () => (!loader || this._main.loader === loader) && (state === "commit" || this._main.reached.has(name)), () => `${this._main.url} did not finish (waited for "${state}")`);
    }
    _next(steps) {
      return new Locator(this, steps);
    }
    // Until the page is done with what it started: its islands filled, its own calls and
    // fetches answered (`Publr.islands.busy`, and the requests on their way). Never fails:
    // a page still busy at the end is acted on as it is, and the step says why if that fails.
    // A request older than `fetchLongMs` is a long poll, not work to wait for.
    async _settle() {
      const deadline = Math.min(deadlineOf(), now() + settleMaxMs);
      while (!this._closed) {
        const fetching = [...this._fetching.values()].some((at) => now() - at < fetchLongMs);
        const islands = fetching ? 1 : await busyIn(this._main).catch(() => 0);
        if (!fetching && !islands) return;
        if (now() >= deadline) return;
        await sleep(settleStepMs);
      }
    }
    _do(name, run, said = "") {
      if (running) running.page = this;
      return call(`page.${name}(${said})`, async (entry) => {
        const answer = await run();
        await snap(entry, this);
        return answer;
      }, plainPage[name]?.(said), this);
    }
    goto(url, options = {}) {
      return this._do("goto", async () => {
        const whole = resolveUrl(url, this._context._options.baseURL);
        const deadline = deadlineOf(options.timeout, this._context._options.navigationTimeout);
        const work = send("Page.navigate", { url: whole, referrer: options.referer }, this._session);
        const late = sleepUntil(deadline).then(() => Promise.reject(new TestError(`${whole} did not answer`)));
        const { loaderId, errorText, isDownload } = await Promise.race([work, late.promise ?? late]);
        if (errorText && !isDownload) throw new Error(`${whole} did not open: ${errorText}`);
        if (!loaderId) return null;
        await this._reach(options.waitUntil ?? "load", deadline, loaderId);
        await this._settle();
        return this._answers.get(loaderId) ?? null;
      }, show(url));
    }
    _moveBy(name, move, options = {}) {
      return this._do(name, async () => {
        const before = this._moves;
        const deadline = deadlineOf(options.timeout, this._context._options.navigationTimeout);
        if ((await move()) === false) return null;
        await this._until(deadline, () => this._moves > before, `the page did not ${name}`);
        await this._reach(options.waitUntil ?? "load", deadline);
        await this._settle();
        return this._answers.get(this._main.loader) ?? null;
      });
    }
    reload(options) {
      return this._moveBy("reload", () => send("Page.reload", {}, this._session), options);
    }
    _history(by) {
      return async () => {
        const { currentIndex, entries } = await send("Page.getNavigationHistory", {}, this._session);
        const entry = entries[currentIndex + by];
        if (!entry) return false;
        const before = this._main.url;
        await send("Page.navigateToHistoryEntry", { entryId: entry.id }, this._session);
        const moves = this._moves;
        // A step within the page (a hash, pushState) loads nothing.
        await this._until(deadlineOf(10000), () => this._main.url !== before || this._moves > moves, "the page did not move");
        this._moves++;
        return true;
      };
    }
    goBack(options) {
      return this._do("goBack", () => this._history(-1)().then((moved) => moved && this._reach(options?.waitUntil ?? "load", deadlineOf(options?.timeout)).then(() => null)));
    }
    goForward(options) {
      return this._do("goForward", () => this._history(1)().then((moved) => moved && this._reach(options?.waitUntil ?? "load", deadlineOf(options?.timeout)).then(() => null)));
    }
    url() {
      return this._main.url;
    }
    title() {
      return this._do("title", () => this._evaluate("document.title"));
    }
    content() {
      return this._do("content", () => this._evaluate("(document.doctype ? new XMLSerializer().serializeToString(document.doctype) : '') + document.documentElement.outerHTML"));
    }
    setContent(html, options = {}) {
      return this._do("setContent", async () => {
        this._main.reached.clear();
        await send("Page.setDocumentContent", { frameId: this._main.id, html }, this._session);
        this._main.helper = null;
        await until(deadlineOf(options.timeout), async () => ((await this._evaluate("document.readyState")) === "complete" ? { done: true } : { done: false, why: "the page did not finish loading" }));
      });
    }
    _evaluate(expression) {
      return until(deadlineOf(), async () => {
        const answer = await send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true, userGesture: true, ...(this._main.main ? { contextId: this._main.main } : {}) }, this._session);
        if (answer.exceptionDetails) throw new PageError(answer.exceptionDetails);
        return { done: true, value: answer.result.value };
      });
    }
    evaluate(work, argument) {
      return this._do("evaluate", async () => {
        if (typeof work === "string") return this._evaluate(work);
        const answer = await inMain(this._main, [], () => `(${work})(argument)`, argument);
        return answer;
      });
    }
    waitForFunction(work, argument, options = {}) {
      return this._do("waitForFunction", () => until(deadlineOf(options.timeout), async () => {
        const value = typeof work === "string" ? await this._evaluate(work) : await inMain(this._main, [], () => `(${work})(argument)`, argument);
        return value ? { done: true, value } : { done: false, why: "it never answered true" };
      }));
    }
    waitForTimeout(ms) {
      return this._do("waitForTimeout", () => sleep(ms), String(ms));
    }
    waitForURL(url, options = {}) {
      return this._do("waitForURL", async () => {
        const deadline = deadlineOf(options.timeout, this._context._options.navigationTimeout);
        await this._until(deadline, () => urlMatches(url, this._main.url, this._context._options.baseURL), () => `the page is at ${this._main.url}`);
        await this._reach(options.waitUntil ?? "load", deadline);
      }, show(url));
    }
    waitForLoadState(state = "load", options = {}) {
      return this._do("waitForLoadState", () => this._reach(state, deadlineOf(options.timeout)), show(state));
    }
    waitForSelector(selector, options) {
      return this._do("waitForSelector", async () => {
        const found = this.locator(selector);
        await found.first().waitFor(options);
        return found.first();
      }, show(selector));
    }
    waitForEvent(event, given = {}) {
      const test = typeof given === "function" ? given : given.predicate;
      return this._do("waitForEvent", () => new Promise((resolve, reject) => {
        const heard = (value) => {
          if (test && !test(value)) return;
          this.off(event, heard);
          clearTimeout(timer);
          resolve(value);
        };
        const deadline = deadlineOf(given.timeout);
        const timer = setTimeout(() => {
          this.off(event, heard);
          reject(new TestError(`no "${event}" came`));
        }, Math.max(0, Math.min(deadline, now() + 86400000) - now()));
        this.on(event, heard);
      }), show(event));
    }
    waitForResponse(asked, options = {}) {
      return this.waitForEvent("response", { ...options, predicate: typeof asked === "function" ? asked : (one) => urlMatches(asked, one.url(), this._context._options.baseURL) });
    }
    waitForRequest(asked, options = {}) {
      return this.waitForEvent("request", { ...options, predicate: typeof asked === "function" ? asked : (one) => urlMatches(asked, one.url(), this._context._options.baseURL) });
    }
    on(event, handler) {
      const known = ["dialog", "console", "pageerror", "request", "response", "requestfinished", "requestfailed", "popup", "close"];
      if (!known.includes(event)) throw new TestError(`page.on("${event}") is not in Publr's test runner. It has: ${known.join(", ")}`, whereNow());
      if (!this._handlers.has(event)) this._handlers.set(event, new Set());
      this._handlers.get(event).add(handler);
      return this;
    }
    once(event, handler) {
      const heard = (value) => {
        this.off(event, heard);
        return handler(value);
      };
      return this.on(event, heard);
    }
    off(event, handler) {
      this._handlers.get(event)?.delete(handler);
      return this;
    }
    setViewportSize(size) {
      return this._do("setViewportSize", async () => {
        this._size = size;
        await send("Emulation.setDeviceMetricsOverride", { ...size, deviceScaleFactor: 1, mobile: false }, this._session);
      }, show(size));
    }
    viewportSize() {
      return this._size;
    }
    screenshot(options = {}) {
      return this._do("screenshot", () => this._capture(options.path, options.clip, options.fullPage));
    }
    async _capture(path, clip, whole) {
      let area = clip ? { ...clip, scale: 1 } : undefined;
      if (whole) {
        const { cssContentSize } = await send("Page.getLayoutMetrics", {}, this._session);
        area = { x: 0, y: 0, width: cssContentSize.width, height: Math.min(16384, cssContentSize.height), scale: 1 };
      }
      const { data } = await send("Page.captureScreenshot", { format: "png", clip: area, captureBeyondViewport: Boolean(whole) }, this._session);
      if (path) host("write", JSON.stringify({ path, base64: data }));
      return { base64: data };
    }
    context() {
      return this._context;
    }
    opener() {
      return this._opener ?? null;
    }
    isClosed() {
      return this._closed;
    }
    bringToFront() {
      return this._do("bringToFront", () => send("Page.bringToFront", {}, this._session));
    }
    close() {
      return this._do("close", async () => {
        if (this._closed) return;
        await send("Target.closeTarget", { targetId: this._target });
        await this._until(deadlineOf(5000), () => this._closed, "the page did not close").catch(() => {});
      });
    }
    _left() {
      if (this._closed) return;
      this._closed = true;
      dropSession(this._session);
      this._tell("close", this);
      this._wake();
    }
  }
  finding(Page);
  // The shorthands Playwright keeps on a page: the same as the locator's.
  for (const name of ["click", "dblclick", "hover", "fill", "press", "check", "uncheck", "selectOption", "setInputFiles", "focus", "textContent", "innerText", "innerHTML", "inputValue", "getAttribute", "isVisible", "isHidden", "isEnabled", "isDisabled", "isChecked", "dispatchEvent"]) {
    Page.prototype[name] = function (selector, ...rest) {
      return this.locator(selector)[name](...rest);
    };
  }
  const consoleMessage = (said) => ({ type: () => said.type, text: () => said.text });
  const sleepUntil = (deadline) => new Promise((done) => (deadline === Infinity ? undefined : setTimeout(done, Math.max(0, deadline - now()))));

  // ---- a browser's separate visitors ----
  class BrowserContext {
    constructor(browser, id, options) {
      Object.assign(this, { _browser: browser, _id: id, _options: options, _pages: [], _opening: new Map() });
    }
    pages() {
      return this._pages.filter((page) => !page._closed);
    }
    newPage() {
      return call("context.newPage()", async () => {
        const { targetId } = await send("Target.createTarget", { url: "about:blank", browserContextId: this._id });
        return this._opened(targetId);
      }, "Opens a new tab");
    }
    _opened(targetId) {
      const ready = this._pages.find((page) => page._target === targetId && page._ready);
      if (ready) return ready;
      if (!this._opening.has(targetId)) this._opening.set(targetId, deferred());
      return this._opening.get(targetId).promise;
    }
    async _arrived(sessionId, targetInfo) {
      const opener = this._pages.find((page) => page._target === targetInfo.openerId);
      const page = new Page(this, targetInfo.targetId, sessionId, opener);
      this._pages.push(page);
      await page._start(this._options);
      if (given.slow > 0) await this._watched(page, sessionId);
      page._ready = true;
      this._opening.get(targetInfo.targetId)?.resolve(page);
      this._opening.delete(targetInfo.targetId);
      opener?._tell("popup", page);
    }
    // A window to watch: in front, and as large as the page the test sees, with no empty band.
    async _watched(page, sessionId) {
      await send("Page.bringToFront", {}, sessionId).catch(() => {});
      // The blank window the browser started with is closed: only the test's is there to watch.
      const { defaultBrowserContextId } = await send("Target.getBrowserContexts").catch(() => ({}));
      const { targetInfos } = await send("Target.getTargets").catch(() => ({ targetInfos: [] }));
      for (const one of targetInfos) {
        if (one.type === "page" && one.browserContextId === defaultBrowserContextId) await send("Target.closeTarget", { targetId: one.targetId }).catch(() => {});
      }
      const { windowId } = await send("Browser.getWindowForTarget", { targetId: page._target }).catch(() => ({}));
      if (windowId === undefined) return;
      await send("Browser.setContentsSize", { windowId, width: page._size.width, height: page._size.height }).catch(() => {});
    }
    cookies() {
      return call("context.cookies()", async () => (await send("Storage.getCookies", { browserContextId: this._id })).cookies);
    }
    addCookies(cookies) {
      return call("context.addCookies()", () => send("Storage.setCookies", { browserContextId: this._id, cookies: cookies.map((one) => (one.url || one.domain ? one : { ...one, url: this._options.baseURL })) }));
    }
    clearCookies() {
      return call("context.clearCookies()", () => send("Storage.clearCookies", { browserContextId: this._id }));
    }
    grantPermissions(permissions, options = {}) {
      return call("context.grantPermissions()", () => send("Browser.grantPermissions", { permissions: permissions.map((one) => ({ "clipboard-read": "clipboardReadWrite", "clipboard-write": "clipboardSanitizedWrite" })[one] ?? one), origin: options.origin, browserContextId: this._id }));
    }
    close() {
      return call("context.close()", () => this._close(), "This visitor leaves");
    }
    async _close() {
      if (this._gone) return;
      this._gone = true;
      this._browser._contexts.delete(this._id);
      await send("Target.disposeBrowserContext", { browserContextId: this._id }).catch(() => {});
      for (const page of this._pages) page._left();
    }
  }

  class Browser {
    constructor() {
      this._contexts = new Map();
    }
    async _start() {
      listeners.set("", (method, params) => this._heard(method, params));
      await send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: true, flatten: true, filter: [{ type: "page", exclude: false }, { exclude: true }] });
    }
    _heard(method, params) {
      if (method === "Target.attachedToTarget") {
        const context = this._contexts.get(params.targetInfo.browserContextId);
        if (context && params.targetInfo.type === "page") context._arrived(params.sessionId, params.targetInfo).catch(() => {});
        else send("Runtime.runIfWaitingForDebugger", {}, params.sessionId).catch(() => {});
      }
      if (method === "Target.detachedFromTarget") {
        for (const context of this._contexts.values()) for (const page of context._pages) if (page._session === params.sessionId) page._left();
      }
    }
    newContext(options = {}) {
      return call("browser.newContext()", () => this._newContext({ ...given.use, ...(running?.use ?? {}), ...options }), "Another visitor comes, with a browser of their own");
    }
    async _newContext(options) {
      const { browserContextId } = await send("Target.createBrowserContext", { disposeOnDetach: true });
      const context = new BrowserContext(this, browserContextId, options);
      this._contexts.set(browserContextId, context);
      return context;
    }
    newPage(options) {
      return call("browser.newPage()", async () => (await this.newContext(options)).newPage());
    }
  }

  // ---- expect ----
  const same = (a, b, loose) => {
    if (b?.asymmetricMatch) return b.asymmetricMatch(a);
    if (Object.is(a, b)) return true;
    if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
    if (a instanceof Date && b instanceof Date) return a.getTime() === b.getTime();
    if (a instanceof RegExp || b instanceof RegExp) return String(a) === String(b);
    if (Array.isArray(a) !== Array.isArray(b)) return false;
    if (Array.isArray(a)) return a.length === b.length && a.every((one, at) => same(one, b[at], loose));
    const names = new Set([...Object.keys(b), ...(loose ? [] : Object.keys(a))]);
    return [...names].every((name) => same(a[name], b[name], loose));
  };
  const textMatches = (asked, text, part, ignoreCase) => {
    if (asked instanceof RegExp) return new RegExp(asked.source, ignoreCase && !asked.flags.includes("i") ? asked.flags + "i" : asked.flags.replace("g", "")).test(text);
    let [wanted, got] = [clean(String(asked)), clean(text)];
    if (ignoreCase) [wanted, got] = [wanted.toLowerCase(), got.toLowerCase()];
    return part ? got.includes(wanted) : got === wanted;
  };

  const valueChecks = {
    toBe: (got, want) => Object.is(got, want),
    toEqual: (got, want) => same(got, want),
    toStrictEqual: (got, want) => same(got, want),
    toMatchObject: (got, want) => same(got, want, true),
    toBeTruthy: (got) => Boolean(got),
    toBeFalsy: (got) => !got,
    toBeNull: (got) => got === null,
    toBeUndefined: (got) => got === undefined,
    toBeDefined: (got) => got !== undefined,
    toBeNaN: (got) => Number.isNaN(got),
    toContain: (got, want) => (typeof got === "string" ? got.includes(want) : [...got].includes(want)),
    toContainEqual: (got, want) => [...got].some((one) => same(one, want)),
    toMatch: (got, want) => (want instanceof RegExp ? new RegExp(want.source, want.flags.replace("g", "")).test(got) : got.includes(want)),
    toHaveLength: (got, want) => got.length === want,
    toHaveProperty: (got, name, want) => {
      const value = String(name).split(".").reduce((at, key) => at?.[key], got);
      return want === undefined ? value !== undefined : same(value, want);
    },
    toBeGreaterThan: (got, want) => got > want,
    toBeGreaterThanOrEqual: (got, want) => got >= want,
    toBeLessThan: (got, want) => got < want,
    toBeLessThanOrEqual: (got, want) => got <= want,
    toBeCloseTo: (got, want, digits = 2) => Math.abs(got - want) < 10 ** -digits / 2,
    toBeInstanceOf: (got, want) => got instanceof want,
    toThrow: (got, want) => {
      try {
        got();
      } catch (error) {
        return want === undefined || (want instanceof RegExp ? want.test(error.message) : error.message.includes(want));
      }
      return false;
    },
  };

  // Each reads one element and says whether it passes, and what is there instead.
  const readCheck = (what, judge, words) => ({ what, judge, words });
  const elementChecks = {
    toBeVisible: readCheck("visible", (got, [options]) => got === (options?.visible ?? true), () => "visible"),
    toBeHidden: readCheck("visible", (got) => !got, () => "hidden"),
    toBeAttached: readCheck("attached", (got, [options]) => got === (options?.attached ?? true), () => "on the page"),
    toBeEnabled: readCheck("enabled", (got, [options]) => got === (options?.enabled ?? true), () => "enabled"),
    toBeDisabled: readCheck("enabled", (got) => !got, () => "disabled"),
    toBeEditable: readCheck("editable", (got, [options]) => got === (options?.editable ?? true), () => "editable"),
    toBeChecked: readCheck("checked", (got, [options]) => got === (options?.checked ?? true), () => "checked"),
    toBeFocused: readCheck("focused", (got) => got, () => "focused"),
    toBeEmpty: readCheck("empty", (got) => got, () => "empty"),
    toBeInViewport: readCheck("inView", (got) => got, () => "in the window"),
    toHaveText: readCheck("text", (got, [want, options]) => textMatches(want, got, false, options?.ignoreCase), ([want]) => show(want)),
    toContainText: readCheck("text", (got, [want, options]) => textMatches(want, got, true, options?.ignoreCase), ([want]) => `text with ${show(want)}`),
    toHaveValue: readCheck("value", (got, [want]) => (want instanceof RegExp ? want.test(got) : got === want), ([want]) => show(want)),
    toHaveValues: readCheck("values", (got, [want]) => got.length === want.length && want.every((one, at) => (one instanceof RegExp ? one.test(got[at]) : one === got[at])), ([want]) => show(want)),
    toHaveAttribute: readCheck("attribute", (got, [, want]) => (want === undefined ? got !== null : want instanceof RegExp ? got !== null && want.test(got) : got === want), ([name, want]) => `${name}${want === undefined ? "" : `=${show(want)}`}`),
    toHaveId: readCheck("attribute", (got, [want]) => (want instanceof RegExp ? want.test(got) : got === want), ([want]) => show(want)),
    toHaveClass: readCheck("attribute", (got, [want]) => textMatches(want, got ?? "", false), ([want]) => show(want)),
    toContainClass: readCheck("attribute", (got, [want]) => want.split(/\s+/).every((one) => (got ?? "").split(/\s+/).includes(one)), ([want]) => show(want)),
    toHaveCSS: readCheck("style", (got, [, want]) => (want instanceof RegExp ? want.test(got) : got === want), ([name, want]) => `${name}: ${show(want)}`),
    toHaveJSProperty: readCheck("property", (got, [, want]) => same(got, want), ([name, want]) => `${name} ${show(want)}`),
  };
  const argumentOf = { toHaveAttribute: ([name]) => name, toHaveCSS: ([name]) => name, toHaveJSProperty: ([name]) => name, toHaveId: () => "id", toHaveClass: () => "class", toContainClass: () => "class" };
  // With nothing on the page these are true, or false, without looking further.
  const whenMissing = { toBeHidden: true, toBeVisible: false, toBeAttached: false };
  const gotWords = { visible: (got) => (got ? "visible" : "there, but not visible"), attached: () => "on the page", enabled: (got) => (got ? "enabled" : "disabled"), editable: (got) => (got ? "editable" : "not editable"), checked: (got) => (got ? "checked" : "not checked"), focused: (got) => (got ? "focused" : "not focused"), empty: (got) => (got ? "empty" : "not empty"), inView: (got) => (got ? "in the window" : "outside the window") };

  const expectTimeout = () => running?.use.expectTimeout ?? given.use.expectTimeout ?? 5000;

  const locatorExpect = (locator, not, message) => {
    const page = locator._page;
    const made = {};
    const check = (name, args, options, attempt) =>
      call(`${message ? `${message}: ` : ""}expect(${locator})${not ? ".not" : ""}.${name}(${args.filter((one) => one !== undefined).map((one) => show(one)).join(", ")})`, async (entry) => {
        if (running) running.page = page;
        const seen = await until(deadlineOf(options?.timeout ?? expectTimeout()), () => attempt(entry));
        await snap(entry, page, seen?.frame, seen?.element);
      }, message ?? plainCheck(plainTarget(locator._steps), name, not, args), page);
    for (const [name, about] of Object.entries(elementChecks)) {
      made[name] = (...args) => {
        const options = args.findLast((one) => one && typeof one === "object" && !(one instanceof RegExp) && !Array.isArray(one));
        if ((name === "toHaveText" || name === "toContainText" || name === "toHaveClass") && Array.isArray(args[0])) return made._list(name, args[0], options);
        return check(name, args, options, async (entry) => {
          const found = await one(page, locator._steps);
          const wanted = `expected ${not ? "not " : ""}${about.words(args)}`;
          if (found.elements.length === 0) {
            const answer = name === "toBeVisible" && options?.visible === false ? true : name === "toBeAttached" && options?.attached === false ? true : whenMissing[name];
            if (answer !== undefined && answer !== not) return { done: true };
            return { done: false, why: `${wanted}, and nothing on the page matches`, more: () => inFrames(page, locator._steps) };
          }
          const got = await found.frame.ask("read", [found.elements[0], about.what, argumentOf[name]?.(args)]);
          if (given.record && about.what === "text" && typeof got === "string") {
            entry.text = clean(got).slice(0, 8000);
            if (name === "toContainText" && !not) entry.words = asName(args[0]);
          }
          if (about.judge(got, args) !== not) return { done: true, value: { frame: found.frame, element: got === false && about.what === "visible" ? undefined : found.elements[0] } };
          entry.about = { frame: found.frame, element: found.elements[0] };
          return { done: false, why: `${wanted}, and it is ${gotWords[about.what]?.(got) ?? show(typeof got === "string" ? shortened(clean(got)) : got)}` };
        });
      };
    }
    made.toHaveCount = (want, options) =>
      check("toHaveCount", [want], options, async () => {
        const { frame, elements } = await find(page, locator._steps);
        if ((elements.length === want) !== not) return { done: true };
        const described = elements.length === 0 ? [] : await describeAll(frame, elements.slice(0, 5));
        return { done: false, why: `expected ${not ? "not " : ""}${want}, and there ${elements.length === 1 ? "is 1" : `are ${elements.length}`}${described.map((one) => `\n      ${one}`).join("")}` };
      });
    made._list = (name, want, options) =>
      check(name, [want], options, async () => {
        const { frame, elements } = await find(page, locator._steps);
        const what = name === "toHaveClass" ? ["attribute", "class"] : ["text", null];
        const got = elements.length === 0 ? [] : await frame.ask("readAll", [await frame.list(elements), ...what]);
        let passes;
        if (name === "toContainText") {
          let at = 0;
          for (const text of got) if (at < want.length && textMatches(want[at], text, true, options?.ignoreCase)) at++;
          passes = at === want.length;
        } else passes = got.length === want.length && want.every((one, at) => textMatches(one, got[at] ?? "", false, options?.ignoreCase));
        return passes !== not ? { done: true } : { done: false, why: `expected ${not ? "not " : ""}${show(want)}, and it is ${show(got.map((one) => clean(one ?? "")))}` };
      });
    return made;
  };

  const pageExpect = (page, not, message) => {
    const check = (name, want, options, read, judge) =>
      call(`${message ? `${message}: ` : ""}expect(page)${not ? ".not" : ""}.${name}(${show(want)})`, async (entry) => {
        await until(deadlineOf(options?.timeout ?? expectTimeout()), async () => {
          const got = await read();
          return judge(got) !== not ? { done: true } : { done: false, why: `expected ${not ? "not " : ""}${show(want)}, and it is ${show(got)}` };
        });
        await snap(entry, page);
      }, message ?? plainCheck(name === "toHaveURL" ? "the address" : "the page's title", name, not, [want]), page);
    return {
      toHaveURL: (want, options) => check("toHaveURL", want, options, async () => page.url(), (got) => urlMatches(want, got, page._context._options.baseURL)),
      toHaveTitle: (want, options) => check("toHaveTitle", want, options, () => page._evaluate("document.title"), (got) => textMatches(want, got, false)),
    };
  };

  const valueExpect = (got, not, message) => {
    const made = {};
    for (const [name, judge] of Object.entries(valueChecks)) {
      made[name] = (...args) => {
        if (got?.then && name !== "toThrow") throw new TestError(`expect got a promise: write "await" before what it is given`, whereNow());
        const said = `${message ? `${message}: ` : ""}expect(${show(got)})${not ? ".not" : ""}.${name}(${args.map((one) => show(one)).join(", ")})`;
        const plain = message ?? plainCheck(typeof got === "function" ? "what it runs" : show(got), name, not, args);
        if (Boolean(judge(got, ...args)) !== not) return noted(plain, said, whereNow());
        noted(plain, said, whereNow(), said);
        throw new TestError(said, whereNow());
      };
    }
    if (typeof got === "function") {
      made.toPass = (options = {}) => call("expect(…).toPass()", (entry) => until(deadlineOf(options.timeout), async () => {
        try {
          await within(entry, got);
          return { done: true };
        } catch (error) {
          return { done: false, why: error.message };
        }
      }), message ?? "Tries until it works");
    }
    const settled = (kind) => Object.fromEntries(Object.keys(valueChecks).map((name) => [name, (...args) => call(`expect(…).${kind}.${name}`, async () => {
      const [value, failed] = await Promise.resolve(got).then((one) => [one, false], (error) => [error, true]);
      if (failed !== (kind === "rejects")) throw new Error(failed ? `it failed: ${show(value)}` : "it did not fail");
      valueExpect(name === "toThrow" ? () => { throw value; } : value, not, message)[name](...args);
    })]));
    made.resolves = settled("resolves");
    made.rejects = settled("rejects");
    return made;
  };

  const guarded = (checks, about) =>
    new Proxy(checks, {
      get(target, name) {
        if (typeof name !== "string" || name in target || name === "then") return target[name];
        throw new TestError(`expect(${about}).${name} is not in Publr's test runner. It has: ${Object.keys(target).filter((one) => !one.startsWith("_")).join(", ")}`, whereNow());
      },
    });

  const expect = (got, message) => {
    const [make, about] = got instanceof Locator ? [locatorExpect, "locator"] : got instanceof Page ? [pageExpect, "page"] : [valueExpect, "value"];
    const checks = make(got, false, message);
    checks.not = guarded(make(got, true, message), about);
    return guarded(checks, about);
  };
  expect.poll = (read, options = {}) => {
    const build = (not) => Object.fromEntries(Object.keys(valueChecks).map((name) => [name, (...args) => call(`expect.poll(…)${not ? ".not" : ""}.${name}(${args.map((one) => show(one)).join(", ")})`, () => until(deadlineOf(options.timeout ?? expectTimeout()), async () => {
      const got = await read();
      return Boolean(valueChecks[name](got, ...args)) !== not ? { done: true } : { done: false, why: `${options.message ? `${options.message}: ` : ""}it is ${show(got)}` };
    }))]));
    return { ...build(false), not: build(true) };
  };
  const asymmetric = (asymmetricMatch, said) => ({ asymmetricMatch, toString: () => said });
  Object.assign(expect, {
    any: (type) => asymmetric((got) => got instanceof type || typeof got === type.name.toLowerCase(), `any ${type.name}`),
    anything: () => asymmetric((got) => got !== null && got !== undefined, "anything"),
    stringContaining: (part) => asymmetric((got) => typeof got === "string" && got.includes(part), `text with ${part}`),
    stringMatching: (pattern) => asymmetric((got) => new RegExp(pattern).test(got), `text like ${pattern}`),
    objectContaining: (want) => asymmetric((got) => same(got, want, true), `an object with ${show(want)}`),
    arrayContaining: (want) => asymmetric((got) => want.every((one) => got.some((have) => same(have, one))), `a list with ${show(want)}`),
  });

  // ---- tests ----
  const groupOf = (parent, title, mode) => ({ parent, title, mode: mode ?? parent?.mode, beforeEach: [], afterEach: [], beforeAll: [], afterAll: [], use: {}, timeout: null, started: false });
  let group = groupOf(null, "");
  const all = [];

  const declare = (mode) => (title, details, run) => {
    const body = run ?? details;
    if (running) throw new TestError("a test cannot be declared inside another", whereNow());
    if (typeof body !== "function") throw new TestError(`test(${show(title)}) has nothing to run`, whereNow());
    all.push({ title, body, group, mode: mode ?? group.mode, where: whereNow() });
  };
  const describeIn = (mode) => (title, run) => {
    const outer = group;
    group = groupOf(outer, typeof title === "string" ? title : "", mode);
    try {
      (typeof title === "function" ? title : run)();
    } finally {
      group = outer;
    }
  };
  class Skipped extends Error {}

  const test = declare();
  Object.assign(test, {
    only: declare("only"),
    skip: (first, second, third) => {
      if (typeof second === "function" || typeof third === "function") return declare("skip")(first, second, third);
      if (first === false) return;
      if (running) throw new Skipped(typeof first === "string" ? first : (second ?? ""));
      group.mode = "skip";
    },
    fixme: (first, second, third) => test.skip(first, second, third),
    describe: Object.assign(describeIn(), { only: describeIn("only"), skip: describeIn("skip"), configure: () => {}, serial: describeIn() }),
    beforeEach: (first, second) => void group.beforeEach.push(second ?? first),
    afterEach: (first, second) => void group.afterEach.push(second ?? first),
    beforeAll: (first, second) => void group.beforeAll.push(second ?? first),
    afterAll: (first, second) => void group.afterAll.push(second ?? first),
    use: (options) => void Object.assign(group.use, options),
    setTimeout: (ms) => {
      if (running) running.deadline = ms === 0 ? Infinity : running.started + ms;
      else group.timeout = ms;
    },
    slow: () => {
      if (running) running.deadline = running.started + (running.deadline - running.started) * 3;
    },
    step: async (title, run) => {
      const where = whereNow();
      const started = now();
      const entry = { said: title, plain: title, where, named: true };
      if (running) keep(running, entry);
      try {
        return await within(entry, run);
      } catch (error) {
        if (error instanceof Error && !(error instanceof Skipped) && !error.step) error.step = title;
        if (error instanceof Error && !error.where) error.where = where;
        if (!(error instanceof Skipped)) entry.why = error?.message ?? show(error);
        throw error;
      } finally {
        entry.ms = now() - started;
        delete entry.tries;
      }
    },
    info: () => ({ title: running?.title, project: { name: "publr" } }),
    expect,
  });
  teach(Locator, "locator");
  teach(Page, "page");
  teach(FrameLocator, "frameLocator");
  teach(BrowserContext, "context");

  const line = (of) => {
    const groups = [];
    for (let at = of.group; at; at = at.parent) if (at.title) groups.unshift(at.title);
    return [...groups, of.title].join(" › ");
  };
  const lineage = (of) => {
    const groups = [];
    for (let at = of.group; at; at = at.parent) groups.unshift(at);
    return groups;
  };

  const errorWords = (error) => {
    let place = error.where ?? null;
    if (!place) {
      for (const one of (error.stack ?? "").split("\n")) {
        const found = /\(?([^\s()]+):(\d+):(\d+)\)?\s*$/.exec(one);
        if (found && !found[1].startsWith("publr:")) {
          place = { file: found[1], line: Number(found[2]) };
          break;
        }
      }
    }
    return { message: `${error.step ? `${error.step}: ` : ""}${error instanceof TestError || error.name === "Error" ? error.message : `${error.name ?? "Error"}: ${error.message ?? show(error)}`}`, ...(place ?? {}) };
  };

  const withDeadline = (work) =>
    new Promise((resolve, reject) => {
      const test = running;
      const watch = () => {
        if (test.deadline === Infinity) return;
        const left = test.deadline - now();
        // Calls end at the deadline themselves and say why; this is for what is not one.
        if (left <= -500) reject(new TestError(`it took longer than ${test.deadline - test.started} ms`));
        else timer = setTimeout(watch, Math.max(50, left + 500));
      };
      let timer = setTimeout(watch, 500);
      work.then(resolve, reject).finally(() => clearTimeout(timer));
    });

  // ---- the copy's own helpers, `publr` beside `page` (`server/test_copy_helpers.zig`) ----
  const askSite = (asked) => {
    const said = JSON.parse(host("site", JSON.stringify(asked)));
    if (said && said.refused) throw new TestError(said.refused);
    return said;
  };
  // The admin of a site at `site`: `admin.` in front, `admin.localhost` for a bare 127.0.0.1.
  const adminOf = (site) => String(site).replace(/\/$/, "").replace(/^(\w+:\/\/)(127\.0\.0\.1(?=[:/]|$)|localhost(?=[:/]|$))?/, (_, scheme, loopback) => scheme + (loopback ? "admin.localhost" : "admin."));
  const matches = (want, got) => want === undefined || (want instanceof RegExp ? want.test(got) : String(got).includes(String(want)));
  const messagesOf = (channel, noun) => {
    const list = (to) => askSite({ do: "messages", channel, to: to ?? "" }).map((one) => ({ ...one.message, id: one.id, at: new Date(one.message.at_ms) }));
    const fits = (one, want) => matches(want.subject, one.subject) && matches(want.text, one.text) && (want.to === undefined || one.to.toLowerCase() === String(want.to).toLowerCase());
    return {
      all: (want = {}) => call(`publr.${noun}s.all()`, async () => list(want.to).filter((one) => fits(one, want)), `Reads the ${noun}s the site kept`),
      waitFor: (want = {}, options = {}) =>
        call(`publr.${noun}s.waitFor(${show(want)})`, async () => {
          const deadline = deadlineOf(options.timeout, 10000);
          let seen = [];
          while (true) {
            seen = list(want.to);
            const found = seen.filter((one) => fits(one, want)).at(-1);
            if (found) return found;
            if (now() >= deadline) break;
            await sleep(200);
          }
          const kept = seen.length === 0 ? `no ${noun} was kept${want.to ? ` for ${want.to}` : ""}` : `kept: ${seen.slice(-5).map((one) => `"${one.subject}" to ${one.to}`).join(", ")}`;
          throw new TestError(`no ${noun}${want.to ? ` to ${want.to}` : ""}${want.subject ? ` with the subject ${show(want.subject)}` : ""} came; ${kept}`);
        }, `Waits for the ${noun}${want.to ? ` to ${want.to}` : ""}`),
    };
  };
  const msOf = (span) => typeof span === "number" ? span : ((span.days ?? 0) * 86400000 + (span.hours ?? 0) * 3600000 + (span.minutes ?? 0) * 60000 + (span.seconds ?? 0) * 1000 + (span.ms ?? 0));
  const helpers = {
    emails: messagesOf("email", "email"),
    messages: messagesOf("", "message"),
    clock: {
      now: () => call("publr.clock.now()", async () => new Date(askSite({ do: "clock", ahead_ms: 0 }).now_ms), "Reads the site's time"),
      set: (at) => call(`publr.clock.set(${show(at)})`, async () => new Date(askSite({ do: "clock", at_ms: new Date(at).getTime() }).now_ms), `Sets the site's time to ${show(at)}`),
      move: (span) => call(`publr.clock.move(${show(span)})`, async () => new Date(askSite({ do: "clock", ahead_ms: msOf(span) }).now_ms), `Moves the site's time on by ${show(span)}`),
      reset: () => call("publr.clock.reset()", async () => new Date(askSite({ do: "clock", reset: true }).now_ms), "Puts the site's time back on the wall clock"),
    },
    jobs: {
      finish: (options = {}) =>
        call("publr.jobs.finish()", async () => {
          const deadline = deadlineOf(options.timeout, 20000);
          const before = new Set(askSite({ do: "jobs" }).failed.map((one) => `${one.job}: ${one.problem}`));
          let state;
          while (true) {
            state = askSite({ do: "jobs" });
            if (state.waiting === 0 && state.running === 0) break;
            if (now() >= deadline) throw new TestError(`work was still waiting: ${state.waiting} jobs due, ${state.running} runs going`);
            await sleep(200);
          }
          return { failed: state.failed.filter((one) => !before.has(`${one.job}: ${one.problem}`)) };
        }, "Waits for the work that is due to run"),
    },
    signIn: (page, who) =>
      call(`publr.signIn(page, ${show(who)})`, async () => {
        const asked = typeof who === "string" ? { role: who } : { role: who?.role ?? "", type: who?.type ?? "", email: who?.email ?? "" };
        const said = askSite({ do: "sign_in", ...asked });
        const site = page._context._options.baseURL;
        const urls = [site, adminOf(site)];
        await page._context.addCookies(urls.flatMap((url) => said.cookies.map((cookie) => ({ ...cookie, url }))));
        return { email: said.email };
      }, `Signs in as ${typeof who === "string" ? `a new ${who}` : show(who)}`),
  };

  let recorded = 0;
  const runOne = async (browser, one) => {
    const groups = lineage(one);
    const use = Object.assign({}, given.use, ...groups.map((at) => at.use));
    const timeout = groups.reduce((last, at) => at.timeout ?? last, given.timeout);
    const started = now();
    running = { title: one.title, started, deadline: timeout === 0 ? Infinity : started + timeout, calls: new Set(), steps: [], failures: [], use, visited: new Set(), reached: new Set() };
    const state = running;
    let context = null;
    let page = null;
    let failed = null;
    let skipped = null;
    const fixtures = {
      browser,
      request: null,
      baseURL: use.baseURL,
      publr: helpers,
    };
    const give = async () => {
      context = await browser._newContext(use);
      page = await context.newPage();
      Object.assign(fixtures, { context, page, request: page });
    };
    try {
      await withDeadline((async () => {
        await give();
        for (const at of groups) {
          if (at.started) continue;
          at.started = true;
          for (const run of at.beforeAll) await run(fixtures);
        }
        for (const at of groups) for (const run of at.beforeEach) await run(fixtures);
        await one.body(fixtures);
        for (const call of state.calls) if (!call.awaited) throw new TestError(`${call.said} was not waited for: write "await" before it`, call.where);
        if (state.failures.length > 0) throw state.failures[0];
      })());
    } catch (error) {
      if (error instanceof Skipped) skipped = error.message;
      else failed = error instanceof Error ? error : new TestError(show(error));
    }
    if (given.record) {
      state.deadline = now() + 10000;
      const before = given.before.find((past) => past.file === one.where?.file && past.title === line(one));
      await Promise.race([lookAgain(state.steps, before?.steps), sleep(8000)]).catch(() => {});
    }
    let picture = null;
    // The page the test was last busy with, whoever's it is.
    const last = state.page && !state.page._closed ? state.page : context?.pages().at(-1);
    if (failed) {
      state.deadline = now() + 5000;
      if (last) {
        picture = `${line(one).replace(/[^\p{L}\p{N}]+/gu, "-").slice(0, 80)}.png`;
        await Promise.race([last._capture(host("results", picture)), sleep(5000).then(() => (picture = null))]).catch(() => (picture = null));
      }
    }
    state.deadline = now() + 10000;
    for (const at of [...groups].reverse()) {
      for (const run of at.afterEach) {
        try {
          await withDeadline((async () => run(fixtures))());
        } catch (error) {
          failed ??= error;
        }
      }
    }
    for (const each of [...browser._contexts.values()]) await each._close();
    running = null;
    const report = { title: line(one), file: one.where?.file, line: one.where?.line, status: skipped !== null ? "skipped" : failed ? "failed" : "passed", ms: now() - started };
    // The addresses its pages went to, the site's own: kept in `last.json`, where the update
    // check finds the pages drawn per visitor that no link reaches.
    report.visited = [...state.visited].filter((url) => url.startsWith(String(use.baseURL ?? "").replace(/\/$/, ""))).slice(0, 50);
    report.reached = [...state.reached].slice(0, 500);
    if (failed) {
      Object.assign(report, { error: errorWords(failed), picture });
      report.at = last?._main.url ?? null;
      report.errors = last?._errors.slice(0, 5) ?? [];
    }
    if (given.record) {
      const number = ++recorded;
      let at = 0;
      const pieces = {};
      const write = (entry) => {
        at++;
        if (entry.picture) {
          entry.file = `${number}-${at}.jpg`;
          host("write", JSON.stringify({ path: host("report-file", entry.file), base64: entry.picture }));
          entry.picture = null;
          pieces[entry.file] = entry.pieces;
        }
        entry.steps?.forEach(write);
      };
      state.steps.forEach(write);
      report.steps = state.steps.map(stepOf);
      // Apart from the steps, by picture: only the report's page reads them.
      report.pieces = pieces;
    }
    return report;
  };

  globalThis.__publr = {
    receive,
    // What the comparison of two sites (`compare.js`) is built on.
    inside: { Browser, send, host, now, sleep, given, pixelsSource: given.compare ? host("pixels-source", "") : "" },
    // When the next timer is due, in ms from now; -1 for none.
    due: () => {
      let next = Infinity;
      for (const timer of timers.values()) next = Math.min(next, timer.at);
      return next === Infinity ? -1 : Math.max(0, next - now());
    },
    tick: () => {
      const time = now();
      for (const [id, timer] of [...timers].sort((a, b) => a[1].at - b[1].at)) {
        if (timer.at > time || !timers.delete(id)) continue;
        timer.run();
      }
    },
    // The tests the files declared, run one after another.
    run: async () => {
      const browser = new Browser();
      await browser._start();
      const only = all.some((one) => one.mode === "only");
      const chosen = all.filter((one) => (!only || one.mode === "only") && (!given.grep || new RegExp(given.grep, "i").test(line(one))));
      for (let turn = 0; turn < given.repeat; turn++) {
        for (const one of chosen) {
          if (one.mode === "skip") {
            host("report", JSON.stringify({ title: line(one), file: one.where?.file, line: one.where?.line, status: "skipped", ms: 0 }));
            continue;
          }
          host("report", JSON.stringify(await runOne(browser, one)));
        }
        for (const at of new Set(chosen.flatMap(lineage))) {
          for (const run of at.afterAll) await run({ browser, baseURL: given.use.baseURL });
          at.started = false;
        }
      }
      return chosen.length;
    },
    test,
    expect,
  };
})();
