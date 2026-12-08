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

  // ---- People's keys, and vaults a plugin opens for something (a chat's conversation) ----
  // Each person has a key pair made here: the public half kept by the site in clear, the
  // private half kept in this browser alone, never sent. A vault
  // opened for something has a random key, wrapped for each member's public key (ECDH P-256
  // with a key made for the wrap, HKDF-SHA-256, AES-256-GCM): eph public (65) | nonce | sealed.
  const b64 = (bytes) => {
    let text = "";
    for (const byte of new Uint8Array(bytes)) text += String.fromCharCode(byte);
    return btoa(text);
  };
  const unb64 = (text) => Uint8Array.from(atob(text), (c) => c.charCodeAt(0));
  const ecdh = { name: "ECDH", namedCurve: "P-256" };
  let session = null;
  let myPrivate = null;
  let myPublic = null;
  let myKeyId = "";
  // A key's id: the first 16 bytes of the SHA-256 of its base64 text, hex (the server's).
  const keyIdOf = async (publicKey) =>
    hex(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(publicKey)))).slice(0, 32);
  const opened = new Map();
  const rolesOpened = new Map();

  async function api(name, input, write) {
    if (!session) {
      session = await (await fetch("/api/auth/session", { credentials: "same-origin" })).json();
    }
    const answer = write
      ? await fetch(`/api/${name}`, {
          method: "POST",
          credentials: "same-origin",
          headers: { "Content-Type": "application/json", "X-Csrf-Token": session.csrf || "" },
          body: JSON.stringify(input),
        })
      : await fetch(`/api/${name}?${new URLSearchParams(input)}`, { credentials: "same-origin" });
    const body = await answer.json().catch(() => ({}));
    if (!answer.ok) throw new Error(body.message || body.error || `${name} was refused`);
    return body.result;
  }

  async function hkdfKey(secret, salt, info) {
    const base = await crypto.subtle.importKey("raw", secret, "HKDF", false, ["deriveKey"]);
    return crypto.subtle.deriveKey(
      { name: "HKDF", hash: "SHA-256", salt, info: new TextEncoder().encode(info) },
      base, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
  }

  // This browser's own keys, kept in its database: the private key cannot be taken out of it.
  function store(mode, work) {
    return new Promise((resolve, reject) => {
      const opening = indexedDB.open("publr-vault", 1);
      opening.onupgradeneeded = () => opening.result.createObjectStore("keys");
      opening.onerror = () => reject(opening.error);
      opening.onsuccess = () => {
        const asked = work(opening.result.transaction("keys", mode).objectStore("keys"));
        asked.onsuccess = () => resolve(asked.result);
        asked.onerror = () => reject(asked.error);
      };
    });
  }
  const keptHere = (user) => store("readonly", (keys) => keys.get(location.host + "/" + user));
  const keepHere = (user, key) => store("readwrite", (keys) => keys.put(key, location.host + "/" + user));

  // Makes this person's key pair in this browser and keeps its public half on the site. The
  // private half never leaves this browser.
  async function makeMyKey() {
    const pair = await crypto.subtle.generateKey(ecdh, false, ["deriveBits"]);
    const publicKey = b64(await crypto.subtle.exportKey("raw", pair.publicKey));
    await keepHere(session.user_id, { privateKey: pair.privateKey, publicKey });
    myPublic = publicKey;
    myKeyId = (await api("vault.set_my_key", { public_key: publicKey }, true)).key;
    myPrivate = pair.privateKey;
    return myPrivate;
  }

  // This person's private key, from this browser; made the first time. Each browser has its
  // own, kept beside the others: a vault is opened for this one by the next member's browser
  // that opens it (`waiting`), theirs included.
  async function myKey() {
    if (myPrivate) return myPrivate;
    const kept = await api("vault.my_key", {});
    if (!session.user_id) throw new Error("Sign in first.");
    const here = await keptHere(session.user_id);
    const known = here && kept.keys.find((key) => key.public_key === here.publicKey);
    if (known) {
      myPrivate = here.privateKey;
      myPublic = here.publicKey;
      myKeyId = known.key;
      return myPrivate;
    }
    return makeMyKey();
  }

  async function wrapFor(publicKey, rawKey) {
    const theirs = await crypto.subtle.importKey("raw", unb64(publicKey), ecdh, false, []);
    const once = await crypto.subtle.generateKey(ecdh, true, ["deriveBits"]);
    const shared = await crypto.subtle.deriveBits({ name: "ECDH", public: theirs }, once.privateKey, 256);
    const sent = new Uint8Array(await crypto.subtle.exportKey("raw", once.publicKey));
    const nonce = crypto.getRandomValues(new Uint8Array(12));
    const sealed = await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce },
      await hkdfKey(shared, sent, "publr vault key"), rawKey);
    return b64(new Uint8Array([...sent, ...nonce, ...new Uint8Array(sealed)]));
  }

  const unwrap = async (wrapped) => unwrapWith(await myKey(), wrapped);

  async function unwrapWith(privateKey, wrapped) {
    const bytes = unb64(wrapped);
    const sent = bytes.subarray(0, 65);
    const theirs = await crypto.subtle.importKey("raw", sent, ecdh, false, []);
    const shared = await crypto.subtle.deriveBits({ name: "ECDH", public: theirs }, privateKey, 256);
    return new Uint8Array(await crypto.subtle.decrypt({ name: "AES-GCM", iv: bytes.subarray(65, 77) },
      await hkdfKey(shared, sent, "publr vault key"), bytes.subarray(77)));
  }

  // This person's keys, one per browser, the one this browser holds marked `here`; and one
  // forgotten, for a page of their account to offer.
  async function myKeys() {
    await myKey();
    return (await api("vault.my_key", {})).keys.map((key) => ({ ...key, here: key.key === myKeyId }));
  }
  const forgetKey = (key) => api("vault.forget_my_key", { key }, true);

  // Roles holding vaults: a role has a key pair of its own, its private half wrapped for
  // each person holding the role. A vault naming the role has its key wrapped for the role
  // too, so whoever holds the role opens it.
  const roleKeys = async (vault) => {
    await myKey();
    return api("vault.role_keys", vault ? { vault, key: myKeyId } : { key: myKeyId });
  };

  async function roleKey(entry) {
    if (rolesOpened.has(entry.role)) return rolesOpened.get(entry.role);
    if (!entry.wrapped) throw new Error(`You hold no copy of the key of ${entry.role} yet.`);
    const raw = await unwrap(entry.wrapped);
    const privateKey = await crypto.subtle.importKey("pkcs8", raw, ecdh, false, ["deriveBits"]);
    const found = { privateKey, raw };
    rolesOpened.set(entry.role, found);
    return found;
  }

  async function makeRoleKey(role) {
    await myKey();
    const pair = await crypto.subtle.generateKey(ecdh, true, ["deriveBits"]);
    const raw = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey));
    const publicKey = b64(await crypto.subtle.exportKey("raw", pair.publicKey));
    await api("vault.set_role_key", {
      role, public_key: publicKey, wrapped: await wrapFor(myPublic, raw), key: myKeyId,
    }, true);
  }

  // A new key for a role someone no longer holds: every vault it holds sealed again for the
  // new key, up to 500 a step, and copies for everyone holding the role now. Until the last
  // step everything opens with the old key; a replacement another browser started is carried
  // on with its new key. The old key opens nothing after.
  async function rotateRole(entry) {
    const old = await roleKey(entry);
    let held = await api("vault.role_vaults", { role: entry.role, limit: 500 });
    let publicKey = held.next_public_key;
    let copies = [];
    if (!publicKey) {
      const pair = await crypto.subtle.generateKey(ecdh, true, ["deriveBits"]);
      const raw = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey));
      publicKey = b64(await crypto.subtle.exportKey("raw", pair.publicKey));
      for (const next of held.holders) copies.push({ user: next.user, key: next.key, wrapped: await wrapFor(next.public_key, raw) });
    }
    for (let steps = 0; steps < 10000; steps++) {
      const vaults = [];
      for (const sealed of held.vaults) {
        const vaultKey = await unwrapWith(old.privateKey, sealed.wrapped);
        vaults.push({ vault: sealed.vault, instance: sealed.instance, wrapped: await wrapFor(publicKey, vaultKey) });
      }
      const step = await api("vault.rotate_role", { role: entry.role, public_key: publicKey, copies, vaults }, true);
      copies = [];
      if (step.done) break;
      held = await api("vault.role_vaults", { role: entry.role, limit: 500 });
    }
    rolesOpened.delete(entry.role);
  }

  // For each role this person holds: its key made if nobody has yet, and a copy given to
  // everyone else holding it who has none. Run where they work (the admin), so people given
  // a role since are let in without anyone doing anything.
  async function serveRoles() {
    await myKey();
    let answer = await roleKeys();
    const missing = answer.roles.filter((entry) => entry.holds && (!entry.public_key || entry.orphaned));
    for (const entry of missing) await makeRoleKey(entry.role).catch(() => {});
    if (missing.length > 0) answer = await roleKeys();
    const rotating = answer.roles.filter((entry) => (entry.rotate || entry.rotating) && entry.wrapped);
    for (const entry of rotating) await rotateRole(entry).catch(() => {});
    if (rotating.length > 0) answer = await roleKeys();
    for (const entry of answer.roles) {
      const people = answer.waiting.filter((next) => next.role === entry.role);
      if (people.length === 0 || !entry.wrapped) continue;
      const { raw } = await roleKey(entry);
      const wraps = [];
      for (const next of people) wraps.push({ user: next.user, key: next.key, wrapped: await wrapFor(next.public_key, raw) });
      await api("vault.let_in_role", { role: entry.role, wraps }, true);
    }
  }

  // Lets `users` into a vault: the key wrapped for each one's public key. A vault with no
  // members yet gets a new key, this person among those let in; anyone not signed in here
  // since has no key yet and is let in later, by a member, once they have one.
  async function letIn(vault, instance, users) {
    await myKey();
    let rawKey = opened.get(`${vault}/${instance}`);
    let everyone = users;
    let fresh = false;
    if (!rawKey) {
      try {
        rawKey = await openVault(vault, instance);
      } catch (error) {
        // Only a vault nobody holds yet is made here; one this browser is not let into yet
        // keeps its key, so what was sealed with it still opens.
        if (!error.unheld) throw error;
        rawKey = crypto.getRandomValues(new Uint8Array(32));
        everyone = [session.user_id, ...users.filter((user) => user !== session.user_id)];
        fresh = true;
      }
    }
    const keys = (await api("vault.public_keys", { users: JSON.stringify(everyone) })).keys;
    const missing = everyone.filter((user) => !keys.some((key) => key.user === user));
    if (missing.length > 0 && !fresh) throw new Error("Someone here has not made their key yet; they make it the first time they sign in.");
    const wraps = [];
    for (const key of keys) wraps.push({ user: key.user, key: key.key, wrapped: await wrapFor(key.public_key, rawKey) });
    // The vault is held by the roles it names too, sealed for each role's current key: a
    // new vault needs every one; an older one is sealed again for a role whose key changed.
    for (const entry of (await roleKeys(vault)).roles) {
      if (!entry.public_key) {
        if (fresh) throw new Error(`Nobody holding ${entry.role} has signed in yet, so nothing can be sent to them. Try again later.`);
        continue;
      }
      wraps.push({ role: entry.role, wrapped: await wrapFor(entry.public_key, rawKey) });
    }
    if (wraps.length === 0) return rawKey;
    await api("vault.let_in", { vault, instance, wraps, holder: hex(await holderOf(rawKey)) }, true);
    opened.set(`${vault}/${instance}`, rawKey);
    return rawKey;
  }

  // Lets in members' browsers the vault is not wrapped for yet (`waiting`), with its key.
  async function letInWaiting(vault, instance, rawKey, waiting) {
    if (!waiting || waiting.length === 0) return;
    const wraps = [];
    for (const next of waiting) wraps.push({ user: next.user, key: next.key, wrapped: await wrapFor(next.public_key, rawKey) });
    await api("vault.let_in", { vault, instance, wraps }, true).catch(() => {});
  }
  const servedAt = new Map();

  // The vault's key, unwrapped with this person's key. While a page keeps it open, every few
  // seconds it lets in members' browsers that have none yet (a member signing in elsewhere).
  async function openVault(vault, instance) {
    const known = opened.get(`${vault}/${instance}`);
    if (known) {
      const at = servedAt.get(`${vault}/${instance}`) || 0;
      if (Date.now() - at > 5000) {
        servedAt.set(`${vault}/${instance}`, Date.now());
        api("vault.members", { vault, instance, key: myKeyId })
          .then((held) => letInWaiting(vault, instance, known, held.waiting))
          .catch(() => {});
      }
      return known;
    }
    await myKey();
    let held;
    try {
      held = await api("vault.members", { vault, instance, key: myKeyId });
    } catch (error) {
      // Nobody holds it, or not this person: either way it is not theirs to open yet.
      error.unheld = true;
      throw error;
    }
    let rawKey;
    if (held.wrapped) {
      rawKey = await unwrap(held.wrapped);
    } else if (held.role) {
      // Held by a role: the role's key, opened with this person's, opens the vault's.
      const entry = (await roleKeys()).roles.find((found) => found.role === held.role);
      if (!entry) throw new Error("This vault is not yours to open.");
      rawKey = await unwrapWith((await roleKey(entry)).privateKey, held.role_wrapped);
    } else {
      throw new Error("This browser is not let in yet: it is, the next time you or someone else in it opens it on a browser that is.");
    }
    // Members' browsers not let in yet (theirs, or this person's other ones) are let in now.
    await letInWaiting(vault, instance, rawKey, held.waiting);
    servedAt.set(`${vault}/${instance}`, Date.now());
    opened.set(`${vault}/${instance}`, rawKey);
    return rawKey;
  }

  // Everything sealed with a vault's key, opened: records, newest first.
  async function openAll(base, rawKey) {
    const holder = hex(await holderOf(rawKey));
    const answer = await fetch(`${base}_app/vault/records?holder=${holder}`, { credentials: "same-origin" });
    const records = answer.ok ? await answer.json() : [];
    const out = [];
    for (const held of records) {
      const fields = await openRecord(rawKey, held.described.type, unb64(held.sealed));
      out.push({ id: held.id, title: held.title, created_at: held.created_at, fields });
    }
    return out;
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

  // The key a form was given back (`<input data-publr-key>`, pasted text or the key's file):
  // null when none was, false when what was given is no key.
  async function keptKeyOf(form) {
    const input = form.querySelector("[data-publr-key]");
    if (!input) return null;
    if (input.type === "file") {
      const file = input.files && input.files[0];
      if (!file) return null;
      return (await keyFrom(file)) || false;
    }
    const text = input.value.trim();
    if (text === "") return null;
    return unhex(text.split(/\s+/).find((word) => /^[0-9a-f]{64}$/i.test(word)) || "") || false;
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
      // A form for a vault a plugin opened (a chat's conversation) seals with its key; one
      // given a key its sender kept (`data-publr-key`) seals into the same vault as before,
      // and offers no new key.
      const intoVault = form.dataset.publrVault && form.dataset.publrInstance;
      const keptKey = await keptKeyOf(form);
      if (keptKey === false) {
        showProblem(form, { message: "That is not a key: paste the one you kept, or the file it came in, or leave it empty." });
        return;
      }
      const rawKey = intoVault
        ? await openVault(form.dataset.publrVault, form.dataset.publrInstance)
        : keptKey || crypto.getRandomValues(new Uint8Array(32));
      for (const input of form.querySelectorAll("[data-publr-key]")) data.delete(input.name);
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

      if (intoVault || keptKey) {
        form.reset();
        form.dispatchEvent(new CustomEvent("publr:sent", { bubbles: true }));
        return;
      }

      offerKey(form, rawKey, typeof next === "string" ? next : null);
    } catch (error) {
      showProblem(form, { message: "It was not sent: " + error.message });
    } finally {
      delete form.dataset.publrSending;
    }
  });

  window.PublrVault = {
    seal, open, sealRecord, openRecord, keyFrom, holderOf, hex,
    myKey, letIn, openVault, openAll, serveRoles, myKeys, forgetKey,
  };

  // The admin includes this with `data-serve-roles`: each person's key is made where they
  // work, and the roles they hold serve the others.
  if (document.currentScript && document.currentScript.dataset.serveRoles !== undefined) {
    serveRoles().catch(() => {});
  }
})();
