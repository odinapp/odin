import type { Env as OdinEnv } from '../types';

declare global {
  namespace Cloudflare {
    interface Env extends OdinEnv {}
  }
}
