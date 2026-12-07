// Publr's sealing for vaults that are end to end (`.encrypted = .end_to_end`).
//
// A page whose form sends such a file includes `<script src="/_app/vault.js" defer>`. When
// the form is sent, each file of a field whose vault is end to end is sealed here, in the
// browser, before it leaves; the person gets the key to keep, and only that key opens it
// again (`/_app/vault`). Publr, its staff and the plugin receive only the sealed bytes.
//
// A record of such a type (`publr.Sealed`) is sealed the same way: the form names its fields
// under the input's (`letter.name`, `letter.body`); the title stays in clear, the rest is
// sealed as one JSON object and sent as a file of its own.
//
// The layouts are the server's, AES-256-GCM throughout. A file (`model/sealed_file.zig`):
//   "PUBLRSF1" | holder (16) | file key wrapped (12 nonce, 32, 16 tag) | meta length (u32)
//   | meta sealed | pieces of 64 KiB, each sealed with its tag
// A record (`model/sealed_record.zig`), bound to its type ("publr record <type>"):
//   "PUBLRSR1" | holder (16) | nonce (12) | the fields sealed, with their tag
(() => {
  const magic = new TextEncoder().encode("PUBLRSF1");
  const piece = 64 * 1024;
  const tag = 16;
  const wrapData = new TextEncoder().encode("publr file key");

  const hex = (bytes) => [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
  const unhex = (text) => {
    const clean = text.trim().toLowerCase();
    if (!/^[0-9a-f]{64}$/.test(clean)) return null;
    return Uint8Array.from(clean.match(/../g), (pair) => parseInt(pair, 16));
  };

  async function holderOf(raw) {
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", raw));
    return digest.slice(0, 16);
  }

  function nonceOf(index, last) {
    const nonce = new Uint8Array(12);
    nonce[3] = last ? 1 : 0;
    new DataView(nonce.buffer).setBigUint64(4, BigInt(index));
    return nonce;
  }

  const aes = (raw) => crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);

  async function seal(rawKey, meta, bytes) {
    const vaultKey = await aes(rawKey);
    const fileRaw = crypto.getRandomValues(new Uint8Array(32));
    const fileKey = await aes(fileRaw);
    const wrapNonce = crypto.getRandomValues(new Uint8Array(12));
    const wrapped = new Uint8Array(await crypto.subtle.encrypt(
      { name: "AES-GCM", iv: wrapNonce, additionalData: wrapData }, vaultKey, fileRaw));
    const metaBytes = new TextEncoder().encode(meta);
    const metaSealed = new Uint8Array(await crypto.subtle.encrypt(
      { name: "AES-GCM", iv: nonceOf(0, false) }, fileKey, metaBytes));
    const parts = [magic, await holderOf(rawKey), wrapNonce, wrapped];
    const length = new Uint8Array(4);
    new DataView(length.buffer).setUint32(0, metaSealed.length);
    parts.push(length, metaSealed);

    let index = 1;
    let from = 0;
    while (true) {
      const size = Math.min(piece, bytes.length - from);
      const last = from + size === bytes.length;
      parts.push(new Uint8Array(await crypto.subtle.encrypt(
        { name: "AES-GCM", iv: nonceOf(index, last) }, fileKey, bytes.subarray(from, from + size))));
      from += size;
      index += 1;
      if (last) break;
    }

    return new Blob(parts, { type: "application/octet-stream" });
  }

  async function open(rawKey, sealed) {
    const view = new DataView(sealed.buffer, sealed.byteOffset, sealed.byteLength);
    const same = (a, b) => a.length === b.length && a.every((x, i) => x === b[i]);
    if (sealed.length < 92 || !same(sealed.subarray(0, 8), magic)) throw new Error("Not a sealed file.");
    if (!same(sealed.subarray(8, 24), await holderOf(rawKey))) throw new Error("This key does not open this file.");

    const vaultKey = await aes(rawKey);
    const fileRaw = new Uint8Array(await crypto.subtle.decrypt(
      { name: "AES-GCM", iv: sealed.subarray(24, 36), additionalData: wrapData },
      vaultKey, sealed.subarray(36, 84)));
    const fileKey = await aes(fileRaw);
    const metaLength = view.getUint32(84);
    let at = 88;
    const meta = JSON.parse(new TextDecoder().decode(await crypto.subtle.decrypt(
      { name: "AES-GCM", iv: nonceOf(0, false) }, fileKey, sealed.subarray(at, at + metaLength))));
    at += metaLength;

    const pieces = [];
    let index = 1;
    while (true) {
      const size = Math.min(piece + tag, sealed.length - at);
      const last = at + size === sealed.length;
      pieces.push(new Uint8Array(await crypto.subtle.decrypt(
        { name: "AES-GCM", iv: nonceOf(index, last) }, fileKey, sealed.subarray(at, at + size))));
      at += size;
      index += 1;
      if (last) break;
    }

    return { meta, blob: new Blob(pieces, { type: meta.type || "application/octet-stream" }) };
  }

  const recordMagic = new TextEncoder().encode("PUBLRSR1");
  const recordData = (type) => new TextEncoder().encode("publr record " + type);

  async function sealRecord(rawKey, type, fields) {
    const nonce = crypto.getRandomValues(new Uint8Array(12));
    const sealed = new Uint8Array(await crypto.subtle.encrypt(
      { name: "AES-GCM", iv: nonce, additionalData: recordData(type) }, await aes(rawKey),
      new TextEncoder().encode(JSON.stringify(fields))));
    return new Blob([recordMagic, await holderOf(rawKey), nonce, sealed],
      { type: "application/octet-stream" });
  }

  async function openRecord(rawKey, type, sealed) {
    const same = (a, b) => a.length === b.length && a.every((x, i) => x === b[i]);
    if (sealed.length < 54 || !same(sealed.subarray(0, 8), recordMagic)) throw new Error("Not a sealed record.");
    if (!same(sealed.subarray(8, 24), await holderOf(rawKey))) throw new Error("This key does not open it.");
    const opened = await crypto.subtle.decrypt(
      { name: "AES-GCM", iv: sealed.subarray(24, 36), additionalData: recordData(type) },
      await aes(rawKey), sealed.subarray(36));
    return JSON.parse(new TextDecoder().decode(opened));
  }

  // A record's fields from the form, by their names under the input's; the title apart, sent
  // in clear as `<field>.title`. Each one sealed is taken out of what is sent.
  function recordOf(data, field) {
    const record = field.record;
    const fields = {};
    let title = "";
    for (const one of record.fields) {
      const name = `${field.field}.${one.name}`;
      const given = data.getAll(name);
      data.delete(name);
      if (one.name === record.title_field) {
        title = typeof given[0] === "string" ? given[0] : "";
        continue;
      }
      if (given.length === 0) {
        if (one.kind === "boolean") fields[one.name] = false;
        continue;
      }
      const text = typeof given[0] === "string" ? given[0] : "";
      if (one.kind === "boolean") fields[one.name] = text !== "" && text !== "false";
      else if (one.kind === "number" || one.kind === "integer") fields[one.name] = text === "" ? null : Number(text);
      else fields[one.name] = text;
    }
    return { title, fields };
  }

  const keyText = (rawKey) =>
    "Publr key\n" + hex(rawKey) + "\n\nWhoever has this key opens what was sealed with it. " +
    "Keep it safe: without it, nobody can open them, not even the site.\n";

  async function keyFrom(file) {
    const text = typeof file === "string" ? file : await file.text();
    for (const line of text.split("\n")) {
      const raw = unhex(line);
      if (raw) return raw;
    }
    return null;
  }

  // The panel a person gets once their files are sent: the key, and where to go next.
  function offerKey(form, rawKey, next) {
    const panel = document.createElement("div");
    panel.setAttribute("role", "dialog");
    panel.setAttribute("aria-label", "Keep your key");
    panel.style.cssText = "position:fixed;inset:0;background:rgba(0,0,0,.45);display:flex;" +
      "align-items:center;justify-content:center;z-index:2147483647;font:16px system-ui,sans-serif";
    panel.innerHTML =
      '<div style="background:#fff;color:#111;max-width:30rem;padding:1.5rem;border-radius:.75rem">' +
      '<h2 style="margin:0 0 .5rem;font-size:1.25rem">Sent, sealed in your browser</h2>' +
      '<p style="margin:0 0 1rem">Only your key opens what you sent. Save it, or copy it into ' +
      'your password manager, now: without it, nobody can open it, not even this site.</p>' +
      '<input data-key readonly aria-label="Your key" style="width:100%;font:13px monospace;' +
      'padding:.4rem;margin:0 0 1rem;box-sizing:border-box" />' +
      '<button type="button" data-save style="padding:.5rem 1rem;margin-right:.5rem">Save my key</button>' +
      '<button type="button" data-copy style="padding:.5rem 1rem;margin-right:.5rem">Copy</button>' +
      '<button type="button" data-next disabled style="padding:.5rem 1rem">Continue</button></div>';
    document.body.append(panel);

    const save = panel.querySelector("[data-save]");
    const copy = panel.querySelector("[data-copy]");
    const go = panel.querySelector("[data-next]");
    const shown = panel.querySelector("[data-key]");
    shown.value = hex(rawKey);
    copy.addEventListener("click", async () => {
      shown.select();
      try {
        await navigator.clipboard.writeText(shown.value);
        copy.textContent = "Copied";
      } catch {
        copy.textContent = "Select and copy it";
      }
      go.disabled = false;
    });
    save.addEventListener("click", () => {
      const link = document.createElement("a");
      link.href = URL.createObjectURL(new Blob([keyText(rawKey)], { type: "text/plain" }));
      link.download = "publr-key-" + hex(rawKey).slice(0, 8) + ".txt";
      document.body.append(link);
      link.click();
      link.remove();
      go.disabled = false;
      go.focus();
    });
    go.addEventListener("click", () => {
      panel.remove();
      if (next) location.href = next;
    });
    save.focus();
  }

  function showProblem(form, answer) {
    let note = form.querySelector("[data-publr-problem]");
    if (!note) {
      note = document.createElement("p");
      note.setAttribute("data-publr-problem", "");
      note.setAttribute("role", "alert");
      note.style.color = "#b00020";
      form.prepend(note);
    }
    const problems = (answer && answer.problems) || [];
    note.textContent = problems.length
      ? problems.map((p) => p.message).join(" ")
      : (answer && answer.message) || "It was not sent; try again.";
  }

  document.addEventListener("submit", async (event) => {
    const form = event.target;
    if (!(form instanceof HTMLFormElement) || form.dataset.publrSending) return;
    const action = form.getAttribute("action") || "";
    const at = action.indexOf("/_actions/");
    if (at < 0) return;

    event.preventDefault();
    form.dataset.publrSending = "1";
    const mount = action.slice(0, at);
    const operation = action.slice(at + "/_actions/".length);

    try {
      const asked = await fetch(`${mount}/_app/vault/fields?operation=${encodeURIComponent(operation)}`);
      const sealed = (await asked.json()).filter((field) => field.end_to_end);
      if (sealed.length === 0) {
        form.submit();
        return;
      }

      const data = new FormData(form);
      const rawKey = crypto.getRandomValues(new Uint8Array(32));
      for (const field of sealed) {
        if (field.record) {
          const { title, fields } = recordOf(data, field);
          const blob = await sealRecord(rawKey, field.record.type, fields);
          if (blob.size > field.max_size) {
            showProblem(form, { message: "This is too long; send less." });
            return;
          }
          data.set(`${field.field}.title`, title);
          data.set(field.field, blob, "sealed-record.sealed");
          continue;
        }
        const file = data.get(field.field);
        if (!(file instanceof File) || file.size === 0) continue;
        if (file.size > field.max_size) {
          showProblem(form, { message: "The file is too large; send a smaller one." });
          return;
        }
        const meta = JSON.stringify({ name: file.name, type: file.type || "application/octet-stream" });
        const blob = await seal(rawKey, meta, new Uint8Array(await file.arrayBuffer()));
        data.set(field.field, blob, "sealed-file.sealed");
      }

      const next = data.get("redirect");
      const answered = await fetch(action, {
        method: "POST",
        body: data,
        headers: { "Publr-Request": "1" },
        credentials: "same-origin",
      });
      if (!answered.ok) {
        showProblem(form, await answered.json().catch(() => null));
        return;
      }

      offerKey(form, rawKey, typeof next === "string" ? next : null);
    } catch (error) {
      showProblem(form, { message: "It was not sent: " + error.message });
    } finally {
      delete form.dataset.publrSending;
    }
  });

  window.PublrVault = { seal, open, sealRecord, openRecord, keyFrom, holderOf, hex };
})();
