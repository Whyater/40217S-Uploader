// Stands in for the "cloudflare:workers" module under node --test. The real DurableObject base class keeps
// the state as this.ctx and the bindings as this.env, which is all RateLimiter uses.
export class DurableObject {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
  }
}
