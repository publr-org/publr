// What the runner asks inside a page, in a world of its own: the page's scripts see none of
// it and cannot change it. Answers one object; every function takes elements by reference.
(() => {
  const skipped = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "HEAD"]);
  const clean = (text) => (text ?? "").replace(/[​­]/g, "").replace(/\s+/g, " ").trim();

  // A text asked for: {text, exact} or {pattern, flags}.
  const matcher = (asked) => {
    if (asked.pattern !== undefined) {
      const pattern = new RegExp(asked.pattern, asked.flags);
      return (text) => {
        pattern.lastIndex = 0;
        return pattern.test(text);
      };
    }
    const wanted = clean(asked.text);
    if (asked.exact) return (text) => clean(text) === wanted;
    const lower = wanted.toLowerCase();
    return (text) => clean(text).toLowerCase().includes(lower);
  };

  const childrenOf = (node) => (node.shadowRoot ? [...node.shadowRoot.children, ...node.children] : [...node.children]);
  const parentOf = (node) => node.assignedSlot ?? node.parentElement ?? (node.getRootNode() instanceof ShadowRoot ? node.getRootNode().host : null);
  const holds = (outer, inner) => {
    for (let at = inner; at; at = parentOf(at)) if (at === outer) return true;
    return false;
  };

  const everyElement = (root) => {
    const found = [];
    const walk = (node) => {
      for (const child of childrenOf(node)) {
        found.push(child);
        walk(child);
      }
    };
    walk(root);
    return found;
  };

  const textOf = (element) => {
    if (skipped.has(element.nodeName)) return "";
    if (element instanceof HTMLInputElement && (element.type === "submit" || element.type === "button" || element.type === "reset")) return element.value;
    let text = "";
    for (const child of element.shadowRoot ? element.shadowRoot.childNodes : element.childNodes) {
      if (child.nodeType === Node.TEXT_NODE) text += child.nodeValue;
      else if (child.nodeType === Node.ELEMENT_NODE) text += child.nodeName === "BR" ? "\n" : textOf(child);
    }
    if (element.shadowRoot) for (const child of element.childNodes) if (child.nodeType === Node.TEXT_NODE) text += child.nodeValue;
    return text;
  };

  // A CSS selector through open shadow roots too.
  const css = (root, selector) => {
    const found = [...root.querySelectorAll(selector)];
    const roots = everyElement(root).filter((one) => one.shadowRoot);
    for (const host of roots) found.push(...host.shadowRoot.querySelectorAll(selector));
    if (root.shadowRoot) found.push(...root.shadowRoot.querySelectorAll(selector));
    return found;
  };

  const labelsOf = (element) => {
    const by = element.getAttribute("aria-labelledby");
    if (by) {
      const named = by.split(/\s+/).map((id) => element.getRootNode().getElementById?.(id)).filter(Boolean);
      if (named.length > 0) return [named.map(textOf).join(" ")];
    }
    const aria = element.getAttribute("aria-label");
    if (aria?.trim()) return [aria];
    return element.labels ? [...element.labels].map(textOf) : [];
  };

  const finders = {
    css: (root, step) => css(root, step.selector),
    text: (root, step) => {
      const matches = matcher(step.name);
      const texts = new Map();
      const candidates = everyElement(root).filter((one) => !skipped.has(one.nodeName) && !one.closest?.("head"));
      for (const one of candidates) texts.set(one, matches(textOf(one)));
      // The innermost element that says it.
      return candidates.filter((one) => texts.get(one) && !childrenOf(one).some((child) => texts.get(child)));
    },
    label: (root, step) => {
      const matches = matcher(step.name);
      return everyElement(root).filter((one) => labelsOf(one).some(matches));
    },
    attribute: (root, step) => {
      const matches = matcher(step.name);
      return css(root, `[${step.attribute}]`).filter((one) => matches(one.getAttribute(step.attribute)));
    },
  };

  const inOrder = (elements) =>
    [...new Set(elements)].sort((a, b) => {
      if (a === b) return 0;
      const place = a.compareDocumentPosition(b);
      return place & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : place & Node.DOCUMENT_POSITION_PRECEDING ? 1 : 0;
    });

  const visible = (element) => {
    if (!element.isConnected) return false;
    const style = getComputedStyle(element);
    if (style.display === "contents") {
      return [...element.childNodes].some((child) => {
        if (child.nodeType === Node.ELEMENT_NODE) return visible(child);
        if (child.nodeType !== Node.TEXT_NODE || !child.nodeValue.trim()) return false;
        const range = document.createRange();
        range.selectNode(child);
        const box = range.getBoundingClientRect();
        return box.width > 0 && box.height > 0;
      });
    }
    if (!element.checkVisibility({ visibilityProperty: true, contentVisibilityAuto: false })) return false;
    const box = element.getBoundingClientRect();
    return box.width > 0 && box.height > 0;
  };

  const fieldOf = (element) => {
    if (element.matches("input, textarea, select, [contenteditable]")) return element;
    const label = element.closest("label");
    return label?.control ?? element;
  };

  const enabled = (element) => {
    for (let at = element; at; at = parentOf(at)) {
      if (at.matches(":disabled")) return false;
      const aria = at.getAttribute("aria-disabled");
      if (aria === "true") return false;
      if (aria === "false") break;
    }
    return true;
  };

  const editable = (element) => enabled(element) && !element.readOnly && element.getAttribute("aria-readonly") !== "true";

  const checked = (element) => {
    const field = fieldOf(element);
    if (field instanceof HTMLInputElement && (field.type === "checkbox" || field.type === "radio")) return field.checked;
    const aria = field.getAttribute("aria-checked") ?? field.getAttribute("aria-pressed");
    if (aria !== null) return aria === "true";
    throw new Error("not a checkbox, a radio button or a switch: " + describe(element));
  };

  const describe = (element) => {
    if (element.nodeType !== Node.ELEMENT_NODE) return element.nodeName;
    const copy = element.cloneNode(false).outerHTML;
    const opening = copy.replace(/<\/[^>]+>$/, "");
    const text = clean(textOf(element));
    const short = opening.length > 160 ? opening.slice(0, 157) + "…>" : opening;
    return short + (text.length > 50 ? text.slice(0, 47) + "…" : text) + (copy === opening ? "" : `</${element.localName}>`);
  };

  const frame = () => new Promise((done) => requestAnimationFrame(done));

  // Null when the element can be acted on as asked, else why not yet.
  const ready = async (element, needs) => {
    if (!element.isConnected) return "it left the page";
    if (needs.includes("visible") && !visible(element)) return "it is not visible";
    if (needs.includes("enabled") && !enabled(fieldOf(element))) return "it is disabled";
    if (needs.includes("editable") && !editable(fieldOf(element))) return "it cannot be edited";
    if (needs.includes("still")) {
      await frame();
      const before = element.getBoundingClientRect();
      await frame();
      const after = element.getBoundingClientRect();
      if (!element.isConnected) return "it left the page";
      if (before.x !== after.x || before.y !== after.y || before.width !== after.width || before.height !== after.height) return "it is moving";
    }
    return null;
  };

  // What a person would press: the button around the words found, not the words.
  const pressed = (element) =>
    element.matches("input, textarea, select") ? element : (element.closest("button, [role=button], a, [role=link]") ?? element);

  const reaches = (element, hit) => {
    const target = pressed(element);
    if (holds(target, hit) || holds(element, hit)) return true;
    const label = hit.closest?.("label");
    return Boolean(label?.control && (label.control === element || label.control === target)) || Boolean(element.closest("label") && element.closest("label") === label);
  };

  const at = (x, y) => {
    let hit = document.elementFromPoint(x, y);
    while (hit?.shadowRoot) {
      const inner = hit.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === hit) break;
      hit = inner;
    }
    return hit;
  };

  const ways = ["if-needed", "end", "center", "start"];

  const scrollTo = async (element, attempt) => {
    const box = element.getBoundingClientRect();
    const inside = box.top >= 0 && box.left >= 0 && box.bottom <= innerHeight && box.right <= innerWidth;
    const way = ways[attempt % ways.length];
    if (way === "if-needed") {
      if (inside && reaches(element, at(box.x + box.width / 2, box.y + box.height / 2) ?? element)) return;
      element.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
    } else {
      element.scrollIntoView({ block: way, inline: way, behavior: "instant" });
    }
    await frame();
  };

  // Watches the press about to come: one that would land on something else is stopped before
  // the page sees it, and what took it is named.
  let watched = null;
  const kinds = ["pointermove", "mousemove", "pointerdown", "mousedown", "pointerup", "mouseup", "click", "dblclick", "auxclick", "contextmenu"];
  const watch = (element, x, y) => {
    const now = at(x, y);
    if (now && !reaches(element, now)) return describe(now);
    unwatch();
    const state = { taken: null, seen: false };
    const listen = (event) => {
      if (!event.isTrusted) return;
      const moving = event.type.endsWith("move");
      if (moving) return;
      const hit = event.composedPath()[0];
      if (!state.seen) {
        state.seen = true;
        if (hit instanceof Element && !reaches(element, hit)) state.taken = describe(hit);
      }
      if (state.taken !== null) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
    };
    for (const kind of kinds) window.addEventListener(kind, listen, { capture: true, passive: false });
    watched = { state, listen };
    return null;
  };
  const unwatch = () => {
    if (!watched) return null;
    for (const kind of kinds) window.removeEventListener(kind, watched.listen, { capture: true });
    const state = watched.state;
    watched = null;
    return state;
  };

  const typed = new Set(["", "text", "search", "email", "url", "tel", "password", "number"]);

  // Makes a field ready to be typed over: "type" when text is to be inserted, "done" when the
  // value was set here (dates, colours, sliders: a person uses a picker).
  const startFill = (element, value) => {
    const field = fieldOf(element);
    if (field instanceof HTMLInputElement) {
      const type = (field.getAttribute("type") ?? "").toLowerCase();
      if (["checkbox", "radio", "file", "submit", "button", "reset", "image"].includes(type)) throw new Error(`an input of type "${type}" is not filled: use ${type === "file" ? "setInputFiles" : type === "checkbox" || type === "radio" ? "check" : "click"}`);
      if (type === "number" && value !== "" && Number.isNaN(Number(value))) throw new Error(`"${value}" is not a number, and the field takes one`);
      if (!typed.has(type) && field.type !== "text") {
        field.focus();
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set.call(field, value);
        if (field.value !== value) throw new Error(`the field (type "${type}") does not take "${value}"`);
        field.dispatchEvent(new Event("input", { bubbles: true, composed: true }));
        field.dispatchEvent(new Event("change", { bubbles: true }));
        return "done";
      }
      field.focus();
      field.select();
      return "type";
    }
    if (field instanceof HTMLTextAreaElement) {
      field.focus();
      field.select();
      return "type";
    }
    if (field.isContentEditable) {
      field.focus();
      const range = document.createRange();
      range.selectNodeContents(field);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
      return "type";
    }
    throw new Error("not a field to fill: " + describe(element));
  };

  const select = (element, wanted) => {
    const field = fieldOf(element);
    if (!(field instanceof HTMLSelectElement)) throw new Error("not a <select>: " + describe(element));
    const options = [...field.options];
    const chosen = [];
    for (const want of wanted) {
      const option = options.find((one, index) =>
        typeof want === "string" ? one.value === want || clean(one.label) === clean(want) : (want.value === undefined || one.value === want.value) && (want.label === undefined || clean(one.label) === clean(want.label)) && (want.index === undefined || index === want.index),
      );
      if (!option) return { missing: JSON.stringify(want), options: options.map((one) => clean(one.label)) };
      if (option.disabled) return { missing: JSON.stringify(want) + " (it is disabled)", options: options.map((one) => clean(one.label)) };
      chosen.push(option);
    }
    if (!field.multiple && chosen.length > 1) throw new Error("the <select> takes one option");
    field.focus();
    if (field.multiple) for (const option of options) option.selected = chosen.includes(option);
    else if (chosen.length > 0) chosen[0].selected = true;
    else field.selectedIndex = -1;
    field.dispatchEvent(new Event("input", { bubbles: true, composed: true }));
    field.dispatchEvent(new Event("change", { bubbles: true }));
    return { values: chosen.map((one) => one.value) };
  };

  const giveFiles = (element, files) => {
    const field = fieldOf(element);
    if (!(field instanceof HTMLInputElement) || field.type !== "file") throw new Error("not a file field: " + describe(element));
    const transfer = new DataTransfer();
    for (const file of files) transfer.items.add(new File([Uint8Array.from(atob(file.base64), (one) => one.charCodeAt(0))], file.name, { type: file.mimeType }));
    field.files = transfer.files;
    field.dispatchEvent(new Event("input", { bubbles: true, composed: true }));
    field.dispatchEvent(new Event("change", { bubbles: true }));
  };

  const inView = (element) => {
    const box = element.getBoundingClientRect();
    return visible(element) && box.bottom > 0 && box.right > 0 && box.top < innerHeight && box.left < innerWidth;
  };

  // What a person sees in the window and a window above and below it (all of the page with
  // `whole`), in the page's order. `list`: each text, picture and field as [kind, words, x, y,
  // width, height, look]. `boxes`: each element around some of them as [first, after the last,
  // x, y, width, height, name], the outer before the inner. What two of these do not share is
  // what changed, wherever the rest moved.
  const pictured = new Set(["IMG", "svg", "VIDEO", "CANVAS", "IFRAME"]);
  const pieces = (whole) => {
    const piecesMax = whole ? 4000 : 800;
    const found = [];
    const boxes = [];
    const near = (box) => box.width > 0 && box.height > 0 && (whole || (box.bottom > -innerHeight && box.top < innerHeight * 2));
    const add = (kind, words, box, element) => {
      const style = getComputedStyle(element);
      const look = [style.color, style.backgroundColor, style.fontSize, style.fontWeight, style.fontFamily.split(",")[0]].join(" ");
      found.push([kind, words.slice(0, 120), ...[box.x, box.y, box.width, box.height].map(Math.round), look]);
    };
    const walk = (element) => {
      if (found.length >= piecesMax || skipped.has(element.nodeName)) return;
      if (pictured.has(element.nodeName)) {
        const box = element.getBoundingClientRect();
        const named = element.getAttribute("alt") || element.getAttribute("aria-label") || (element.currentSrc ?? "").split(/[?#]/)[0].split("/").at(-1) || "";
        if (near(box) && visible(element)) add("picture", named, box, element);
        return;
      }
      if (element.matches("input, select, textarea")) {
        const box = element.getBoundingClientRect();
        if (near(box) && visible(element)) add("field", clean(labelsOf(element)[0] || element.name || element.type), box, element);
        return;
      }
      const first = found.length;
      const place = boxes.push(null) - 1;
      const own = [...element.childNodes].filter((one) => one.nodeType === Node.TEXT_NODE && one.nodeValue.trim());
      if (own.length > 0 && visible(element)) {
        const range = document.createRange();
        range.setStartBefore(own[0]);
        range.setEndAfter(own.at(-1));
        const box = range.getBoundingClientRect();
        if (near(box)) add("text", clean(own.map((one) => one.nodeValue).join(" ")), box, element);
      }
      for (const child of (element.shadowRoot ?? element).children) walk(child);
      if (found.length === first) return;
      const box = element.getBoundingClientRect();
      const heading = [...element.querySelectorAll("h1, h2, h3, h4, h5, h6")].find(visible);
      const named = element.getAttribute("aria-label") || (heading ? textOf(heading) : found.slice(first).map((one) => one[1]).join(" "));
      boxes[place] = [first, found.length, ...[box.x, box.y, box.width, box.height].map(Math.round), clean(named).slice(0, 60)];
    };
    walk(document.body);
    return { list: found, boxes: boxes.filter(Boolean) };
  };

  const reads = {
    visible,
    attached: (element) => element.isConnected,
    enabled: (element) => enabled(fieldOf(element)),
    editable: (element) => editable(fieldOf(element)),
    checked,
    focused: (element) => element.getRootNode().activeElement === element && document.hasFocus(),
    inView,
    text: textOf,
    textContent: (element) => element.textContent,
    innerText: (element) => element.innerText,
    innerHTML: (element) => element.innerHTML,
    empty: (element) => (element.matches("input, textarea") ? !element.value : !element.textContent.trim()),
    value: (element) => {
      const field = fieldOf(element);
      if (!("value" in field)) throw new Error("not a field: " + describe(element));
      return field.value;
    },
    values: (element) => [...element.selectedOptions].map((one) => one.value),
    attribute: (element, name) => element.getAttribute(name),
    style: (element, name) => getComputedStyle(element).getPropertyValue(name),
    property: (element, name) => element[name],
    box: (element) => {
      const box = element.getBoundingClientRect();
      return { x: box.x, y: box.y, width: box.width, height: box.height };
    },
    // Where the words asked for are inside it: the smallest place that holds them.
    piece: (element, asked) => {
      const parts = [];
      let text = "";
      const walk = (node) => {
        if (node.nodeType === Node.TEXT_NODE) {
          for (let at = 0; at < node.nodeValue.length; at++) {
            const letter = /\s/.test(node.nodeValue[at]) ? " " : node.nodeValue[at];
            if (letter === " " && (text === "" || text.endsWith(" "))) continue;
            text += letter;
            parts.push([node, at]);
          }
        } else if (node.nodeType === Node.ELEMENT_NODE && !skipped.has(node.nodeName)) for (const child of (node.shadowRoot ?? node).childNodes) walk(child);
      };
      walk(element);
      const found = asked.pattern !== undefined ? new RegExp(asked.pattern, asked.flags.replace("g", "")).exec(text) : null;
      const from = found ? found.index : text.toLowerCase().indexOf(clean(asked.text ?? "\0").toLowerCase());
      const length = found ? found[0].length : clean(asked.text).length;
      if (from < 0 || length === 0) return null;
      const range = document.createRange();
      range.setStart(...parts[from]);
      range.setEnd(parts[from + length - 1][0], parts[from + length - 1][1] + 1);
      const box = range.getBoundingClientRect();
      return box.width > 0 ? { x: box.x, y: box.y, width: box.width, height: box.height } : null;
    },
    inner: (element) => {
      const box = element.getBoundingClientRect();
      return { x: box.x + element.clientLeft, y: box.y + element.clientTop };
    },
    describe,
  };

  return {
    find: (roots, step) => inOrder(roots.flatMap((root) => finders[step.kind](root, step))),
    keep: (elements, step) => {
      const matches = step.name ? matcher(step.name) : null;
      return elements.filter((one) => {
        if (step.visible !== undefined && visible(one) !== step.visible) return false;
        return !matches || matches(textOf(one)) !== Boolean(step.not);
      });
    },
    inOrder,
    top: () => scrollY,
    pieces,
    goTop: (top) => window.scrollTo({ top, behavior: "instant" }),
    inside: (root, elements) => elements.filter((one) => one !== root && (root.nodeType === Node.DOCUMENT_NODE || holds(root, one))),
    read: (element, what, argument) => reads[what](element, argument),
    readAll: (elements, what, argument) => elements.map((one) => reads[what](one, argument)),
    ready,
    scrollTo,
    watch,
    unwatch,
    startFill,
    select,
    giveFiles,
    focus: (element) => fieldOf(element).focus(),
    blur: (element) => fieldOf(element).blur(),
    send: (element, type, init) => element.dispatchEvent(new Event(type, { bubbles: true, cancelable: true, composed: true, ...init })),
  };
})()
