// Isolated Webpack build. No .env files, no server restart, no production target.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
const source = process.cwd();
const destination = fs.mkdtempSync(path.join(os.tmpdir(), "adeio-phase2-build-"));
const entries = ["src", "public", "package.json", "package-lock.json", "next.config.ts", "next-env.d.ts", "tsconfig.json", "postcss.config.mjs", "eslint.config.mjs"];
for (const entry of entries) {
  const from = path.join(source, entry);
  if (fs.existsSync(from)) fs.cpSync(from, path.join(destination, entry), { recursive: true });
}
fs.symlinkSync(path.join(source, "node_modules"), path.join(destination, "node_modules"), process.platform === "win32" ? "junction" : "dir");
const guard = path.join(destination, "offline-build.cjs");
fs.writeFileSync(guard, `
const original = globalThis.fetch;
globalThis.fetch = function(input, init) {
  const url = new URL(typeof input === 'string' || input instanceof URL ? input : input.url);
  if (!['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname)) throw new Error('Remote request forbidden during local build');
  return original(input, init);
};
for (const name of ['node:http','node:https']) {
  const mod = require(name);
  for (const method of ['request','get']) {
    mod[method] = function() { throw new Error('Network HTTP request forbidden during local build'); };
  }
}
`);
const environment = { ...process.env, NEXT_TELEMETRY_DISABLED: "1",
  NEXT_PUBLIC_SUPABASE_URL: "http://127.0.0.1:9", NEXT_PUBLIC_SUPABASE_ANON_KEY: "offline-build-only",
  NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY: "offline-build-only", SUPABASE_SERVICE_ROLE_KEY: "", SUPABASE_SECRET_KEY: "",
  NEXT_PUBLIC_SITE_URL: "http://localhost:3000", NODE_OPTIONS: `--require ${JSON.stringify(guard)}` };
console.log(`Isolated build directory: ${destination}`);
const child = spawn(process.execPath, [path.join(source, "node_modules/next/dist/bin/next"), "build", "--webpack"], {
  cwd: destination, env: environment, stdio: "inherit", windowsHide: true,
});
child.on("error", error => { console.error(error); process.exitCode = 1; });
child.on("exit", code => { process.exitCode = code ?? 1; console.log(`Webpack exit code: ${code}`); });
