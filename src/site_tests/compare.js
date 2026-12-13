// Two running sites compared page by page (`publr site compare`): the same site on two
// releases, or before and after a change. Nothing to write: the pages are those its own links
// lead to. Runs on `runtime.js`.
(() => {
  const { Browser, send, host, now, sleep, given, pixelsSource } = globalThis.__publr.inside;
  const WIDTH = 1280;
  const TALLEST = 12000;
  // Of pages that are many of one kind (`/products/…`), this many are looked at.
  const ALIKE = 3;

  const pathOf = (url) => /^[a-z]+:\/\/[^/]+(\/[^?#]*)?/i.exec(url)?.[1] ?? "/";
  const originOf = (url) => /^[a-z]+:\/\/[^/]+/i.exec(url)?.[0] ?? "";
  const within = (promise, ms) => Promise.race([promise, sleep(ms).then(() => null)]);
  const quiet = `*, *::before, *::after { animation: none !important; transition: none !important; caret-color: transparent !important; scroll-behavior: auto !important; }`;

  // One page as a visitor sees it, all of it, when it has come to rest.
  const lookAt = async (context, site, path) => {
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
      const { data } = await send("Page.captureScreenshot", { format: "png", captureBeyondViewport: true, clip: { x: 0, y: 0, width: WIDTH, height, scale: 1 } }, page._session);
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

  const comparePage = async (tools, path, number) => {
    const { before, after, table } = tools;
    const started = now();
    const [a, b] = await Promise.all([lookAt(before.context, before.url, path), lookAt(after.context, after.url, path)]);
    const steps = [];
    const bad = (words, why) => steps.push({ words, why, status: "failed", ms: 0 });
    if (a.failed) {
      // Broken before too: nothing this change did.
      const step = { words: b.failed ? "Does not open on either" : "Opens now, and did not before", status: "passed", ms: 0 };
      return { report: { title: path, status: "passed", ms: now() - started, steps: [step] }, links: [] };
    }
    if (b.failed) bad("The page does not open", b.failed);
    else {
      if (a.status !== b.status) (b.status >= 400 ? bad(`Answers ${b.status}`, `It answered ${a.status} before.`) : steps.push({ words: `Answers ${b.status}, and answered ${a.status} before`, status: "changed", ms: 0 }));
      if (a.path !== b.path) bad(`Leads to ${b.path}`, `It led to ${a.path} before.`);
      const known = new Set(a.errors);
      for (const error of new Set(b.errors)) if (!known.has(error)) bad("The page has a new error of its own", error);
      const again = await lookAt(before.context, before.url, path);
      const told = again.failed ? null : await table.evaluate(`(${pixelsSource})(${JSON.stringify({ a, again, b, width: WIDTH })})`);
      if (told) {
        const files = { before: `${number}-before.jpg`, after: `${number}-after.jpg` };
        for (const side of ["before", "after"]) host("write", JSON.stringify({ path: host("report-file", files[side]), base64: told[side] }));
        const size = { width: WIDTH, height: 720 };
        const [tallBefore, tallAfter] = told.heights;
        // The part of a whole page that shows a place in it.
        const shiftOf = (box, height) => (box ? Math.max(0, Math.min(height - 720, Math.round(box.y - Math.max(60, (720 - box.height) / 2)))) : 0);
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
    return { report: { title: path, status, ms: now() - started, steps, code: b.status }, links: a.links ?? [] };
  };

  globalThis.__publr.compare = async () => {
    const browser = new Browser();
    await browser._start();
    const use = { viewport: { width: WIDTH, height: 720 }, reducedMotion: "reduce" };
    const site = async (url) => ({ url: originOf(url), context: await browser._newContext(use) });
    const tools = { before: await site(given.compare.before), after: await site(given.compare.after) };
    const desk = await browser._newContext({});
    tools.table = await desk.newPage();
    const start = [...new Set([pathOf(given.compare.before), ...given.compare.paths])];
    const waiting = [...start];
    const seen = new Set(start);
    const kinds = new Map();
    let [number, left] = [0, 0];
    while (waiting.length > 0) {
      const path = waiting.shift();
      const asked = start.includes(path);
      const kind = path.replace(/[^/]+\/?$/, "");
      const many = (kinds.get(kind) ?? 0) >= ALIKE && kind.length > 1;
      if (!asked && (many || number >= given.compare.pages)) {
        left++;
        continue;
      }
      kinds.set(kind, (kinds.get(kind) ?? 0) + 1);
      const { report, links } = await comparePage(tools, path, ++number);
      host("report", JSON.stringify(report));
      for (const link of links) {
        const to = pathOf(link);
        const ours = originOf(link) === tools.before.url && !/^\/(admin|api|media)(\/|$)|^\/_|\.(?!html?$)[a-z0-9]{2,5}$/i.test(to);
        if (ours && !seen.has(to)) {
          seen.add(to);
          waiting.push(to);
        }
      }
    }
    for (const context of [...browser._contexts.values()]) await context._close();
    host("left", String(left));
  };
})();
