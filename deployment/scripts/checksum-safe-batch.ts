// Usage: tsx deployment/scripts/checksum-safe-batch.ts <batch.json>
//
// Adds the checksum Safe's Transaction Builder checks on import to a batch
// file, in place, replacing any it had. Refuses anything that is not a batch
// and leaves it untouched; the file is replaced by a rename, never rewritten
// partway.
import fs from "node:fs";
import { hasValidChecksum, type SafeBatch, withChecksum } from "./safe-batch.js";

const isObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);

const [path, ...rest] = process.argv.slice(2);
if (path === undefined || rest.length > 0) {
  console.error("Usage: checksum-safe-batch.ts <batch.json>");
  process.exit(2);
}

const parsed: unknown = JSON.parse(fs.readFileSync(path, "utf8"));
if (!isObject(parsed) || !isObject(parsed["meta"]) || !Array.isArray(parsed["transactions"])) {
  console.error(`${path} is not a Safe batch: it needs a meta object and a transactions array.`);
  process.exit(1);
}

const batch = withChecksum(parsed as SafeBatch);
if (!hasValidChecksum(batch)) {
  console.error(`The checksum of ${path} does not verify.`);
  process.exit(1);
}
const temporary = `${path}.tmp`;
fs.writeFileSync(temporary, `${JSON.stringify(batch, null, 2)}\n`);
fs.renameSync(temporary, path);
console.log(`Checksum ${String(batch.meta["checksum"])} added to ${path}`);
