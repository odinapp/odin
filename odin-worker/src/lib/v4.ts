import { CHUNK_CT } from './v3';

/**
 * Odin v4 independent part objects: 32 MiB (32 x 1 MiB STREAM chunks) cuts R2
 * Class A ops 4x vs v3's 8 MiB multipart uploads while remaining well below
 * Worker memory/body limits and unlocking live cut-through streaming.
 */
export const V4_PART_CHUNKS = 32;
export const V4_PART_SIZE = V4_PART_CHUNKS * CHUNK_CT; // 33,554,944 bytes

export function v4PartCountFor(ctSize: number, partSize = V4_PART_SIZE): number {
  return Math.max(1, Math.ceil(ctSize / partSize));
}

/** Exact ciphertext byte length of 0-based part `partIndex`. */
export function v4PartLength(ctSize: number, partCount: number, partIndex: number, partSize = V4_PART_SIZE): number {
  return partIndex < partCount - 1 ? partSize : ctSize - (partCount - 1) * partSize;
}

export function v4PartKey(r2Prefix: string, partIndex: number): string {
  return `${r2Prefix}/p/${partIndex}`;
}
