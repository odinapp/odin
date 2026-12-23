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

function main() {
  // Old bookmarks and hand-typed links can carry the words on the front page.
  if (location.hash.length > 1) {
    location.replace(`/d/${location.hash}`);
    return;
  }
  document.getElementById('receive-form').addEventListener('submit', (ev) => {
    ev.preventDefault();
    const path = receivePath(document.getElementById('receive-code').value);
    if (path) location.assign(path);
    else document.getElementById('receive-status').textContent = 'Paste the link or type the 5 words first.';
  });
  startSender();
  fetch('/api/v3/config')
    .then((r) => r.json())
    .then((c) => {
      setFreeMax(c?.tiers?.free?.maxBytes);
      const label = limitLabel(c?.tiers?.free?.maxBytes);
      if (label) document.getElementById('free-max').textContent = label;
    })
    .catch(() => {});
}

if (typeof document !== 'undefined') main();
