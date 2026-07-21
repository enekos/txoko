// Parser conformance vs shared vectors: node --experimental-strip-types test/text.test.mjs
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import { parse } from "../src/text.ts";

const here = dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(
  readFileSync(join(here, "../../shared/txoko-text-vectors.json"), "utf8")).vectors;

let passed = 0, failed = 0;
for (const { input, segments } of vectors) {
  const got = parse(input).map((s) => [s.s, s.v]);
  const ok = JSON.stringify(got) === JSON.stringify(segments);
  const label = JSON.stringify(input).slice(0, 48);
  if (ok) { passed++; console.log(`PASS ${label}`); }
  else {
    failed++;
    console.log(`FAIL ${label}\n  got  ${JSON.stringify(got)}\n  want ${JSON.stringify(segments)}`);
  }
}
console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
