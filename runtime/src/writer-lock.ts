import { fstatSync, lstatSync } from "node:fs";
import { join } from "node:path";

// Native Deck opens and holds <stateDir>/writer.lock, then passes its descriptor.
// A descriptor number is not authority: accept it only as that exact
// single-link regular file, never through a symlink or a second hard link.
export function verifyWriterLock(stateDir: string, fd: number): boolean {
  if (!Number.isSafeInteger(fd) || fd < 3) return false;
  try {
    const held = fstatSync(fd, { bigint: true }), named = lstatSync(join(stateDir, "writer.lock"), { bigint: true });
    return named.isFile() && named.nlink === 1n && named.dev === held.dev && named.ino === held.ino;
  } catch { return false; }
}
