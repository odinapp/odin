import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { defineConfig } from 'vitest/config';

export default defineConfig({
  test: {
    // workerd reports a rejected WritableStream sink write as unhandled even though pipeTo()
    // rejects with it and the caller handles it. The save-worker test makes exactly one on
    // purpose (a short disk write); ignore only that one.
    onUnhandledError: (e) => !(e.name === 'QuotaExceededError' && e.message === 'short write'),
  },
  plugins: [
    cloudflareTest({
      main: './src/index.ts',
      miniflare: {
        compatibilityDate: '2025-03-24',
        compatibilityFlags: ['nodejs_compat'],
        kvNamespaces: ['KV_METADATA'],
        r2Buckets: ['R2_BUCKET'],
        ratelimits: {
          RL_INIT: { namespace_id: '1001', simple: { limit: 5, period: 60 } },
          RL_READ: { namespace_id: '1002', simple: { limit: 60, period: 60 } },
          RL_PART: { namespace_id: '1003', simple: { limit: 30, period: 60 } },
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
    }),
  ],
});
