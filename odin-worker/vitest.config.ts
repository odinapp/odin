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
          ratelimits: {
            RL_INIT: { simple: { limit: 5, period: 60 } },
            RL_READ: { simple: { limit: 60, period: 60 } },
          },
          bindings: {
            UPLOAD_TOKEN_KEY: 'test-upload-token-key-not-for-production',
          },
        },
      },
    },
  },
});
