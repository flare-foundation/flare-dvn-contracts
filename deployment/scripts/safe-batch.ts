// The checksum Safe's Transaction Builder checks when it imports a batch; a
// batch without it imports with a warning that it changed since it was saved.
// A port of the app's lib/checksum.ts, which hashes its own serialization
// rather than JSON, with the batch's name nulled. Kept apart from the script
// that applies it, which runs on import, so it can be tested on its own.
import { keccak256, stringToHex } from "viem";

export interface SafeBatch {
  meta: Record<string, unknown>;
  [key: string]: unknown;
}

// JSON.stringify drops undefined; the app hashes it as null.
const nullForUndefined = (_key: string, value: unknown): unknown => (value === undefined ? null : value);

/** The app's serialization: sorted keys, then each value and a comma. */
export function serialize(json: unknown): string {
  if (Array.isArray(json)) {
    return `[${json.map((element) => serialize(element)).join(",")}]`;
  }
  if (typeof json === "object" && json !== null) {
    const object = json as Record<string, unknown>;
    const keys = Object.keys(object).sort();
    return `{${JSON.stringify(keys, nullForUndefined)}${keys.map((key) => `${serialize(object[key])},`).join("")}}`;
  }
  return `${JSON.stringify(json, nullForUndefined)}`;
}

/** The checksum of the batch as it stands, `meta.checksum` included if present. */
export function checksumOf(batch: SafeBatch): string {
  return keccak256(stringToHex(serialize({ ...batch, meta: { ...batch.meta, name: null } })));
}

/** The batch with the checksum import expects: one over the batch without it. */
export function withChecksum(batch: SafeBatch): SafeBatch {
  const meta = { ...batch.meta };
  delete meta["checksum"];
  return { ...batch, meta: { ...meta, checksum: checksumOf({ ...batch, meta }) } };
}

/** Whether `meta.checksum` is the one import computes. */
export function hasValidChecksum(batch: SafeBatch): boolean {
  const meta = { ...batch.meta };
  const checksum = meta["checksum"];
  delete meta["checksum"];
  return checksum === checksumOf({ ...batch, meta });
}
