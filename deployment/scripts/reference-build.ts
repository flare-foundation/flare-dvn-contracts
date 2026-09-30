// Whether deployed implementation code is a frozen reference build. Kept apart
// from verify-deployment.ts, which runs on import, so it can be tested without
// a chain.

export interface CompiledRuntime {
  object: string;
  immutableReferences?: Record<string, { start: number; length: number }[]>;
}

// CBOR text string "solc": solc writes this key into every metadata block.
const SOLC_KEY = Buffer.from("64736f6c63", "hex");

/**
 * The code without the CBOR metadata solc appends, or unchanged when it
 * carries none. The metadata hashes sources and settings - remappings
 * included - so it moves when nothing that executes has.
 */
export function withoutMetadata(code: Buffer): Buffer {
  if (code.length < 2) {
    return code;
  }
  const start = code.length - 2 - code.readUInt16BE(code.length - 2);
  if (start < 0 || !code.subarray(start, code.length - 2).includes(SOLC_KEY)) {
    return code;
  }
  return code.subarray(0, start);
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
