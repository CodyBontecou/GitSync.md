import { defineConfig } from "vitest/config";

// CI (CI=true on GitHub Actions) retries a failing test once; the default
// reporter marks a test that passed on the retry. Local runs don't retry.
export default defineConfig({
  test: {
    retry: process.env.CI ? 1 : 0,
  },
});
