// Two running sites compared page by page (`publr site compare`): the same site on two
// releases, or before and after a change. Nothing to write: the pages are those its own links
// lead to. Runs on `runtime.js`.
(() => {
  const { Browser, send, host, now, sleep, given, pixelsSource } = globalThis.__publr.inside;
  const WIDTH = 1280;
  // A phone, as a page is drawn for one.
  const PHONE = { width: 375, height: 812 };
  const TALLEST = 12000;
  // Of pages that are many of one kind (`/products/…`), this many are looked at.
  const ALIKE = 3;

  const pathOf = (url) => /^[a-z]+:\/\/[^/]+(\/[^?#]*)?/i.exec(url)?.[1] ?? "/";
  // A start path as it was given, its query kept: a page drawn per visitor is often told what
  // to draw by it (`/checkout/thanks?order=5`).
  const startOf = (path) => (/^[a-z]+:\/\//i.test(path) ? path.replace(/^[a-z]+:\/\/[^/]+/i, "") || "/" : path);
  const originOf = (url) => /^[a-z]+:\/\/[^/]+/i.exec(url)?.[0] ?? "";
  const within = (promise, ms) => Promise.race([promise, sleep(ms).then(() => null)]);
  const quiet = `*, *::before, *::after { animation: none !important; transition: none !important; caret-color: transparent !important; scroll-behavior: auto !important; }`;

  // One page as a visitor sees it, all of it, when it has come to rest.
  const lookAt = async (context, site, path, width) => {
    const page = await context.newPage();
    const started = now();
    try {
      let answer = null;
      try {
        answer = await page.goto(site + path, { timeout: 20000 });
      } catch (error) {
        return { failed: error.message.replace(/^page\.goto\([^)]*\): /, "") };
      }
      await page.evaluate((css) => void document.documentElement.append(Object.assign(document.createElement("style"), { textContent: css })), quiet);
      // Pictures that load when they come near are brought near once.
      await page.evaluate(async () => {
        for (let at = 0; at < Math.min(document.documentElement.scrollHeight, 12000); at += innerHeight) {
          scrollTo(0, at);
          await new Promise((done) => setTimeout(done, 30));
        }
        scrollTo(0, 0);
        await Promise.race([Promise.all([...document.images].map((one) => one.decode().catch(() => {}))), new Promise((done) => setTimeout(done, 3000))]);
        await document.fonts.ready;
      });
      let look = await page._main.ask("pieces", [true]);
      for (let turn = 0; turn < 12; turn++) {
        await sleep(200);
        const next = await page._main.ask("pieces", [true]);
        const same = JSON.stringify(next) === JSON.stringify(look);
        look = next;
        if (same) break;
      }
      const links = await page.evaluate(() => [...document.links].map((one) => one.href));
      const height = Math.min(TALLEST, await page.evaluate(() => Math.max(innerHeight, document.documentElement.scrollHeight)));
      const { data } = await send("Page.captureScreenshot", { format: "png", captureBeyondViewport: true, clip: { x: 0, y: 0, width, height, scale: 1 } }, page._session);
      return { png: data, look, links, status: answer?.status() ?? 0, path: pathOf(page.url()), errors: [...page._errors], ms: now() - started };
    } finally {
      await within(page.close(), 3000);
    }
  };

  const wordsOf = {
    "section gone": (name) => `“${name}” is gone`, gone: (name) => `“${name}” is gone`,
    "section new": (name) => `“${name}” is new`, new: (name) => `“${name}” is new`,
    look: (name) => (name ? `“${name}” looks different` : "Something looks different"), spot: () => "A part with no words looks different",
    reads: (name, next) => `“${name}” is now “${next}”`,
  };
  const short = (name) => (name.length > 60 ? `${name.slice(0, 59)}…` : name);
  const direction = ([x, y, count]) => `${count} ${count === 1 ? "thing" : "things"} moved ${[y ? `${Math.abs(y)} px ${y < 0 ? "up" : "down"}` : "", x ? `${Math.abs(x)} px to the ${x < 0 ? "left" : "right"}` : ""].filter(Boolean).join(" and ")}`;

  // `view`: the two sites as one kind of visitor sees them, its width and what it is called.
  const comparePage = async (tools, view, path, number) => {
    const { table } = tools;
    const { before, after, width } = view;
    const title = view.label ? `${path} · ${view.label}` : path;
    const started = now();
    const [a, b] = await Promise.all([lookAt(before.context, before.url, path, width), lookAt(after.context, after.url, path, width)]);
    const steps = [];
    const bad = (words, why) => steps.push({ words, why, status: "failed", ms: 0 });
    if (a.failed) {
      // Broken before too: nothing this change did.
      const step = { words: b.failed ? "Does not open on either" : "Opens now, and did not before", status: "passed", ms: 0 };
      return { report: { title, status: "passed", ms: now() - started, steps: [step] }, links: [] };
    }
    if (b.failed) bad("The page does not open", b.failed);
    else {
      if (a.status !== b.status) (b.status >= 400 ? bad(`Answers ${b.status}`, `It answered ${a.status} before.`) : steps.push({ words: `Answers ${b.status}, and answered ${a.status} before`, status: "changed", ms: 0 }));
      if (a.path !== b.path) bad(`Leads to ${b.path}`, `It led to ${a.path} before.`);
      const known = new Set(a.errors);
      for (const error of new Set(b.errors)) if (!known.has(error)) bad("The page has a new error of its own", error);
      const again = await lookAt(before.context, before.url, path, width);
      const told = again.failed ? null : await table.evaluate(`(${pixelsSource})(${JSON.stringify({ a, again, b, width })})`);
      if (told) {
        const files = { before: `${number}-before.jpg`, after: `${number}-after.jpg` };
        for (const side of ["before", "after"]) host("write", JSON.stringify({ path: host("report-file", files[side]), base64: told[side] }));
        const tall = view.height;
        const size = { width, height: tall };
        const [tallBefore, tallAfter] = told.heights;
        // The part of a whole page that shows a place in it.
        const shiftOf = (box, height) => (box ? Math.max(0, Math.min(height - tall, Math.round(box.y - Math.max(60, (tall - box.height) / 2)))) : 0);
        const shown = (one, words, status) => {
          const from = shiftOf(one.before ?? one.after, tallBefore);
          const to = shiftOf(one.after ?? one.before, tallAfter);
          const moveBox = (box, by) => (box ? { ...box, y: box.y - by } : undefined);
          return { words, status, ms: 0, kind: one.kind, size, url: after.url + path, picture: files.after, shift: to, box: moveBox(one.after, to), earlier: { size, picture: files.before, shift: from, box: moveBox(one.before, from) } };
        };
        // A page that is not there any more is not read on.
        if (b.status >= 400 && a.status < 400) told.said = [];
        for (const one of told.said) steps.push(shown(one, wordsOf[one.kind](short(one.name), short(one.now ?? "")), "changed"));
        if (told.more) steps.push(shown({}, `And ${told.more} more`, "changed"));
        for (const one of told.moved.slice(0, 2)) steps.push(shown({ kind: "moved" }, direction(one), "passed"));
        if (steps.length === 0) steps.push(shown({ kind: "same" }, "Looks the same", "passed"));
        else for (const one of steps) if (!one.picture) Object.assign(one, { size, url: after.url + path, picture: files.after, shift: 0, earlier: { size, picture: files.before, shift: 0 } });
      }
    }
    const status = steps.some((one) => one.status === "failed") ? "failed" : steps.some((one) => one.status === "changed") ? "changed" : "passed";
    return { report: { title, status, ms: now() - started, steps, code: b.status }, links: a.links ?? [] };
  };

  // The admin of a site at `site`: `admin.` in front, `admin.localhost` for a bare 127.0.0.1.
  const adminOf = (site) => site.replace(/^(\w+:\/\/)(127\.0\.0\.1(?=[:/]|$)|localhost(?=[:/]|$))?/, (_, scheme, loopback) => scheme + (loopback ? "admin.localhost" : "admin."));

  globalThis.__publr.compare = async () => {
    const browser = new Browser();
    await browser._start();
    // Both sites as one kind of visitor: a width, and the cookies of a person signed in.
    const viewOf = async (label, size, visitor) => {
      const use = { viewport: size, reducedMotion: "reduce", ...(size.width < 600 ? { isMobile: true } : {}) };
      const side = async (url) => {
        const context = await browser._newContext(use);
        const origin = originOf(url);
        if (visitor) await context.addCookies([origin, adminOf(origin)].flatMap((at) => visitor.cookies.map((cookie) => ({ ...cookie, url: at }))));
        return { url: origin, context };
      };
      return { label, width: size.width, height: size.height, before: await side(given.compare.before), after: await side(given.compare.after) };
    };
    const desk = await browser._newContext({});
    const tools = { table: await desk.newPage() };
    let [number, left] = [0, 0];
    // Every page `view` reaches from `start`, its links followed, at most `most` of them.
    const crawl = async (view, start, most) => {
      const waiting = [...start];
      const seen = new Set(start);
      const kinds = new Map();
      const looked = [];
      let count = 0;
      while (waiting.length > 0) {
        const path = waiting.shift();
        const asked = start.includes(path);
        const kind = path.replace(/[?#].*$/, "").replace(/[^/]+\/?$/, "");
        const many = (kinds.get(kind) ?? 0) >= ALIKE && kind.length > 1;
        if (!asked && (many || count >= most)) {
          left++;
          continue;
        }
        kinds.set(kind, (kinds.get(kind) ?? 0) + 1);
        count++;
        const { report, links } = await comparePage(tools, view, path, ++number);
        host("report", JSON.stringify(report));
        looked.push(path);
        for (const link of links) {
          const to = pathOf(link);
          // Never a way out: a person signed in for the comparison stays signed in.
          const ours = originOf(link) === view.before.url && !/^\/(admin|api|media|auth)(\/|$)|^\/_|\.(?!html?$)[a-z0-9]{2,5}$/i.test(to) && !/log-?out|sign-?out|wyloguj/i.test(to);
          if (ours && !seen.has(to)) {
            seen.add(to);
            waiting.push(to);
          }
        }
      }
      return looked;
    };
    const start = [...new Set([pathOf(given.compare.before), ...given.compare.paths.map(startOf)])];
    const desktop = await viewOf("", { width: WIDTH, height: 720 }, null);
    const looked = await crawl(desktop, start, given.compare.pages);
    // The same pages on a phone: what a narrow screen breaks, no page of its own.
    const phone = await viewOf("phone", PHONE, null);
    for (const path of looked) {
      const { report } = await comparePage(tools, phone, path, ++number);
      host("report", JSON.stringify(report));
    }
    // Each kind of account signed in: what only it is shown, the pages only it reaches too.
    for (const visitor of given.compare.visitors ?? []) {
      const view = await viewOf(`signed in as ${visitor.name}`, { width: WIDTH, height: 720 }, visitor);
      await crawl(view, start, Math.max(ALIKE, Math.ceil(given.compare.pages / 2)));
    }
    for (const context of [...browser._contexts.values()]) await context._close();
    host("left", String(left));
  };
})();
