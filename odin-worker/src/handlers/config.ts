import { CHUNK_PT, PART_SIZE } from '../lib/v3';
import { TIERS } from '../lib/tier';

const CONFIG = { tiers: TIERS, chunkSize: CHUNK_PT, partSize: PART_SIZE };

export function handleConfig(): Response {
  return Response.json(CONFIG);
}
