import { defineWorkersConfig } from '@cloudflare/vitest-pool-workers/config';

export default defineWorkersConfig({
  test: {
    poolOptions: {
      workers: {
        main: './src/index.ts',
        isolatedStorage: false,
        miniflare: {
          compatibilityDate: '2025-03-24',
          compatibilityFlags: ['nodejs_compat'],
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
