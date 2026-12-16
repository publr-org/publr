// The island loader, linked from the `<head>` of every page that has
// placeholders. It is the same bytes on every page of every site and changes
// rarely, so it is one cached file rather than a copy in every document; the
// page preloads its static fragments alongside it, so waiting for this script
// costs no round trip in the chain.
// A polyfill for the shape of the WICG "declarative partial updates"
// proposal, on today's platform:
//
//   <publr-island src="<mount>/_islands/<key>" [credentials] [prerendered] [defer]>children…</publr-island>
//
// fetches its `src` — a fragment of the form
//
//   <template patchfor="<key>">…</template>
//
// parses it with createContextualFragment (scripts inert, nothing loads until
// adopted) and *replaces the placeholder* with the fragment's nodes. Whatever
// the placeholder held — a fallback, or a prerender — goes; an island has no
// children. No wrapper survives: the island's root element stands where
// <publr-island> stood, carrying `data-island="<key>"`, `data-island-src` and
// `data-island-kind="static|dynamic"` as its identity (what a later patch
// would target).
//
// `credentials` is written for dynamic islands (rendered per request, they may
// read the session), which are fetched with `include`. A static island is
// fetched `same-origin`: moved to a cookieless host it sends no cookies, which
// is what lets it be shared and `Access-Control-Allow-Origin: *`, and served
// from this origin it sends them and the server ignores them.
//
// Not `omit`, though that is what it means here — because a page preloads its
// islands, and a preload can only declare `anonymous` (credentials mode
// `same-origin`) or `use-credentials` (`include`). There is no way to spell
// `omit` on a <link>, so a fetch that omits can never match a preload: the
// browser downloads the fragment twice and says so in the console.
//
// WHEN a placeholder is resolved is the page's business, not the loader's:
//
//   prerendered   the placeholder is already the real thing, built with what
//                 the build knew — so the fetch that personalises it waits
//                 for `load` and then for an idle moment.
//   defer         resolved once the page has loaded and the reader is within
//                 300px of it, and not at all for one who never scrolls that
//                 far.
//   neither       resolved now: the placeholder is a fallback, and the page
//                 is wrong until it is replaced.
//
// A tier that resolves several placeholders at once puts the *dynamic* ones
// in a single request. They are `no-store`, per visitor and shared with
// nobody, so N of them is N round trips bought for nothing. Static islands
// stay one request each on purpose: each is cacheable, CORS-open and shared
// between pages, and the page preloaded it from its `<head>` — batching would
// trade all of that for one saved connection.
(() => {
  // A hard refresh bypasses the HTTP cache only for requests made while the
  // reload is in flight. A nested island is fetched later — after its parent's
  // fragment arrives — so its cached copy would survive one. The loader detects
  // the hard reload on the document itself: a reload always revalidates the
  // page, and only a hard one gets the full body back instead of a 304. On that
  // view every island fetch revalidates too — with ETags, an unchanged fragment
  // is still a cheap 304.
  const nav = performance.getEntriesByType('navigation')[0];
  const reloaded = nav?.type === 'reload' && nav.responseStatus !== 304;
  const cache = reloaded ? 'no-cache' : 'default';

  const src_of = (element) => element.getAttribute('src');
  const key_of = (element) => {
    const src = src_of(element);
    return src.slice(src.lastIndexOf('/') + 1);
  };

  // Whatever the placeholder held — a fallback, or a prerender — is replaced
  // wholesale: an island has no children, only a placeholder.
  //
  // A fragment's own <script> runs on the way in: the nodes are cloned out of
  // a <template>, where the parser never prepared them, so inserting them into
  // the document is what starts them. That is how an interactive component
  // brings its client half with it instead of every page linking it.
  //
  // Nothing is announced. A client runtime observes the document for markup
  // that arrives — PublrJS wires an inserted subtree the same way it tears one
  // down when it is removed — so the loader inserts nodes and stops there,
  // which is all a polyfill for a platform feature should do.
  const patch = (element, content, template) => {
    if (!element.isConnected) return;
    // A dynamic island can be drawn again (`live`, a job's answer, a write, `refresh`): it
    // is replaced in one piece, so several top-level elements are held in one that adds no
    // box.
    const dynamic = element.hasAttribute('credentials');
    const live_island = element.hasAttribute('live');
    if ((dynamic || live_island) && content.children.length !== 1) {
      const holder = document.createElement('div');
      holder.style.display = 'contents';
      holder.append(...content.childNodes);
      content.append(holder);
    }
    const roots = Array.from(content.children);
    // An island drawn again keeps what the visitor did in it (`keep`).
    const before = drawn_again.has(element) ? element.firstElementChild : null;
    const view = before && roots.length === 1 ? view_of(before) : null;
    if (roots.length === 1) {
      const root = roots[0];
      root.dataset.island = key_of(element);
      root.dataset.islandSrc = src_of(element);
      root.dataset.islandKind = dynamic ? 'dynamic' : 'static';
      // What it read, for a write's changes (`Publr.call`) to find it.
      if (template?.hasAttribute('data-reads')) {
        root.dataset.islandReads = template.getAttribute('data-reads');
      }
      if (live_island) root.dataset.islandLive = '';
    }
    element.replaceWith(content);
    if (view) keep(before, roots[0], view);
    // Watched while `live`, or while a `call` in it waits for a job's answer; a static
    // `live` island, its built file.
    if (roots.length !== 1) return;
    if (dynamic && template && (live_island || template.hasAttribute('data-waiting'))) {
      live.watch(roots[0], template);
    } else if (!dynamic && live_island) {
      live.watch_built(roots[0]);
    }
    // Fetched before the page's calls on their way: their guesses go on it again.
    if (guesses.waiting()) guesses.arrived(roots[0]);
  };

  // An island drawn again: a placeholder takes its place, holding the island itself until
  // the new one arrives (fetched as the visitor through the usual checks), so the visitor
  // goes on typing, ticking and scrolling in it meanwhile. `fresh` asks past every cache.
  const drawn_again = new WeakSet();
  const redraw = (root, fresh) => {
    if (!root.isConnected || !root.dataset.islandSrc) return;
    live.forget(root);
    const placeholder = document.createElement('publr-island');
    placeholder.setAttribute('src', root.dataset.islandSrc);
    if (root.dataset.islandKind === 'dynamic') placeholder.setAttribute('credentials', '');
    if ('islandLive' in root.dataset) placeholder.setAttribute('live', '');
    if (fresh) placeholder.setAttribute('fresh', '');
    drawn_again.add(placeholder);
    // Moving a node out of the document drops its focus and scroll: both put back at once.
    const view = view_of(root);
    root.replaceWith(placeholder);
    placeholder.append(root);
    look(root, view);
  };

  // What the visitor did in an island stays when it is drawn again:
  //
  // - a field keeps what the visitor changed in it, unless the server changed that field
  //   too (its new value differs from the one the visitor started from): the server's
  //   wins then, so a quantity changed in another tab still shows;
  // - focus, the caret and the selection, open <details>, and scroll stay.
  //
  // Fields are matched by id, else by their form (its id, else its action and hidden
  // fields, which tell a cart's lines apart) and name; other elements by id, else by
  // where they sit in the island.
  const typing = (field) => field.localName === 'textarea' || (field.localName === 'input' &&
    !['checkbox', 'radio', 'hidden', 'file', 'submit', 'button', 'reset', 'image'].includes(field.type));
  const form_key = (field) => {
    const form = field.form;
    if (!form) return '';
    if (form.id) return `#${form.id}`;
    const hidden = Array.from(form.querySelectorAll('input[type=hidden]'), (h) => `${h.name}=${h.defaultValue}`);
    return `${form.getAttribute('action') ?? ''}?${hidden.join('&')}`;
  };
  // Each field (a radio group as one) under one key; a key met again is counted.
  const fields_of = (root) => {
    const fields = new Map();
    const seen = new Map();
    for (const field of root.querySelectorAll('input, textarea, select')) {
      if (field.type === 'hidden' || field.type === 'file') continue;
      let key = field.id ? `#${field.id}` : `${form_key(field)} ${field.name}`;
      if (!field.id && field.type === 'radio') {
        if (!fields.has(key)) fields.set(key, [field]);
        else fields.get(key).push(field);
        continue;
      }
      if (!field.id && field.type === 'checkbox') key += `=${field.value}`;
      const count = seen.get(key) ?? 0;
      seen.set(key, count + 1);
      fields.set(count ? `${key} ${count}` : key, field);
    }
    return fields;
  };
  const path_of = (root, node) => {
    const steps = [];
    for (let at = node; at !== root; at = at.parentElement) {
      steps.push(Array.prototype.indexOf.call(at.parentElement.children, at));
    }
    return steps.reverse().join('.');
  };
  const at_path = (root, path) => path === ''
    ? root
    : path.split('.').reduce((at, index) => at?.children[Number(index)], root);
  const place_of = (root, node) => node.id ? `#${node.id}` : path_of(root, node);
  const found = (root, place) => place.startsWith('#')
    ? root.querySelector(`[id="${CSS.escape(place.slice(1))}"]`) ?? (root.id === place.slice(1) ? root : null)
    : at_path(root, place);

  // What the page shows of an island beyond its markup: focus, selection, open details,
  // scroll. Read while it is in the document.
  const view_of = (root) => {
    const view = { focus: null, selection: null, open: [], scroll: [] };
    const active = document.activeElement;
    if (active && root.contains(active)) {
      const keyed = Array.from(fields_of(root)).find(([, field]) => field === active ||
        (Array.isArray(field) && field.includes(active)));
      view.focus = keyed ? { field: keyed[0], value: active.value } : { place: place_of(root, active) };
      try {
        if (typeof active.selectionStart === 'number') {
          view.selection = [active.selectionStart, active.selectionEnd, active.selectionDirection];
        }
      } catch { /* a field with no caret */ }
    }
    for (const node of [root, ...root.querySelectorAll('*')]) {
      if (node.localName === 'details') view.open.push([place_of(root, node), node.open]);
      if (node.scrollTop || node.scrollLeft) {
        view.scroll.push([place_of(root, node), node.scrollTop, node.scrollLeft]);
      }
    }
    return view;
  };
  const look = (root, view) => {
    for (const [place, open] of view.open) {
      const node = found(root, place);
      if (node?.localName === 'details') node.open = open;
    }
    for (const [place, top, left] of view.scroll) {
      const node = found(root, place);
      if (node) {
        node.scrollTop = top;
        node.scrollLeft = left;
      }
    }
    if (!view.focus) return;
    let target = null;
    if (view.focus.field) {
      const field = fields_of(root).get(view.focus.field);
      target = Array.isArray(field)
        ? field.find((radio) => radio.value === view.focus.value) ?? field[0]
        : field;
    } else {
      target = found(root, view.focus.place);
    }
    if (!target) return;
    target.focus({ preventScroll: true });
    if (view.selection && typeof target.selectionStart === 'number') {
      try {
        target.setSelectionRange(...view.selection);
      } catch { /* a field with no caret */ }
    }
  };

  const chosen_of = (select) => Array.from(select.options)
    .filter((option) => option.selected).map((option) => option.value).join('\n');
  const default_of = (select) => {
    const marked = Array.from(select.options).filter((option) => option.defaultSelected);
    if (marked.length || select.multiple) return marked.map((option) => option.value).join('\n');
    return select.options[0]?.value ?? '';
  };
  const choose = (select, values) => {
    const wanted = values.split('\n');
    for (const option of select.options) option.selected = wanted.includes(option.value);
  };

  // `before` is the island as the visitor left it, `after` the one drawn now, in its place.
  const keep = (before, after, view) => {
    const now = fields_of(after);
    for (const [key, old] of fields_of(before)) {
      const next = now.get(key);
      if (!next) continue;
      if (Array.isArray(old)) {
        if (!Array.isArray(next)) continue;
        const picked = old.find((radio) => radio.checked)?.value;
        const started = old.find((radio) => radio.defaultChecked)?.value;
        const drawn = next.find((radio) => radio.defaultChecked)?.value;
        const target = next.find((radio) => radio.value === picked);
        if (picked !== started && drawn === started && target) target.checked = true;
      } else if (old.localName === 'select' && next.localName === 'select') {
        const picked = chosen_of(old);
        const started = default_of(old);
        if (picked !== started && default_of(next) === started) choose(next, picked);
      } else if (old.type === 'checkbox' && next.type === 'checkbox') {
        if (old.checked !== old.defaultChecked && next.defaultChecked === old.defaultChecked) {
          next.checked = old.checked;
        }
      } else if (typing(old) && typing(next)) {
        if (old.value !== old.defaultValue && next.defaultValue === old.defaultValue) {
          next.value = old.value;
        }
      }
    }
    look(after, view);
  };

  // One WebSocket per page, `<mount>/_live`, open only while an island is watched: the
  // page says what each watched island read and as of which change, and the server says
  // the moment one of those changed. Nothing is asked on a timer. A connection that drops
  // is opened again, and every watch said again: what changed meanwhile is told at once.
  const live = (() => {
    const watches = new Map();
    let socket = null;
    let retry_ms = 1000;
    let next_id = 0;
    const say = (text) => {
      if (socket?.readyState === WebSocket.OPEN) socket.send(text);
    };
    const said = (root) => {
      const watch = watches.get(root.dataset.islandWatch);
      if (!watch) return;
      if (watch.built) say(`watch-built ${watch.id} ${watch.built}`);
      else say(`watch ${watch.id} ${watch.revision} ${watch.reads}`);
    };
    const keep = (root, watch) => {
      root.dataset.islandWatch = watch.id;
      watches.set(watch.id, watch);
      if (socket) said(root);
      else open(root.dataset.islandSrc);
    };
    const open = (src) => {
      if (socket) return;
      const base = src.slice(0, src.indexOf('/_islands/'));
      const url = new URL(base + '/_live', location.href);
      url.protocol = url.protocol === 'https:' ? 'wss:' : 'ws:';
      socket = new WebSocket(url);
      socket.addEventListener('open', () => {
        retry_ms = 1000;
        for (const watch of watches.values()) said(watch.root);
      });
      socket.addEventListener('message', (event) => {
        const [verb, id] = String(event.data).split(' ');
        const watch = watches.get(id);
        // The server says it changed: fetched past every cache, a built file's 60 s included.
        if (verb === 'changed' && watch) when_settled(watch.root);
      });
      socket.addEventListener('close', () => {
        socket = null;
        if (!watches.size) return;
        const src_again = watches.values().next().value.root.dataset.islandSrc;
        setTimeout(() => { if (watches.size) open(src_again); }, retry_ms);
        retry_ms = Math.min(retry_ms * 2, 30000);
      });
    };
    return {
      watch(root, template) {
        keep(root, {
          id: String(++next_id),
          root,
          revision: template.getAttribute('data-revision') ?? '0',
          reads: template.getAttribute('data-reads') ?? '',
        });
      },
      // A static island: its key, watched for the server rebuilding its file.
      watch_built(root) {
        keep(root, { id: String(++next_id), root, built: root.dataset.island });
      },
      forget(root) {
        const id = root.dataset.islandWatch;
        if (!id || !watches.delete(id)) return;
        say(`forget ${id}`);
        if (!watches.size && socket) {
          socket.close();
          socket = null;
        }
      },
    };
  })();

  // `Publr.islands.refresh(target)`: islands drawn again now, past every cache: those of a
  // key (`'cart'`), or the island an element sits in.
  const refresh = (target) => {
    const roots = typeof target === 'string'
      ? document.querySelectorAll(`[data-island="${CSS.escape(target)}"]`)
      : [target?.closest?.('[data-island]')].filter(Boolean);
    for (const root of roots) redraw(root, true);
  };

  // While a page's own calls are on their way, what they and the server say changed waits,
  // then is drawn again once, after the last: an optimistic guess on the page is replaced
  // only by the server's view of every call, never half of them.
  let in_flight = 0;
  const held = new Set();
  const when_settled = (root) => {
    if (in_flight > 0) held.add(root);
    else redraw(root, true);
  };
  const settle = () => {
    guesses.settled();
    for (const root of held) redraw(root, true);
    held.clear();
  };

  // ---- guesses: what a call will change, painted before it is sent ---------
  //
  // `Publr.guess(name, fn)` registers the guess for one operation, named as `Publr.call`
  // names it: `'orders.add'` (`'app.orders.add'` is the same). One guess per operation; a
  // later registration replaces it, `Publr.guess(name, null)` removes it. A plugin's site
  // script registers its own; a site replaces one by registering after it (from
  // `DOMContentLoaded`). Registered before the loader arrived, it is kept and used.
  //
  // `fn(input, page)` runs synchronously when `Publr.call(name, input)` starts, before the
  // request is sent, and may return an `undo` function. `page` is scoped to the plugin the
  // name starts with: for `orders.*` it sees and writes only elements carrying one of that
  // plugin's hooks, attributes `data-orders-<name>` (a "hooked" element):
  //
  //   page.all(name, within?)      hooked elements `[data-orders-<name>]`, in document order,
  //                                inside `within` (an element) or everywhere the guess paints
  //   page.one(name, within?)      the first of them, or null
  //   page.closest(element, name)  the element itself or its nearest ancestor with that hook
  //   page.hook(element, name)     the hook's value (`data-orders-line="tea-1"` → 'tea-1'),
  //                                or null
  //   page.text(element, text)     the hooked element's text; refused on one that holds
  //                                elements (the site's markup inside it)
  //   page.attr(element, name, v)  an attribute of a hooked element: `hidden`, `value`,
  //                                `checked`, `selected`, `disabled`, `min`, `max`, `title`,
  //                                `datetime`, `aria-*` and the plugin's own `data-orders-*`;
  //                                on a hooked `<img>` or `<source>` also `src`, `srcset`,
  //                                `sizes` and `alt` (to copy a picture already on the page);
  //                                `null`/`false` removes it, `true` sets it empty
  //   page.amount(element)         `{ value, currency }` of the amount the element is or holds
  //                                (`<data value="12.40" data-currency="PLN">`), or null
  //   page.setAmount(element, value)  that amount's value and text, written like the amounts
  //                                in that currency already on the page (`page.format`)
  //   page.format(value, currency) the amount as text, by example of an amount in that
  //                                currency on the page (its sign, separators, decimals); null
  //                                when the page shows none
  //   page.clone(name, into, before?)  a copy of the site's `<template data-orders-<name>>`
  //                                put into the hooked element `into` (before its child
  //                                `before`, else at the end); returns the copy's first
  //                                element. The copy is the site's markup, filled in with
  //                                `text`, `attr` and `setAmount` through its own hooks
  //
  // Anything else is refused with an error (and the call goes on unguessed): a guess never
  // writes classes, styles or markup of its own. Everything a guess writes through `page` is
  // taken back by itself; the returned `undo` is for anything else it did.
  //
  // A refused call (or one that never arrives) is taken back: the guesses made after it are
  // taken back first, newest first, then it, then those after it are painted again on what
  // is left, so each still stands on the calls before it. While calls are on their way, an
  // island that arrives (one fetched before them) gets their guesses painted on it again.
  // Once every call settled, the islands that read what they changed are drawn again (see
  // `when_settled`), and the server's view replaces every guess on them.
  const guesses = (() => {
    const registered = new Map();
    // One entry per call made while calls are on their way: { name, input, refused, undos }.
    let stack = [];
    const operation_of = (name) => String(name).replace(/^app\./, '');

    // A picture's source and words only on a picture: `<img>` and `<source>`.
    const pictures = ['img', 'source'];
    const allowed = (plugin, attribute, element) => [
      'hidden', 'value', 'checked', 'selected', 'disabled', 'min', 'max', 'title', 'datetime',
    ].includes(attribute) || attribute.startsWith('aria-') ||
      attribute.startsWith(`data-${plugin}-`) ||
      (['src', 'srcset', 'sizes', 'alt'].includes(attribute) && pictures.includes(element.localName));

    // `page` for one plugin, painting inside `scope`, recording how to take back each write.
    const page_for = (plugin, scope, undos) => {
      const prefix = `data-${plugin}-`;
      const hooked = (element) => element instanceof Element &&
        element.getAttributeNames().some((name) => name.startsWith(prefix));
      const check = (element, what) => {
        if (!hooked(element)) {
          throw new Error(`publr: a guess of "${plugin}" may ${what} only elements with a ${prefix}* hook`);
        }
      };
      const selector = (name) => `[${prefix}${CSS.escape(name)}]`;
      const inside = (within) => {
        if (within === undefined || within === null) return scope;
        if (!(within instanceof Element)) throw new Error('publr: `within` must be an element');
        return within;
      };
      const amount_in = (element) => element.matches('data[data-currency]')
        ? element
        : element.querySelector('data[data-currency]');
      const set_attribute = (element, name, value) => {
        const had = element.getAttribute(name);
        undos.push(() => {
          if (had === null) element.removeAttribute(name);
          else element.setAttribute(name, had);
        });
        if (value === null || value === false || value === undefined) element.removeAttribute(name);
        else element.setAttribute(name, value === true ? '' : String(value));
        // A field shows its value and ticks from the property once touched.
        if (name === 'value' && 'value' in element && element.localName !== 'data') {
          const shown = element.value;
          element.value = value ?? '';
          undos.push(() => { element.value = shown; });
        }
        if ((name === 'checked' || name === 'selected') && name in element) {
          const was = element[name];
          element[name] = Boolean(value) || value === '';
          undos.push(() => { element[name] = was; });
        }
      };
      const set_text = (element, text) => {
        const had = element.textContent;
        undos.push(() => { element.textContent = had; });
        element.textContent = String(text);
      };
      const page = {
        // Inside an island painted again, the island's own root counts too.
        all: (name, within) => {
          const where = inside(within);
          const found = Array.from(where.querySelectorAll(selector(name)));
          return where === scope && scope instanceof Element && scope.matches(selector(name))
            ? [scope, ...found]
            : found;
        },
        one: (name, within) => page.all(name, within)[0] ?? null,
        closest: (element, name) => element?.closest?.(selector(name)) ?? null,
        hook: (element, name) => element?.getAttribute?.(prefix + name) ?? null,
        text(element, text) {
          check(element, 'write');
          if (element.firstElementChild) {
            throw new Error(`publr: a guess may write text only where no element is inside (${prefix}*)`);
          }
          set_text(element, text);
        },
        attr(element, name, value) {
          check(element, 'write');
          const attribute = String(name).toLowerCase();
          if (!allowed(plugin, attribute, element)) {
            throw new Error(`publr: a guess may not write the attribute "${attribute}"`);
          }
          set_attribute(element, attribute, value);
        },
        amount(element) {
          check(element, 'read');
          const amount = amount_in(element);
          if (!amount) return null;
          const value = Number(amount.getAttribute('value'));
          return Number.isFinite(value) ? { value, currency: amount.dataset.currency } : null;
        },
        format: (value, currency) => format(value, currency),
        setAmount(element, value) {
          check(element, 'write');
          const amount = amount_in(element);
          if (!amount) throw new Error(`publr: no amount in this ${prefix}* element`);
          if (amount.firstElementChild) throw new Error('publr: an amount holds only its text');
          const currency = amount.dataset.currency;
          const text = format(value, currency, amount);
          set_attribute(amount, 'value', fixed(value, decimals_of(currency, amount)));
          if (text !== null) set_text(amount, text);
        },
        clone(name, into, before) {
          check(into, 'fill');
          const template = document.querySelector(`template${selector(name)}`);
          if (!template) throw new Error(`publr: the site has no <template ${prefix}${name}>`);
          if (before && before.parentNode !== into) {
            throw new Error('publr: `before` must be a child of `into`');
          }
          const copy = template.content.cloneNode(true);
          const nodes = Array.from(copy.childNodes);
          into.insertBefore(copy, before ?? null);
          undos.push(() => { for (const node of nodes) node.remove(); });
          return nodes.find((node) => node instanceof Element) ?? null;
        },
      };
      return Object.freeze(page);
    };

    // Amounts as the page writes them, learnt from one already there: the server writes
    // every amount of a currency the same way (`12,40 zł`), so the browser needs no
    // formatter of its own. The decimals come from the example's value, the decimal mark
    // from its text, the grouping mark from one that shows it, else from the page's language.
    const number_run = /\d(?:[\d.,'    ]*\d)?/g;
    const examples_of = (currency, first) => {
      const all = Array.from(document.querySelectorAll('data[data-currency]'))
        .filter((amount) => amount.dataset.currency === currency && !amount.firstElementChild);
      if (first) all.unshift(first);
      return all;
    };
    const decimals_of = (currency, first) => {
      const example = examples_of(currency, first)[0];
      const value = example?.getAttribute('value') ?? '';
      return value.includes('.') ? value.length - value.indexOf('.') - 1 : 0;
    };
    const fixed = (value, decimals) => Number(value).toFixed(decimals);
    const longest_run = (text) => (text.match(number_run) ?? [])
      .reduce((best, run) => (run.length > best.length ? run : best), '');
    const format = (value, currency, first) => {
      if (!Number.isFinite(Number(value))) return null;
      const examples = examples_of(currency, first)
        .map((amount) => ({ text: amount.dataset.currenciesText ?? amount.textContent, value: amount.getAttribute('value') ?? '' }))
        .filter((example) => longest_run(example.text));
      if (!examples.length) return null;
      const decimals = decimals_of(currency, first);
      const marks = (example) => {
        const run = longest_run(example.text);
        const point = decimals > 0 ? run[run.length - decimals - 1] : '';
        const whole = decimals > 0 ? run.slice(0, run.length - decimals - 1) : run;
        return { point, group: whole.replace(/\d/g, '')[0] ?? '' };
      };
      const { point } = marks(examples[0]);
      let group = examples.map(marks).find((found) => found.group)?.group ?? '';
      const language = document.documentElement.lang || navigator.language;
      // CLDR's minimum grouping digits: Polish, Spanish and others leave `1234` whole.
      let four_grouped = true;
      try {
        const parts_of = (number) => new Intl.NumberFormat(language).formatToParts(number);
        if (!group) group = parts_of(10000).find((part) => part.type === 'group')?.value ?? '';
        four_grouped = parts_of(1000).some((part) => part.type === 'group');
      } catch { /* a language the browser does not know */ }
      const [whole, part] = fixed(Math.abs(Number(value)), decimals).split('.');
      const grouped = whole.length === 4 && !four_grouped
        ? whole
        : whole.replace(/\B(?=(\d{3})+(?!\d))/g, group);
      const number = (Number(value) < 0 ? '-' : '') + grouped + (part ? point + part : '');
      const text = examples[0].text;
      return text.replace(longest_run(text), number);
    };

    const paint = (entry, scope) => {
      const fn = registered.get(entry.name);
      if (!fn) return;
      const plugin = entry.name.slice(0, entry.name.indexOf('.'));
      const undos = [];
      try {
        const undo = fn(entry.input, page_for(plugin, scope, undos));
        if (typeof undo === 'function') undos.push(undo);
      } catch (error) {
        console.warn(`publr: the guess for "${entry.name}" failed; the call goes on unguessed`, error);
      }
      entry.undos.push(...undos);
    };
    const take_back = (entry) => {
      for (const undo of entry.undos.splice(0).reverse()) {
        try {
          undo();
        } catch (error) {
          console.warn(`publr: taking back the guess for "${entry.name}" failed`, error);
        }
      }
    };

    return {
      register(name, fn) {
        const operation = operation_of(name);
        if (!/^[a-z0-9_]+\.[a-z0-9_.]+$/i.test(operation)) {
          throw new Error(`publr: a guess is named as its operation, '<plugin>.<verb>' (got "${name}")`);
        }
        if (fn === null) registered.delete(operation);
        else if (typeof fn === 'function') registered.set(operation, fn);
        else throw new Error('publr: a guess is a function (input, page) => undo');
      },
      // Before the call is sent.
      started(name, input) {
        const entry = { name: operation_of(name), input, refused: false, undos: [] };
        stack.push(entry);
        paint(entry, document);
        return entry;
      },
      // Refused: the guesses after it come off, newest first, then its own, then those
      // after it go back on.
      refused(entry) {
        const at = stack.indexOf(entry);
        if (at < 0) return;
        const after = stack.slice(at + 1).filter((later) => !later.refused);
        for (const later of after.slice().reverse()) take_back(later);
        take_back(entry);
        entry.refused = true;
        for (const later of after) paint(later, document);
      },
      // An island that arrived while calls are on their way: their guesses again, on it.
      arrived(root) {
        for (const entry of stack) if (!entry.refused) paint(entry, root);
      },
      // Every call settled: the server's view is on its way to replace what was guessed.
      settled() {
        stack = [];
      },
      waiting: () => stack.length > 0,
    };
  })();

  // `Publr.call('cart.add', input)`: one of the app's operations, as the visitor
  // (`<mount>/_actions/app.<plugin>.<verb>`). Its answer comes back; a refusal throws, with
  // the plugin's `error`, `message` and `problems`. Once it wrote, every dynamic island on
  // the page that read what it changed is drawn again: no island is named. The operation's
  // guess (`Publr.guess`) is painted before it is sent.
  const mount = new URL(import.meta.url).pathname.replace(/\/_app\/[^/]*$/, '');
  const call = async (name, input = {}) => {
    const operation = name.startsWith('app.') ? name : 'app.' + name;
    in_flight += 1;
    // Its guess is painted before it is sent, and taken back if it is refused.
    const guessed = guesses.started(operation, input);
    try {
      return await call_once(operation, input);
    } catch (error) {
      guesses.refused(guessed);
      throw error;
    } finally {
      in_flight -= 1;
      if (in_flight === 0) settle();
    }
  };
  const call_once = async (operation, input) => {
    const response = await fetch(`${mount}/_actions/${operation}`, {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json', 'Publr-Request': '1' },
      body: JSON.stringify(input),
    });
    const answer = await response.json().catch(() => ({}));
    if (!response.ok) {
      throw Object.assign(new Error(answer.message || answer.error || 'Refused'), answer);
    }
    const changed = response.headers.get('Publr-Changed') ?? '';
    if (changed) {
      const keys = new Set(changed.split(' '));
      for (const root of document.querySelectorAll('[data-island-kind="dynamic"]')) {
        const reads = (root.dataset.islandReads ?? '').split(' ');
        if (keys.has('*') || reads.some((key) => keys.has(key))) held.add(root);
      }
    }
    return answer;
  };

  window.Publr ??= {};
  window.Publr.islands ??= {};
  // A page's script that asked before the loader arrived (`refresh`, held by the page's
  // first script) is answered now. An island not fetched yet is fetched as it is anyway.
  const asked_early = window.Publr.islands.held ?? [];
  window.Publr.islands.held = [];
  window.Publr.islands.refresh = refresh;
  window.Publr.call = call;
  // How much the loader still has to do: island fetches on their way, a tier waiting for its
  // moment, conditions not decided yet, the page's own calls. A site's tests wait until it is
  // none before they act or read (`publr test`), so no test guesses how long an island takes.
  let loading = 0;
  let deciding = 0;
  window.Publr.islands.busy = () => loading + deciding + in_flight + (pending ? 1 : 0);
  for (const target of asked_early) refresh(target);
  // Guesses registered before the loader arrived (held by the page's first script).
  const guessed_early = window.Publr.guessed ?? [];
  window.Publr.guessed = [];
  window.Publr.guess = guesses.register;
  for (const [name, fn] of guessed_early) {
    try {
      guesses.register(name, fn);
    } catch (error) {
      console.warn('publr: a guess was not registered', error);
    }
  }

  // One request, then every placeholder it answers. A response carries one
  // `<template patchfor>` per island, so a batch and a single fetch are read
  // the same way; two call sites that share a fragment are answered by the
  // same template, each with its own copy of the nodes.
  const load = async (url, credentials, elements) => {
    loading += 1;
    try {
      await load_now(url, credentials, elements);
    } finally {
      loading -= 1;
    }
  };
  const load_now = async (url, credentials, elements) => {
    let response;
    try {
      // A refresh asks past every cache.
      const fresh = elements.some((element) => element.hasAttribute('fresh'));
      response = await fetch(url, { credentials, cache: fresh ? 'no-cache' : cache });
    } catch {
      return;
    }
    if (!response.ok) return;

    const fragment = document.createRange().createContextualFragment(await response.text());
    const patches = new Map();
    for (const template of fragment.querySelectorAll('template[patchfor]')) {
      patches.set(template.getAttribute('patchfor'), template);
    }

    for (const element of elements) {
      const template = patches.get(key_of(element));
      const content = template ? template.content : (patches.size ? null : fragment);
      if (content) patch(element, content.cloneNode(true), template);
    }
  };

  // `dynamic-if` placeholders wait until every script on the page has run (the page names
  // its conditions with `Publr.islands.condition`), then are fetched only where their
  // condition holds. A condition that is not there, or throws, fetches the island anyway:
  // a mistake costs a request, never the wrong content.
  const decided = new WeakSet();
  const holds = (name) => {
    const test = window.Publr?.islands?.conditions?.[name];
    if (typeof test !== 'function') {
      console.warn(`publr: no island condition "${name}"; the island is fetched`);
      return true;
    }
    try {
      return Boolean(test());
    } catch (error) {
      console.warn(`publr: island condition "${name}" failed; the island is fetched`, error);
      return true;
    }
  };
  const when_ready = (run) => {
    const islands = window.Publr?.islands;
    if (islands?.whenReady) islands.whenReady(run);
    else run();
  };

  // A set of placeholders wanted at the same moment.
  const resolve = (wanted) => {
    let elements = [...wanted];
    const conditional = elements.filter((element) =>
      element.hasAttribute('if') && !decided.has(element));
    if (conditional.length) {
      elements = elements.filter((element) => !conditional.includes(element));
      deciding += 1;
      when_ready(() => {
        deciding -= 1;
        for (const element of conditional) decided.add(element);
        const passing = conditional.filter((element) => holds(element.getAttribute('if')));
        if (passing.length) resolve(passing);
      });
    }
    const dynamic = [];
    for (const element of elements) {
      if (element.hasAttribute('credentials')) dynamic.push(element);
      else load(src_of(element), 'same-origin', [element]);
    }
    if (dynamic.length === 1) {
      load(src_of(dynamic[0]), 'include', dynamic);
    } else if (dynamic.length > 1) {
      // Sorted so the URL is the one the build could have predicted.
      // Every island on a page is its app's: the batch is asked of the same app.
      const keys = [...new Set(dynamic.map(key_of))].sort();
      const base = src_of(dynamic[0]).slice(0, src_of(dynamic[0]).indexOf('/_islands/'));
      load(base + '/_islands/?keys=' + keys.join(','), 'include', dynamic);
    }
  };

  // ---- the viewport tier: `defer` placeholders ------------------------------

  // How far past the fold an island is fetched. Absolute, not a fraction of
  // the viewport: a fraction scales with the window, so on a tall screen a
  // short page's whole footer sits inside it and every `defer` island loads
  // at once — which is the opposite of what the attribute asks for.
  //
  // 300px is about a second of lead at a reading scroll, which covers the
  // round trip on a slow connection. Tighter and the reader watches the
  // fallback sit there and then swap; much looser and `defer` stops meaning
  // anything.
  const margin = '300px 0px';

  const observer = new IntersectionObserver((entries) => {
    const near = [];
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      observer.unobserve(entry.target);
      near.push(entry.target);
    }
    if (near.length) resolve(near);
  }, { rootMargin: margin });

  // ---- the idle tier: after `load`, at the next quiet moment ----------------

  // What both deferred tiers wait for. An IntersectionObserver reports its
  // targets as soon as it has them — during the first layout, inside the
  // window that decides LCP — so a `defer` island that happens to sit near
  // the fold would compete with the page's own paint however tight the margin
  // is. Observing only once the page has loaded is what actually keeps the
  // tier off the critical path; the margin then only decides how far ahead of
  // the reader to fetch.
  const idle = window.requestIdleCallback ?? ((run) => setTimeout(run, 1));
  const waiting = [];
  const watching = [];
  let loaded = document.readyState === 'complete';
  let pending = false;

  // Whether this script arrived *after* the page finished loading — which is
  // how a page with nothing waiting on the loader fetches it. The load phase
  // it was keeping clear is already over, so there is nothing left to defer
  // to: flush on a microtask instead of waiting for an idle period that the
  // browser is under no obligation to grant soon. The microtask still runs
  // after every element `customElements.define` upgrades, so a tier is
  // batched into one request exactly as it would have been.
  const late = loaded;

  const flush = () => {
    pending = false;
    for (const element of watching.splice(0)) observer.observe(element);
    if (waiting.length) resolve(waiting.splice(0));
  };
  const schedule = () => {
    if (pending) return;
    pending = true;
    if (late) queueMicrotask(flush);
    else idle(flush);
  };
  // Nothing is queued yet, so there is nothing to schedule here: the first
  // placeholder to be upgraded does it. Scheduling now would burn the one
  // flush the `pending` guard allows on an empty queue.
  if (!loaded) addEventListener('load', () => { loaded = true; schedule(); }, { once: true });

  const when_idle = (queue, element) => {
    queue.push(element);
    // Before `load` the whole page is still arriving: hold everything and
    // let one idle callback take the lot. After it — a nested island, say —
    // schedule for whatever has arrived since.
    if (loaded) schedule();
  };

  customElements.define('publr-island', class extends HTMLElement {
    connectedCallback() {
      if (!src_of(this) || !this.isConnected) return;
      if (this.hasAttribute('defer')) when_idle(watching, this);
      else if (this.hasAttribute('prerendered')) when_idle(waiting, this);
      else resolve([this]);
    }
  });
})();
