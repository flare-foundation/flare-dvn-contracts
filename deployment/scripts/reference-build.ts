// Whether deployed implementation code is a frozen reference build. Kept apart
// from verify-deployment.ts, which runs on import, so it can be tested without
// a chain.

export interface CompiledRuntime {
  object: string;
  immutableReferences?: Record<string, { start: number; length: number }[]>;
}

/**
 * The code without the CBOR metadata solc appends, or unchanged when it
 * carries none. The metadata hashes sources and settings - remappings
 * included - so it moves when nothing that executes has.
 */
export function withoutMetadata(code: Buffer): Buffer {
  if (code.length < 2) {
    return code;
  }
  const end = code.length - 2;
  const start = end - code.readUInt16BE(end);
  return isSolcMetadata(code, start, end) ? code.subarray(0, start) : code;
}

/**
 * Whether `code[start, end)` is the metadata map solc writes - {ipfs, bzzr0 or
 * bzzr1: bytes; solc: bytes or text; experimental?: bool} - decoded to its last
 * byte. Decoded rather than searched: a plausible length and the bytes of
 * "solc" can both occur in code, and taking them for metadata would strip code
 * that runs.
 */
function isSolcMetadata(code: Buffer, start: number, end: number): boolean {
  const header = code[start];
  // The short form only, which counts up to 23 entries in the header itself:
  // solc writes three at most, and a longer form read as short miscounts.
  if (header === undefined || header >> 5 !== 5 || (header & 0x1f) >= 24) {
    return false;
  }
  let at = start + 1;
  let sawSolc = false;
  for (let entries = header & 0x1f; entries > 0; entries -= 1) {
    const key = cborString(code, at, 3);
    if (key === undefined) {
      return false;
    }
    sawSolc ||= code.subarray(key.from, key.to).toString("latin1") === "solc";
    at = key.to;
    if (code[at] === 0xf4 || code[at] === 0xf5) {
      at += 1;
      continue;
    }
    const value = cborString(code, at, 2) ?? cborString(code, at, 3);
    if (value === undefined) {
      return false;
    }
    at = value.to;
  }
  return sawSolc && at === end;
}

/** The content of a CBOR byte (2) or text (3) string at `at`, in the short forms solc uses. */
function cborString(code: Buffer, at: number, major: 2 | 3): { from: number; to: number } | undefined {
  const head = code[at];
  if (head === undefined || head >> 5 !== major) {
    return undefined;
  }
  const info = head & 0x1f;
  if (info < 24) {
    return { from: at + 1, to: at + 1 + info };
  }
  const length = code[at + 1];
  if (info > 24 || length === undefined) {
    return undefined;
  }
  return { from: at + 2, to: at + 2 + length };
}

// A copy with the immutable ranges zeroed; the input is shared across
// candidates and must not be touched.
function masked(bytes: Buffer, ranges: { start: number; length: number }[]): Buffer {
  const out = Buffer.from(bytes);
  for (const { start, length } of ranges) {
    out.fill(0, start, start + length);
  }
  return out;
}

/**
 * Whether `deployed` is this compiled runtime byte for byte, metadata
 * included, outside its immutables. Stricter than `isCompiledRuntime`: it asks
 * whether this build produced the code, not only whether the code runs the
 * same. Lengths are compared first, since masking at offsets past a shorter
 * runtime throws.
 */
export function isExactBuild(compiled: CompiledRuntime, deployed: Buffer): boolean {
  const object = Buffer.from(compiled.object.replace(/^0x/, ""), "hex");
  if (object.length !== deployed.length) {
    return false;
  }
  const ranges = Object.values(compiled.immutableReferences ?? {}).flat();
  return masked(object, ranges).equals(masked(deployed, ranges));
}

/**
 * Whether `deployed` runs exactly the code of this compiled runtime.
 *
 * The only immutable is UUPS's __self, which must hold the implementation's own
 * address, so every occurrence is checked for exactly that before it is masked
 * - a runtime with a wrong __self would refuse every upgrade and must not read
 * as a match. An immutable of any other shape fails the same test, so a future
 * version that adds one has to extend this check deliberately. It runs before
 * any masking, so a candidate whose offsets lie past a shorter runtime is
 * skipped rather than aborting the run.
 */
export function isCompiledRuntime(compiled: CompiledRuntime, deployed: Buffer, implementation: `0x${string}`): boolean {
  const reference = withoutMetadata(Buffer.from(compiled.object.replace(/^0x/, ""), "hex"));
  const live = withoutMetadata(deployed);
  const self = Buffer.from(implementation.slice(2).toLowerCase().padStart(64, "0"), "hex");
  const ranges = Object.values(compiled.immutableReferences ?? {}).flat();
  if (!ranges.every(({ start, length }) => live.subarray(start, start + length).equals(self))) {
    return false;
  }
  return masked(reference, ranges).equals(masked(live, ranges));
}
