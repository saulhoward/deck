import assert from "node:assert/strict";
import test from "node:test";
import { anchors, checkLinks } from "./check-doc-links.mjs";

test("anchors follow GitHub's slugs, including repeats, and skip code fences", () => {
  const text = "# Deck\n## Stdio implementation contract (Phases 2/3)\n## Form, adoption and recovery\n## `deck serve --force`\n## Same\n## Same\n```sh\n# not a heading\n```\n";
  assert.deepEqual([...anchors(text)], ["deck", "stdio-implementation-contract-phases-23", "form-adoption-and-recovery", "deck-serve---force", "same", "same-1"]);
});

test("links resolve files and anchors relative to their own file", () => {
  const files = new Map([
    ["docs/reference/tui.md", "# TUI\n## Vesper presentation\nSee [ops](../OPERATIONS.md#backup) and [up](#vesper-presentation).\n"],
    ["docs/OPERATIONS.md", "# Operations\n## Backup\n[gone](reference/tui.md#tui-boundary) [file](../missing.zig) [web](https://example.com/x#y)\n```\n[fenced](#nope)\n```\n`[inline](#nope)`\n"],
  ]);
  assert.deepEqual(checkLinks(files, () => false), [
    "docs/OPERATIONS.md:3: reference/tui.md#tui-boundary names a missing anchor",
    "docs/OPERATIONS.md:3: ../missing.zig names a missing file",
  ]);
});
