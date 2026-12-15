import { CHUNK_PT, PART_SIZE } from '../lib/v3';
import { TIERS } from '../lib/tier';

const CONFIG = {
  home: {
    title: 'Odin',
    primaryButtonText: 'Send files',
    secondaryButtonText: 'Receive files',
  },
  upload: {
    title: 'Uploading',
    description: 'Your files are being uploaded',
    backButtonText: 'Back',
    cancelDefaultText: 'Cancel',
    errorButtonText: 'Retry',
    errorDefaultText: 'Upload failed',
    successDefaultText: 'Upload complete',
  },
  token: {
    title: 'Receive files',
    description: 'Enter the token to download your files',
    textFieldHintText: 'Enter token',
    backButtonText: 'Back',
    primaryButtonText: 'Download',
  },
  tiers: TIERS,
  chunkSize: CHUNK_PT,
  partSize: PART_SIZE,
};

export function handleConfig(): Response {
  return Response.json(CONFIG);
}
