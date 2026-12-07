// Loaded with node --import before the tests: points "cloudflare:workers" at the stand-in next to this file.
import { registerHooks } from "node:module";

const stub = new URL("./cloudflare-workers.js", import.meta.url).href;
registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "cloudflare:workers") return { url: stub, shortCircuit: true };
    return nextResolve(specifier, context);
  },
});
