import { defineWorkersConfig } from '@cloudflare/vitest-pool-workers/config';

export default defineWorkersConfig({
  test: {
    poolOptions: {
      workers: {
        wrangler: { configPath: './wrangler.toml.example' },
        isolatedStorage: false,
        miniflare: {
          kvNamespaces: ['KV_METADATA'],
          r2Buckets: ['R2_BUCKET'],
          bindings: {
            PUBLIC_URL: 'https://odin-worker.workers.dev',
            ENCRYPTION_METADATA_KEY:
              'MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY',
          },
        },
      },
    },
  },
});
