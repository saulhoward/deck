import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { validHello, validPeer, validRegistry } from "./remote-contracts.js";

const fixtures = JSON.parse(await readFile(new URL("../../src/remote.test.json", import.meta.url), "utf8"));
test("shared remote contracts preserve exact identities and explicit roles", () => {
  for (const fixture of fixtures.cases) {
    const value = structuredClone(fixtures.bases[fixture.kind]);
    if (fixture.path) {
      let target = value;
      for (const key of fixture.path.slice(0, -1)) target = target[key];
      const last = fixture.path.at(-1);
      if (fixture.remove) delete target[last]; else target[last] = fixture.value;
    }
    const check = fixture.kind === "peer" ? validPeer : fixture.kind === "registry" ? validRegistry : validHello;
    assert.equal(check(value), fixture.valid, fixture.name);
  }
});
