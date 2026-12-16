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
            RL_PART: { simple: { limit: 30, period: 60 } },
          },
          assets: {
            directory: './public',
            binding: 'ASSETS',
            routerConfig: { invoke_user_worker_ahead_of_assets: true },
          },
          bindings: {
            UPLOAD_TOKEN_KEY: 'test-upload-token-key-not-for-production',
            ANDROID_CERT_SHA256:
              'aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99, 11223344556677889900AABBCCDDEEFF11223344556677889900AABBCCDDEEFF',
          },
        },
      },
    },
  },
});
