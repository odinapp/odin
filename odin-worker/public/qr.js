// QR version 5-L (37×37, byte mode, max 106 UTF-8 bytes) encoder and SVG path helper.

const SIZE = 37;
const DATA_BYTES = 108;
const EC_BYTES = 26;
const MAX_BYTES = 106;
const QUIET = 4;

const EXP = new Uint8Array(512);
const LOG = new Uint8Array(256);
for (let i = 0, x = 1; i < 255; i++) {
  EXP[i] = EXP[i + 255] = x;
  LOG[x] = i;
  x = (x << 1) ^ (x & 128 ? 0x11d : 0);
}
const mul = (a, b) => (a && b ? EXP[LOG[a] + LOG[b]] : 0);

const GEN = new Uint8Array(EC_BYTES + 1);
GEN[0] = 1;
for (let i = 0; i < EC_BYTES; i++) {
  for (let j = i + 1; j >= 1; j--) GEN[j] ^= mul(GEN[j - 1], EXP[i]);
}

const MASKS = [
  (r, c) => (r + c) % 2 === 0,
  (r) => r % 2 === 0,
  (_, c) => c % 3 === 0,
  (r, c) => (r + c) % 3 === 0,
  (r, c) => ((r >> 1) + Math.floor(c / 3)) % 2 === 0,
  (r, c) => ((r * c) % 2) + ((r * c) % 3) === 0,
  (r, c) => (((r * c) % 2) + ((r * c) % 3)) % 2 === 0,
  (r, c) => (((r + c) % 2) + ((r * c) % 3)) % 2 === 0,
];

const FORMATS = MASKS.map((_, mask) => {
  const data = (0b01 << 3) | mask;
  let rem = data << 10;
  for (let i = 14; i >= 10; i--) if (rem & (1 << i)) rem ^= 0x537 << (i - 10);
  return ((data << 10) | rem) ^ 0x5412;
});

function encode(bytes) {
  const out = new Uint8Array(DATA_BYTES + EC_BYTES);
  let bitPos = 0;
  const write = (val, bits) => {
    for (let i = bits - 1; i >= 0; i--) {
      if ((val >> i) & 1) out[bitPos >> 3] |= 1 << (7 - (bitPos & 7));
      bitPos++;
    }
  };
  write(0b0100, 4);
  write(bytes.length, 8);
  for (const b of bytes) write(b, 8);
  write(0, Math.min(4, DATA_BYTES * 8 - bitPos));
  if (bitPos & 7) bitPos += 8 - (bitPos & 7);
  for (let i = 0; bitPos < DATA_BYTES * 8; i++, bitPos += 8) out[bitPos >> 3] = i & 1 ? 0x11 : 0xec;

  const ec = new Uint8Array(EC_BYTES);
  for (let i = 0; i < DATA_BYTES; i++) {
    const f = out[i] ^ ec[0];
    ec.copyWithin(0, 1);
    ec[EC_BYTES - 1] = 0;
    if (f) for (let j = 0; j < EC_BYTES; j++) ec[j] ^= mul(GEN[j + 1], f);
  }
  out.set(ec, DATA_BYTES);
  return out;
}

function buildBase() {
  const grid = Array.from({ length: SIZE }, () => new Uint8Array(SIZE));
  const reserved = Array.from({ length: SIZE }, () => new Uint8Array(SIZE));
  const set = (r, c, dark) => {
    grid[r][c] = dark ? 1 : 0;
    reserved[r][c] = 1;
  };
  for (const [oy, ox] of [[0, 0], [0, SIZE - 7], [SIZE - 7, 0]]) {
    for (let r = -1; r <= 7; r++) {
      for (let c = -1; c <= 7; c++) {
        const y = oy + r;
        const x = ox + c;
        if (y < 0 || y >= SIZE || x < 0 || x >= SIZE) continue;
        const inBox = r >= 0 && r <= 6 && c >= 0 && c <= 6;
        const dark = inBox && (r === 0 || r === 6 || c === 0 || c === 6 || (r >= 2 && r <= 4 && c >= 2 && c <= 4));
        set(y, x, dark);
      }
    }
  }
  for (let r = -2; r <= 2; r++) {
    for (let c = -2; c <= 2; c++) set(30 + r, 30 + c, Math.max(Math.abs(r), Math.abs(c)) !== 1);
  }
  for (let i = 8; i < SIZE - 8; i++) {
    set(6, i, i % 2 === 0);
    set(i, 6, i % 2 === 0);
  }
  set(29, 8, true);
  for (let i = 0; i <= 8; i++) {
    reserved[8][i] = 1;
    reserved[i][8] = 1;
  }
  for (let i = 0; i < 8; i++) {
    reserved[8][SIZE - 1 - i] = 1;
    if (i < 7) reserved[SIZE - 1 - i][8] = 1;
  }
  return { grid, reserved };
}

