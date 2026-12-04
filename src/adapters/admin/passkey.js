// The passkey prompt on `/auth/<provider>`: the form carries the options the provider's
// plugin gave (`data-options`, binary values base64url) and the mode (`data-passkey`:
// `get` signs in, `create` adds one), and a notice for each way it fails, hidden until it
// does (`data-passkey-says`). Submitting asks the browser, then posts its answer
// as `code`, binary values base64url again. Core's script: a plugin never puts one here.

const form = document.querySelector("form[data-passkey]");

const bytes = (text) => {
  const plain = text.replace(/-/g, "+").replace(/_/g, "/");
  const padded = plain + "=".repeat((4 - (plain.length % 4)) % 4);
  return Uint8Array.from(atob(padded), (char) => char.charCodeAt(0));
};

const text = (buffer) => {
  if (!buffer) return "";
  const view = new Uint8Array(buffer);
  let binary = "";
  for (const byte of view) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};

const options = (mode, given) => {
  const publicKey = { ...given, challenge: bytes(given.challenge) };
  if (mode === "create" && given.user) {
    publicKey.user = { ...given.user, id: bytes(given.user.id) };
  }
  for (const list of ["allowCredentials", "excludeCredentials"]) {
    if (Array.isArray(given[list])) {
      publicKey[list] = given[list].map((one) => ({ ...one, id: bytes(one.id) }));
    }
  }
  return publicKey;
};

const answer = (mode, credential) => {
  const response = credential.response;
  const common = {
    id: credential.id,
    client_data: text(response.clientDataJSON),
  };
  if (mode === "create") {
    return {
      ...common,
      authenticator_data: text(response.getAuthenticatorData()),
      public_key: text(response.getPublicKey()),
      algorithm: response.getPublicKeyAlgorithm(),
    };
  }
  return {
    ...common,
    authenticator_data: text(response.authenticatorData),
    signature: text(response.signature),
    user_handle: text(response.userHandle),
  };
};

// One of the page's notices shown, the others hidden: `unsupported`, `closed`, `failed`.
const say = (which) => {
  for (const notice of form.querySelectorAll("[data-passkey-says]")) {
    notice.hidden = notice.dataset.passkeySays !== which;
  }
};

if (form) {
  form.addEventListener("submit", async (event) => {
    if (form.elements.code.value !== "") return;
    event.preventDefault();
    const mode = form.dataset.passkey === "create" ? "create" : "get";
    if (!window.PublicKeyCredential) {
      say("unsupported");
      return;
    }
    try {
      const publicKey = options(mode, JSON.parse(form.dataset.options));
      const credential = await navigator.credentials[mode]({ publicKey });
      if (!credential) return;
      form.elements.code.value = JSON.stringify(answer(mode, credential));
      form.submit();
    } catch (error) {
      say(error && error.name === "NotAllowedError" ? "closed" : "failed");
    }
  });
}
