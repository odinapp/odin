import { describe, it, expect } from 'vitest';
import { SELF } from 'cloudflare:test';
import { applyAppStoreAvailability, noAppStore, wireWordsForms } from '../../public/home.js';
import playListing from '../../../metadata/play/en-US/full_description.txt?raw';

const page = async () => (await SELF.fetch('https://odin.test/')).text();

type Listener = (ev: Record<string, unknown>) => void;

class FakeEl {
  id: string;
  value = '';
  textContent = '';
  hidden = false;
  open = false;
  attrs = new Map<string, string>();
  listeners = new Map<string, Listener[]>();
  focusCalls: unknown[] = [];
  children: Record<string, FakeEl> = {};
  rect = { left: 100, right: 620, top: 84, bottom: 300, width: 520, height: 216 };
  showModal?: () => void;

  constructor(id = '', withModal = false) {
    this.id = id;
    if (withModal) {
      this.showModal = () => {
        if (this.open) throw new Error('InvalidStateError');
        this.open = true;
      };
    }
  }
  addEventListener(type: string, fn: Listener) {
    const list = this.listeners.get(type) ?? [];
    list.push(fn);
    this.listeners.set(type, list);
  }
  dispatch(type: string, ev: Record<string, unknown> = {}) {
    let prevented = false;
    const event = { target: this, preventDefault: () => void (prevented = true), ...ev };
    for (const fn of this.listeners.get(type) ?? []) fn(event);
    return { prevented, event };
  }
  setAttribute(name: string, value: string) {
    this.attrs.set(name, value);
  }
  removeAttribute(name: string) {
    this.attrs.delete(name);
  }
  getAttribute(name: string) {
    return this.attrs.get(name) ?? null;
  }
  focus(opts?: unknown) {
    this.focusCalls.push(opts ?? true);
  }
  querySelector(sel: string) {
    return this.children[sel] ?? null;
  }
  getBoundingClientRect() {
    return this.rect;
  }
  close() {
    if (!this.open) return;
    this.open = false;
    this.dispatch('close');
  }
}

function makeFrontPageDom(withModal = true) {
  const receiveInput = new FakeEl('receive-code');
  const receiveStatus = new FakeEl('receive-status');
  const receiveForm = new FakeEl();
  receiveForm.children = { input: receiveInput, '[role="status"]': receiveStatus };

  const wordsInput = new FakeEl('words-code');
  const wordsStatus = new FakeEl('words-status');
  const wordsForm = new FakeEl();
  wordsForm.children = { input: wordsInput, '[role="status"]': wordsStatus };

  const wordsBox = new FakeEl('words-box', withModal);
  wordsBox.children = { '.open-form': wordsForm, input: wordsInput };
  const wordsOpen = new FakeEl('words-open');
  const wordsClose = new FakeEl('words-close');

  const appStoreItems = [new FakeEl('ios-hero'), new FakeEl('ios-over'), new FakeEl('ios-copy-1'), new FakeEl('ios-copy-2')];
  const noAppStoreNote = new FakeEl('no-app-store');
  noAppStoreNote.hidden = true;

  const byId: Record<string, FakeEl> = {
    'words-box': wordsBox,
    'words-open': wordsOpen,
    'words-close': wordsClose,
    'no-app-store': noAppStoreNote,
  };
  const doc = {
    querySelectorAll(sel: string) {
      if (sel === '.open-form') return [receiveForm, wordsForm];
      if (sel === '.app-store, a[href^="https://apps.apple.com/"]') return appStoreItems;
      return [];
    },
    getElementById(id: string) {
      return byId[id] ?? null;
    },
  };
  const win = new FakeEl('window');
  return {
    doc,
    win,
    receiveForm,
    receiveInput,
    receiveStatus,
    wordsForm,
    wordsInput,
    wordsStatus,
    wordsBox,
    wordsOpen,
    wordsClose,
    appStoreItems,
    noAppStoreNote,
  };
}

