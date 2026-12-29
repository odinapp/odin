import { describe, it, expect } from 'vitest';
import { SELF } from 'cloudflare:test';
import { noAppStore } from '../../public/home.js';
import playListing from '../../../metadata/play/en-US/full_description.txt?raw';

const page = async () => (await SELF.fetch('https://odin.test/')).text();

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
      expect(form).not.toMatch(/<input[^>]*\sname=/); // without JavaScript, a named field would put the words in the address
      expect(form).toContain('role="status"');
    }
    const ids = [...html.matchAll(/\sid="([^"]+)"/g)].map((m) => m[1]);
    expect(new Set(ids).size).toBe(ids.length);
  });

  it('does not let a press in the box for the words turn the 3D box behind it', async () => {
    expect(await (await SELF.fetch('https://odin.test/scene.js')).text()).toContain('a, button, input, label, #send, dialog');
  });

  it('knows where the App Store does not have Odin', () => {
    const trace = (loc: string) => `fl=1\nh=odin.prismwalls.com\n${loc}\ntls=TLSv1.3\n`;
    for (const missing of ['loc=FR', 'loc=CN']) expect(noAppStore(trace(missing)), missing).toBe(true);
    for (const sold of ['loc=US', 'loc=HK', 'loc=XX', 'colo=FR', '']) expect(noAppStore(trace(sold)), sold).toBe(false);
    expect(noAppStore('{"error":"not found"}')).toBe(false);
  });
});
