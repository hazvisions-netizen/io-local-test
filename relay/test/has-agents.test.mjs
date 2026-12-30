import assert from "node:assert/strict";
import { test } from "node:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { startRelay } from "./support/every-call.mjs";

// What the glasses' menu goes by: whether the relay has Herdr, not whether an agent runs now.

const folder = fs.mkdtempSync(path.join(os.tmpdir(), "glasses-herdr-test-"));
const program = (name, script) => {
  const file = path.join(folder, name);
  fs.writeFileSync(file, `#!/bin/sh\n${script}\n`, { mode: 0o755 });
  return file;
};

for (const [what, file, expected] of [
  ["no such program", path.join(folder, "none"), false],
  ["a program that fails", program("broken", "exit 1"), false],
  ["Herdr with no agent running", program("idle", `case "$1" in --version) echo "herdr 0.0.0";; *) echo '{"result":{"agents":[]}}';; esac`), true],
  ["Herdr whose server is stopped", program("stopped", `[ "$1" = "--version" ] && echo "herdr 0.0.0"`), true],
]) {
  test(`${what}: hasAgents is ${expected}`, async () => {
    const relay = await startRelay({ env: { GLASSES_HERDR: file } });
    try {
      const { status, body } = await relay.get("/api/glance");
      assert.equal(status, 200);
      assert.equal(body.hasAgents, expected);
      assert.equal(body.agents, "");
    } finally {
      await relay.stop();
    }
  });
}

test.after(() => fs.rmSync(folder, { recursive: true, force: true }));
