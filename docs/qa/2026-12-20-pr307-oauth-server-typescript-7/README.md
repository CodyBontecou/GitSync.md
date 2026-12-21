---
status: active
covers: [pr#307]
tested: f6d61c26a6f3f88e4b105d9cfdf7f40792ad9f3a
updated: 2026-12-20
---

# oauth-server on TypeScript 7.1.2 (PR #307)

Branch up to date with main (`git merge origin/main`: "Already up to date.").

After a clean `npm ci` in `oauth-server`:

- `npx tsc -v` → `Version 7.1.2`
- `npx tsc --noEmit -p .` → no output, exit code 0.
- `module: commonjs` with `moduleResolution: bundler` is accepted by 7.1.2: no TS5095, no TS5108.
- Lockfile still has `node_modules/@vercel/node/node_modules/typescript` at 5.9.3 (`npm ls typescript`: `@vercel/node@41.0.0` → `typescript@5.9.3`; top level `typescript@7.1.2`).
