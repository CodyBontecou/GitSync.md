// e2e script step: authorize the app's SSH public key on the local test sshd.
// Run it right after tapping "Copy public key": it reads the simulator's
// pasteboard and passes the key to `ssh-test-server.sh authorize`.
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";

const device = process.env.ARGENT_DEVICE_ID;
if (!device) throw new Error("needs a bound iOS simulator (ARGENT_DEVICE_ID)");
const key = execFileSync("xcrun", ["simctl", "pbpaste", device], { encoding: "utf8" }).trim();
if (!key.startsWith("ssh-")) throw new Error(`pasteboard holds no SSH public key: ${key.slice(0, 40)}`);
const server = path.join(path.dirname(fileURLToPath(import.meta.url)), "ssh-test-server.sh");
execFileSync(server, ["authorize"], { input: key });
globalThis.output.authorizedKeyType = key.split(" ")[0];
