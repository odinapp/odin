// The front page: sends files (send.js), opens a pasted link or typed words, and shows the current free limit.
import { setFreeMax, startSender } from './send.js';

/**
 * Where to open what someone pasted: always a path on this site that starts with /d/, with the secret in
 * the fragment so it is never sent to the server. Null when there is nothing to open.
 */
export function receivePath(text) {
  const t = String(text ?? '')
    .replace(/%23/gi, '#')
    .trim();
  const link = /\/d\/\S*/i.exec(t);
  if (link) return link[0];
  const code = /\b([0-9A-Za-z]{8})((?:[-\s][0-9A-Za-z]{4}){5})\b/.exec(t);
  if (code) return `/d/${code[1]}#${code[2].replace(/[-\s]/g, '')}`;
  const words = t.toLowerCase().match(/[a-z]+/g);
  return words ? `/d/#${words.join('-')}` : null;
}

/** "1 GB", "500 MB". Null for anything that is not a sensible size. */
export function limitLabel(bytes) {
  if (!Number.isSafeInteger(bytes) || bytes < 1024 ** 2) return null;
  return bytes >= 1024 ** 3 ? `${+(bytes / 1024 ** 3).toFixed(1)} GB` : `${Math.floor(bytes / 1024 ** 2)} MB`;
}

/** The 3D box behind the page (scene/scene.js). Without it the page is the same, minus the space kept for the box. */
async function startScene() {
  try {
    if (navigator.connection?.saveData) throw new Error('saving data');
    const { start } = await import('./scene.js');
    await start(document.getElementById('stage'));
  } catch {
    document.documentElement.classList.add('no-gl');
  }
}

/**
 * Whether Cloudflare's /cdn-cgi/trace says the visitor is in a country where the App Store doesn't have Odin.
 * Keep the list the same as the app's availability in App Store Connect.
 */
export function noAppStore(trace) {
  return typeof trace === 'string' && /^loc=(CN|FR)$/m.test(trace);
}

/** Front-page hashes other than the page's own #receive carry words or a secret for /d/. */
export function hashRedirect(hash) {
  return typeof hash === 'string' && hash.length > 1 && hash !== '#receive' ? `/d/${hash}` : null;
}

/** Wires the "I have 5 words" dialog and both open-by-code forms, including cleanup on Back navigation. */
export function wireWordsForms(doc = document, win = globalThis, navigate = (path) => location.assign(path)) {
  const forms = [...doc.querySelectorAll('.open-form')];
  const clearForm = (form, clearValue = false) => {
    const input = form.querySelector('input');
    const status = form.querySelector('[role="status"]');
    if (clearValue && input) input.value = '';
    input?.removeAttribute('aria-invalid');
    if (status) status.textContent = '';
  };

  for (const form of forms) {
    const input = form.querySelector('input');
    const status = form.querySelector('[role="status"]');
    input.addEventListener('input', () => clearForm(form));
    form.addEventListener('submit', (ev) => {
      ev.preventDefault();
      const path = receivePath(input.value);
      if (path) {
        clearForm(form);
        navigate(path);
      } else {
        input.setAttribute('aria-invalid', 'true');
        status.textContent = 'Paste the link or type the 5 words first.';
        input.focus();
      }
    });
  }

  const box = doc.getElementById('words-box');
  const openBtn = doc.getElementById('words-open');
  const closeBtn = doc.getElementById('words-close');
  let silentClose = false;
  let backdropDown = false;

  if (box && openBtn && typeof box.showModal === 'function') {
    const boxForm = box.querySelector('.open-form');
    const boxInput = box.querySelector('input');
    openBtn.setAttribute('role', 'button');
    openBtn.setAttribute('aria-haspopup', 'dialog');
    openBtn.setAttribute('aria-controls', box.id);

    const openBox = (ev) => {
      ev.preventDefault();
      if (boxForm) clearForm(boxForm);
      if (!box.open) box.showModal();
      boxInput?.focus();
    };
    const isOutside = (ev) => {
      const r = box.getBoundingClientRect?.();
      if (!r || (r.width === 0 && r.height === 0)) return true;
      return ev.clientX < r.left || ev.clientX > r.right || ev.clientY < r.top || ev.clientY > r.bottom;
    };

    openBtn.addEventListener('click', openBox);
    openBtn.addEventListener('keydown', (ev) => {
      if (ev.key === ' ') openBox(ev);
    });
    closeBtn?.addEventListener('click', () => box.close());
    box.addEventListener('pointerdown', (ev) => {
      backdropDown = ev.target === box && isOutside(ev);
    });
    box.addEventListener('click', (ev) => {
      if (backdropDown && ev.target === box && isOutside(ev)) box.close();
      backdropDown = false;
    });
    box.addEventListener('close', () => {
      backdropDown = false;
      if (!silentClose) openBtn.focus({ preventScroll: true });
    });
  }

  const resetOnLeave = () => {
    if (box?.open) {
      silentClose = true;
      try {
        box.close();
      } finally {
        silentClose = false;
      }
    }
    for (const form of forms) clearForm(form, true);
  };
  win.addEventListener('pagehide', resetOnLeave);
  win.addEventListener('pageshow', (ev) => {
    if (ev?.persisted) resetOnLeave();
  });
}

/** Hides the App Store links when Cloudflare's /cdn-cgi/trace puts the visitor in France or China. */
export async function applyAppStoreAvailability(doc = document, load = fetch) {
  try {
    const r = await load('/cdn-cgi/trace');
    if (!r?.ok) return false;
    const trace = await r.text();
    if (!noAppStore(trace)) return false;
    for (const el of doc.querySelectorAll('.app-store, a[href^="https://apps.apple.com/"]')) el.hidden = true;
    const note = doc.getElementById('no-app-store');
    if (note) note.hidden = false;
    return true;
  } catch {
    return false;
  }
}

function main() {
  // Old bookmarks and hand-typed links can carry the words on the front page. #receive is the page's own link.
  const redirect = hashRedirect(location.hash);
  if (redirect) {
    location.replace(redirect);
    return;
  }
  addEventListener('hashchange', () => {
    const to = hashRedirect(location.hash);
    if (to) location.replace(to);
  });
  wireWordsForms();
  startSender();
  startScene();
  fetch('/api/v3/config')
    .then((r) => r.json())
    .then((c) => {
      setFreeMax(c?.tiers?.free?.maxBytes);
      const label = limitLabel(c?.tiers?.free?.maxBytes);
      if (label) document.getElementById('free-max').textContent = label;
    })
    .catch(() => {});
  applyAppStoreAvailability();
}

if (typeof document !== 'undefined') main();
