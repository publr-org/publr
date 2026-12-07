// `secret.key` encrypted by passkeys: Settings › Security › Encryption key adds them (a new
// passkey with the PRF extension, then its PRF answer to a fresh salt), and Reveal, on a
// record's bar or in the account menu, asks any of the site's passkeys for its answer to its
// own salt (`encryption.decrypt`). The answer is posted to the server, which wraps or
// unwraps the key with it. Core's script: a plugin never puts one here.

const bytes = (text) => {
  const plain = text.replace(/-/g, "+").replace(/_/g, "/");
  const padded = plain + "=".repeat((4 - (plain.length % 4)) % 4);
  return Uint8Array.from(atob(padded), (char) => char.charCodeAt(0));
};

const text = (buffer) => {
  const view = new Uint8Array(buffer);
  let binary = "";
  for (const byte of view) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};

const random = (length) => crypto.getRandomValues(new Uint8Array(length));

// A hidden field of the form, made when the form does not carry it (the Reveal button on a
// record's sealing bar posts only its token).
const field = (form, name) => {
  let input = form.querySelector(`input[name="${name}"]`);
  if (!input) {
    input = document.createElement("input");
    input.type = "hidden";
    input.name = name;
    input.value = "";
    form.append(input);
  }
  return input;
};

const say = (form, message) => {
  const notice = form.querySelector("[data-site-key-says]");
  if (notice) notice.textContent = message;
};

// The browser's own words: NotAllowedError covers a closed prompt and a passkey that does
// not match alike, so its message is what tells them apart.
// What went wrong, in full, for the console: the page says it in a few words.
const logged = (what, detail) => console.warn(`Publr passkey: ${what}`, detail);

const why = (error) => {
  logged("the browser refused", error);
  return "The passkey could not be used. Try again.";
};

// A new passkey kept by the browser, then its PRF answer for a new salt.
const add = async (form) => {
  const salt = random(32);
  const created = await navigator.credentials.create({
    publicKey: {
      rp: { name: "Publr site key" },
      user: { id: random(16), name: `site-key@${location.hostname}`, displayName: `Site key, ${location.hostname}` },
      challenge: random(32),
      pubKeyCredParams: [
        { type: "public-key", alg: -7 },
        { type: "public-key", alg: -257 },
      ],
      authenticatorSelection: { residentKey: "required", userVerification: "required" },
      extensions: { prf: { eval: { first: salt } } },
    },
  });
  if (!created) return;
  const atCreation = JSON.stringify(created.getClientExtensionResults().prf || null);
  // Always used once, exactly as "Open with passkey" will use it after a restart: a passkey
  // that answers only at creation (or not at all) is refused before secret.key changes.
  say(form, "Passkey made. Now use it once to check it can open the key.");
  let asked;
  try {
    asked = await navigator.credentials.get({
      publicKey: {
        challenge: random(32),
        allowCredentials: [{ type: "public-key", id: created.rawId }],
        userVerification: "required",
        extensions: { prf: { eval: { first: salt } } },
      },
    });
  } catch (error) {
    why(error);
    say(form, "This passkey cannot open the key, so nothing changed.");
    return;
  }
  const answer = asked && asked.getClientExtensionResults().prf;
  if (!answer || !answer.results || !answer.results.first) {
    const kept = created.authenticatorAttachment || "unknown";
    const used = JSON.stringify(answer || null);
    logged("no PRF answer", { kept, atCreation, used });
    say(form, "This passkey cannot open the key, so nothing changed.");
    return;
  }
  field(form, "credential_id").value = text(created.rawId);
  field(form, "salt").value = text(salt);
  field(form, "prf").value = text(answer.results.first);
  form.submit();
};

// Any of the site's passkeys, asked for its answer to its own salt.
const open = async (form) => {
  const passkeys = JSON.parse(form.dataset.passkeys || "[]");
  // One passkey: asked exactly as when it was added (`eval`), which a phone answers; more
  // than one: a salt per passkey (`evalByCredential`).
  let prf;
  if (passkeys.length === 1) {
    prf = { eval: { first: bytes(passkeys[0].salt) } };
  } else {
    const byCredential = {};
    for (const passkey of passkeys) byCredential[passkey.id] = { first: bytes(passkey.salt) };
    prf = { evalByCredential: byCredential };
  }
  const asked = await navigator.credentials.get({
    publicKey: {
      challenge: random(32),
      allowCredentials: passkeys.map((passkey) => ({ type: "public-key", id: bytes(passkey.id) })),
      userVerification: "required",
      extensions: { prf },
    },
  });
  if (!asked) return;
  const answer = asked.getClientExtensionResults().prf;
  if (!answer || !answer.results || !answer.results.first) {
    logged("no PRF answer when opening", answer); say(form, "The passkey could not be used. Try again.");
    return;
  }
  field(form, "credential_id").value = text(asked.rawId);
  field(form, "prf").value = text(answer.results.first);
  form.submit();
};

// One listener on the document: forms drawn again in the browser (a record's bars) keep
// working. Loaded once, however many forms on the page ask for it.
if (!window.publrSiteKey) {
  window.publrSiteKey = true;
  document.addEventListener("submit", async (event) => {
    const form = event.target.closest && event.target.closest("form[data-site-key]");
    if (!form) return;
    if (field(form, "prf").value !== "") return;
    event.preventDefault();
    if (!window.PublicKeyCredential) {
      say(form, "This browser has no passkeys.");
      return;
    }
    say(form, "");
    try {
      await (form.dataset.siteKey === "add" ? add(form) : open(form));
    } catch (error) {
      say(form, why(error));
    }
  });
}
