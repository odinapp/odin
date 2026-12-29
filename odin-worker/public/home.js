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
  document.getElementById('receive-form').addEventListener('submit', (ev) => {
    ev.preventDefault();
    const path = receivePath(document.getElementById('receive-code').value);
    if (path) location.assign(path);
    else document.getElementById('receive-status').textContent = 'Paste the link or type the 5 words first.';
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
}

if (typeof document !== 'undefined') main();
