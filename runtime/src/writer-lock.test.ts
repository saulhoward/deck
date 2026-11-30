import assert from "node:assert/strict";
import { link, mkdtemp, open, rm, symlink, unlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { verifyWriterLock } from "./writer-lock.js";

test("only the exact single-link state writer lock is accepted", async () => {
  const root = await mkdtemp(join(tmpdir(), "deck-writer-lock-"));
  const lock = await open(join(root, "writer.lock"), "w", 0o600);
  const other = await open(join(root, "other"), "w", 0o600);
  try {
    assert.equal(verifyWriterLock(root, lock.fd), true);
    assert.equal(verifyWriterLock(root, other.fd), false);
    assert.equal(verifyWriterLock(root, 2), false);
    assert.equal(verifyWriterLock(join(root, "missing"), lock.fd), false);
    await link(join(root, "writer.lock"), join(root, "alias"));
    assert.equal(verifyWriterLock(root, lock.fd), false, "a second hard link aliases the lock");
    await unlink(join(root, "alias"));
    await rm(join(root, "writer.lock"));
    await symlink(join(root, "other"), join(root, "writer.lock"));
    assert.equal(verifyWriterLock(root, other.fd), false, "a symlinked lock name is refused");
    await rm(join(root, "writer.lock"));
    await writeFile(join(root, "writer.lock"), "", { mode: 0o600 });
    assert.equal(verifyWriterLock(root, lock.fd), false, "a replaced lock name is a different file");
  } finally { await lock.close(); await other.close(); await rm(root, { recursive: true, force: true }); }
});
