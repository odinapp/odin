export const CHUNK_PT = 1048576;
export const CHUNK_CT = 1048592;
export const PART_CHUNKS = 8;
export const PART_SIZE = 8 * 1048592;
export const UPLOAD_TTL_S = 86400;

export function ctLen(p: number): number {
  return p + 16 * Math.max(1, Math.ceil(p / CHUNK_PT));
}

export function partCountFor(ctSize: number): number {
  return Math.max(1, Math.ceil(ctSize / PART_SIZE));
}

export function partLength(ctSize: number, partCount: number, n: number): number {
  return n < partCount ? PART_SIZE : ctSize - (partCount - 1) * PART_SIZE;
}