function writeFormat(grid, mask) {
  const fmt = FORMATS[mask];
  for (let i = 0; i < 15; i++) {
    const bit = (fmt >> (14 - i)) & 1;
    if (i < 6) grid[8][i] = bit;
    else if (i < 8) grid[8][i + 1] = bit;
    else if (i === 8) grid[7][8] = bit;
    else grid[14 - i][8] = bit;
    if (i < 7) grid[SIZE - 1 - i][8] = bit;
    else grid[8][SIZE - 15 + i] = bit;
  }
}

function score(grid) {
  let pen = 0;
  let dark = 0;
  for (let a = 0; a < SIZE; a++) {
    let rowRun = 0;
    let colRun = 0;
    let rowPrev = -1;
    let colPrev = -1;
    let rowBits = 0;
    let colBits = 0;
    for (let b = 0; b < SIZE; b++) {
      const rv = grid[a][b];
      const cv = grid[b][a];
      dark += rv;
      rowRun = rv === rowPrev ? rowRun + 1 : ((rowPrev = rv), 1);
      colRun = cv === colPrev ? colRun + 1 : ((colPrev = cv), 1);
      if (rowRun === 5) pen += 3;
      else if (rowRun > 5) pen += 1;
      if (colRun === 5) pen += 3;
      else if (colRun > 5) pen += 1;
      rowBits = ((rowBits << 1) | rv) & 0x7ff;
      colBits = ((colBits << 1) | cv) & 0x7ff;
      if (b >= 10) {
        if (rowBits === 0x5d0 || rowBits === 0x05d) pen += 40;
        if (colBits === 0x5d0 || colBits === 0x05d) pen += 40;
      }
      if (a < SIZE - 1 && b < SIZE - 1 && rv === grid[a][b + 1] && rv === grid[a + 1][b] && rv === grid[a + 1][b + 1]) {
        pen += 3;
      }
    }
  }
  return pen + Math.floor(Math.abs((dark * 100) / (SIZE * SIZE) - 50) / 5) * 10;
}

/** Encodes `text` as a 37×37 QR version 5-L boolean matrix, or null if over 106 UTF-8 bytes. */
export function qrMatrix(text) {
  const bytes = new TextEncoder().encode(String(text));
  if (bytes.length > MAX_BYTES) return null;
  const codewords = encode(bytes);
  const { grid: base, reserved } = buildBase();
  let bit = 0;
  let dir = -1;
  for (let col = SIZE - 1; col > 0; col -= 2) {
    if (col === 6) col--;
    for (let i = 0; i < SIZE; i++) {
      const r = dir === -1 ? SIZE - 1 - i : i;
      for (const c of [col, col - 1]) {
        if (reserved[r][c]) continue;
        if (bit < codewords.length * 8) base[r][c] = (codewords[bit >> 3] >> (7 - (bit & 7))) & 1;
        bit++;
      }
    }
    dir = -dir;
  }

  let best = null;
  let bestScore = Infinity;
  for (let mask = 0; mask < 8; mask++) {
    const g = base.map((row, r) => row.map((v, c) => (!reserved[r][c] && MASKS[mask](r, c) ? v ^ 1 : v)));
    writeFormat(g, mask);
    const s = score(g);
    if (s < bestScore) {
      bestScore = s;
      best = g;
    }
  }
  return best.map((row) => Array.from(row, Boolean));
}

/** Returns SVG path data for `text` with a 4-module quiet zone (viewBox `0 0 45 45`), or null. */
export function qrPath(text) {
  const matrix = qrMatrix(text);
  if (!matrix) return null;
  const parts = [];
  for (let y = 0; y < SIZE; y++) {
    const row = matrix[y];
    for (let x = 0; x < SIZE; ) {
      if (!row[x]) {
        x++;
        continue;
      }
      let run = 1;
      while (x + run < SIZE && row[x + run]) run++;
      parts.push(`M${x + QUIET} ${y + QUIET}h${run}v1h-${run}z`);
      x += run;
    }
  }
  return parts.join('');
}
