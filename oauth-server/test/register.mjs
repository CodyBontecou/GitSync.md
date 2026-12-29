// Lets node's built-in TypeScript stripping resolve the extensionless imports
// the Vercel functions use.
import { registerHooks } from "node:module";
registerHooks({
  resolve(specifier, context, next) {
    try {
      return next(specifier, context);
    } catch (e) {
      if (specifier.startsWith(".") && !/\.[cm]?[jt]s$/.test(specifier)) {
        return next(specifier + ".ts", context);
      }
      throw e;
    }
  },
});
