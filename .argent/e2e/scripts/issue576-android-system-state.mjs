// Sets the system states that hold Background Sync back, for issue576-android-system-blocker.yaml.
// BLOCKER: none | restricted | battery-saver | data-saver. Every run first clears all three.
// Emulators only: these are device-wide settings, so never point it at a real phone.
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const APP = 'com.bontecou.syncmd.debug';
const device = process.env.ARGENT_DEVICE_ID ?? '';
const blocker = process.env.BLOCKER ?? 'none';
if (!/^emulator-\d+$/.test(device)) throw new Error(`Refusing to change system settings on ${device || 'an unknown device'}`);

// The e2e runner may not pass ANDROID_HOME on, so the default SDK folders count too; adb on PATH comes last.
const sdks = [process.env.ANDROID_HOME, process.env.ANDROID_SDK_ROOT, path.join(os.homedir(), 'Library/Android/sdk'), path.join(os.homedir(), 'Android/Sdk')];
const adb = sdks.filter(Boolean).map((sdk) => path.join(sdk, 'platform-tools', 'adb')).find((file) => fs.existsSync(file)) ?? 'adb';
const shell = (...args) => execFileSync(adb, ['-s', device, 'shell', ...args], { encoding: 'utf8' });

shell('cmd', 'appops', 'set', APP, 'RUN_ANY_IN_BACKGROUND', 'allow');
shell('cmd', 'power', 'set-mode', '0');
shell('dumpsys', 'battery', 'reset');
shell('cmd', 'netpolicy', 'set', 'restrict-background', 'false');

switch (blocker) {
  case 'none':
    break;
  case 'restricted':
    shell('cmd', 'appops', 'set', APP, 'RUN_ANY_IN_BACKGROUND', 'ignore');
    break;
  case 'battery-saver':
    // Android refuses Battery Saver while charging, and takes a moment to notice the unplugging.
    shell('dumpsys', 'battery', 'unplug');
    for (let attempt = 0; shell('settings', 'get', 'global', 'low_power').trim() !== '1'; attempt++) {
      if (attempt === 10) throw new Error('Battery Saver did not turn on');
      shell('cmd', 'power', 'set-mode', '1');
      await sleep(500);
    }
    break;
  case 'data-saver':
    shell('cmd', 'netpolicy', 'set', 'restrict-background', 'true');
    break;
  default:
    throw new Error(`Unknown BLOCKER ${blocker}`);
}
console.log(`system state: ${blocker}`);
