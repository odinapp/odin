// The front page: sends files (send.js), opens a pasted link or typed words, and shows the current free limit.
import { setFreeMax, setOneDownload, startSender } from './send.js';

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
  return /^loc=(CN|FR)$/m.test(trace);
}

/** Front-page hashes other than the page's own #receive carry words or a secret for /d/. */
export function hashRedirect(hash) {
  return typeof hash === 'string' && hash.length > 1 && hash !== '#receive' ? `/d/${hash}` : null;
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
  const box = document.getElementById('words-box');
  for (const form of document.querySelectorAll('.open-form')) {
    form.addEventListener('submit', (ev) => {
      ev.preventDefault();
      const path = receivePath(form.querySelector('input').value);
      form.querySelector('[role="status"]').textContent = path ? '' : 'Paste the link or type the 5 words first.';
      if (!path) return;
      if (box.open) box.close(); // The back button brings the page back as it was left.
      location.assign(path);
    });
  }
  document.getElementById('words-open').addEventListener('click', (ev) => {
    if (!box.showModal) return; // An old browser follows the link to the form at the end of the page.
    ev.preventDefault();
    box.showModal();
  });
  document.getElementById('words-close').addEventListener('click', () => box.close());
  // The form fills the box, so a press on the box itself is outside it. Selecting text can start inside and end outside.
  let pressed = null;
  box.addEventListener('pointerdown', (ev) => (pressed = ev.target));
  box.addEventListener('click', (ev) => {
    if (ev.target === box && pressed === box) box.close();
  });
  startSender();
  startScene();
  fetch('/api/v3/config')
    .then((r) => r.json())
    .then((c) => {
      setFreeMax(c?.tiers?.free?.maxBytes);
      setOneDownload(c?.oneDownload === true);
      const label = limitLabel(c?.tiers?.free?.maxBytes);
      if (label) document.getElementById('free-max').textContent = label;
    })
    .catch(() => {});
  fetch('/cdn-cgi/trace')
    .then((r) => r.text())
    .then((trace) => {
      if (!noAppStore(trace)) return;
      for (const el of document.querySelectorAll('.app-store, a[href^="https://apps.apple.com/"]')) el.hidden = true;
      document.getElementById('no-app-store').hidden = false;
    })
    .catch(() => {});
}

if (typeof document !== 'undefined') main();