describe('front page', () => {
  it('shows the same Pro prices as the store listing', async () => {
    const html = await page();
    const prices = playListing.match(/\$\d+\.\d\d a (?:year|month)/g);
    expect(prices).toEqual(['$29.99 a year', '$4.99 a month']);
    for (const price of prices!) expect(html).toContain(price);
    expect(html).toContain('7-day free trial for new subscribers');
    expect(html).toContain('Prices vary by country.');
  });

  it('opens a box for the 5 words from the header, and still works as a link without it', async () => {
    const html = await page();
    expect(html).toMatch(/<header>[\s\S]*<a id="words-open"[^>]* href="#receive">I have 5 words<\/a>[\s\S]*<\/header>/);
    expect(html).toContain('<section id="receive"');
    const forms = html.match(/<form class="open-form">[\s\S]*?<\/form>/g)!;
    expect(forms).toHaveLength(2);
    for (const form of forms) {
      expect(form.match(/<input/g)).toHaveLength(1);
      expect(form).not.toMatch(/<input[^>]*\sname=/i); // never leak words in a query string without JS
      expect(form).toContain('role="status"');
    }
    const ids = [...html.matchAll(/\sid="([^"]+)"/g)].map((m) => m[1]);
    expect(new Set(ids).size).toBe(ids.length);
  });

  it('wires both open forms independently, clears stale errors, and focuses empty inputs', () => {
    const dom = makeFrontPageDom();
    const visited: string[] = [];
    wireWordsForms(dom.doc as never, dom.win as never, (p: string) => visited.push(p));

    // Empty submit on the page form sets error, aria-invalid and focuses that input only.
    const empty = dom.receiveForm.dispatch('submit');
    expect(empty.prevented).toBe(true);
    expect(visited).toEqual([]);
    expect(dom.receiveStatus.textContent).toBe('Paste the link or type the 5 words first.');
    expect(dom.receiveInput.getAttribute('aria-invalid')).toBe('true');
    expect(dom.receiveInput.focusCalls).toHaveLength(1);
    expect(dom.wordsStatus.textContent).toBe('');

    // Typing clears the stale error and aria-invalid.
    dom.receiveInput.value = 'tiger taco squad bunch latch';
    dom.receiveInput.dispatch('input');
    expect(dom.receiveStatus.textContent).toBe('');
    expect(dom.receiveInput.getAttribute('aria-invalid')).toBeNull();

    // Valid submit in the dialog form clears any prior error and navigates to /d/#...
    dom.wordsForm.dispatch('submit');
    expect(dom.wordsStatus.textContent).toBe('Paste the link or type the 5 words first.');
    expect(dom.wordsInput.getAttribute('aria-invalid')).toBe('true');
    dom.wordsInput.value = 'tiger taco squad bunch latch';
    dom.wordsForm.dispatch('submit');
    expect(dom.wordsStatus.textContent).toBe('');
    expect(dom.wordsInput.getAttribute('aria-invalid')).toBeNull();
    expect(visited).toEqual(['/d/#tiger-taco-squad-bunch-latch']);
  });

  it('handles dialog button semantics, keyboard Space, focus restore, backdrop drags and fallback', () => {
    const dom = makeFrontPageDom(true);
    wireWordsForms(dom.doc as never, dom.win as never, () => {});

    expect(dom.wordsOpen.getAttribute('role')).toBe('button');
    expect(dom.wordsOpen.getAttribute('aria-haspopup')).toBe('dialog');
    expect(dom.wordsOpen.getAttribute('aria-controls')).toBe('words-box');

    // Space key opens the dialog and focuses the input.
    const space = dom.wordsOpen.dispatch('keydown', { key: ' ' });
    expect(space.prevented).toBe(true);
    expect(dom.wordsBox.open).toBe(true);
    expect(dom.wordsInput.focusCalls).toHaveLength(1);

    // Dragging from inside the input onto the backdrop must not close the dialog.
    dom.wordsBox.dispatch('pointerdown', { target: dom.wordsInput, clientX: 200, clientY: 150 });
    dom.wordsBox.dispatch('click', { target: dom.wordsBox, clientX: 10, clientY: 10 });
    expect(dom.wordsBox.open).toBe(true);

    // Clicking on the dialog border/inside its box must not close the dialog.
    dom.wordsBox.dispatch('pointerdown', { target: dom.wordsBox, clientX: 100, clientY: 84 });
    dom.wordsBox.dispatch('click', { target: dom.wordsBox, clientX: 100, clientY: 84 });
    expect(dom.wordsBox.open).toBe(true);

    // Clicking outside the dialog box (on the backdrop) closes it and returns focus to the trigger.
    dom.wordsBox.dispatch('pointerdown', { target: dom.wordsBox, clientX: 10, clientY: 10 });
    dom.wordsBox.dispatch('click', { target: dom.wordsBox, clientX: 10, clientY: 10 });
    expect(dom.wordsBox.open).toBe(false);
    expect(dom.wordsOpen.focusCalls).toEqual([{ preventScroll: true }]);

    // Reopening after an empty-submit error clears the stale status and re-focuses the input.
    dom.wordsOpen.dispatch('click');
    dom.wordsForm.dispatch('submit');
    expect(dom.wordsStatus.textContent).toBe('Paste the link or type the 5 words first.');
    dom.wordsClose.dispatch('click');
    expect(dom.wordsBox.open).toBe(false);
    expect(dom.wordsOpen.focusCalls).toHaveLength(2);
    dom.wordsOpen.dispatch('click');
    expect(dom.wordsBox.open).toBe(true);
    expect(dom.wordsStatus.textContent).toBe('');
    expect(dom.wordsInput.getAttribute('aria-invalid')).toBeNull();
    expect(dom.wordsInput.focusCalls).toHaveLength(4);

    // Without showModal, the header control stays a plain link to #receive.
    const old = makeFrontPageDom(false);
    wireWordsForms(old.doc as never, old.win as never, () => {});
    expect(old.wordsOpen.getAttribute('role')).toBeNull();
    expect(old.wordsOpen.getAttribute('aria-haspopup')).toBeNull();
    expect(old.wordsOpen.dispatch('click').prevented).toBe(false);
    expect(old.wordsOpen.dispatch('keydown', { key: ' ' }).prevented).toBe(false);
  });

  it('closes the dialog and clears words on navigation away and bfcache Back from /d/', () => {
    const dom = makeFrontPageDom(true);
    wireWordsForms(dom.doc as never, dom.win as never, () => {});

    dom.wordsOpen.dispatch('click');
    dom.wordsInput.value = 'tiger taco squad bunch latch';
    dom.receiveInput.value = 'old words';
    dom.wordsStatus.textContent = 'stale';

    // Non-persisted pageshow leaves state alone.
    dom.win.dispatch('pageshow', { persisted: false });
    expect(dom.wordsBox.open).toBe(true);
    expect(dom.wordsInput.value).toBe('tiger taco squad bunch latch');

    // Back from /d/ (bfcache pageshow) closes the dialog silently without stealing focus and clears both forms.
    dom.win.dispatch('pageshow', { persisted: true });
    expect(dom.wordsBox.open).toBe(false);
    expect(dom.wordsOpen.focusCalls).toHaveLength(0);
    expect(dom.wordsInput.value).toBe('');
    expect(dom.receiveInput.value).toBe('');
    expect(dom.wordsStatus.textContent).toBe('');

    // pagehide on leaving also closes the dialog silently and clears secrets before bfcache snapshot.
    dom.wordsOpen.dispatch('click');
    dom.wordsInput.value = 'tiger taco squad bunch latch';
    dom.win.dispatch('pagehide');
    expect(dom.wordsBox.open).toBe(false);
    expect(dom.wordsOpen.focusCalls).toHaveLength(0);
    expect(dom.wordsInput.value).toBe('');
  });

  it('knows where the App Store does not have Odin and ignores failed trace responses', async () => {
    const trace = (loc: string) => `fl=1\nh=odin.prismwalls.com\n${loc}\ntls=TLSv1.3\n`;
    for (const missing of ['loc=FR', 'loc=CN']) expect(noAppStore(trace(missing)), missing).toBe(true);
    expect(noAppStore('fl=1\r\nloc=FR\r\n')).toBe(true);
    for (const sold of ['loc=US', 'loc=HK', 'loc=XX', 'colo=FR', '']) expect(noAppStore(trace(sold)), sold).toBe(false);
    expect(noAppStore('{"error":"not found"}')).toBe(false);
    expect(noAppStore(null as unknown as string)).toBe(false);

    // Non-2xx response must leave the page unchanged even if its body contains loc=FR.
    const errDom = makeFrontPageDom();
    expect(await applyAppStoreAvailability(errDom.doc as never, async () => new Response('loc=FR\n', { status: 404 }))).toBe(false);
    expect(errDom.appStoreItems.every((e) => !e.hidden)).toBe(true);
    expect(errDom.noAppStoreNote.hidden).toBe(true);

    // Network failure leaves the page unchanged.
    const failDom = makeFrontPageDom();
    expect(await applyAppStoreAvailability(failDom.doc as never, async () => Promise.reject(new Error('offline')))).toBe(false);
    expect(failDom.noAppStoreNote.hidden).toBe(true);

    // 200 OK with loc=FR hides App Store elements and shows the website note.
    const frDom = makeFrontPageDom();
    expect(await applyAppStoreAvailability(frDom.doc as never, async () => new Response(trace('loc=FR'), { status: 200 }))).toBe(true);
    expect(frDom.appStoreItems.every((e) => e.hidden)).toBe(true);
    expect(frDom.noAppStoreNote.hidden).toBe(false);
  });

  it('clamps hero spacing, keeps the dialog inside short viewports, hides box-line without 3D, and ignores dialog pointers in scene.js', async () => {
    const css = await (await SELF.fetch('https://odin.test/home.css')).text();
    expect(css).toContain('margin-bottom: max(0px, 57.5lvh - 21.3vw - 104px)');
    expect(css).toContain('#words-box:not([open]) { display: none; }');
    expect(css).toContain('max-height: calc(100dvh - 24px)');
    expect(css).toContain('margin: clamp(12px, 10dvh, 84px) auto auto');
    expect(css).toContain('.no-gl .box-line { display: none; }');
    expect(css).toMatch(/@media \(scripting: none\)[\s\S]*\.box-line \{ display: none; \}/);

    const sceneBundle = await (await SELF.fetch('https://odin.test/scene.js')).text();
    expect(sceneBundle).toContain('a, button, input, label, #send, dialog');
  });
});
