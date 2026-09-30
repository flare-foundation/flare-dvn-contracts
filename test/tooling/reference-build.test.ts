/**
 * Matching deployed implementation code to a frozen reference build.
 *
 * Each case is reachable through one guard only, so removing that guard fails exactly that case:
 *   - a metadata-only difference is the same build, since solc's metadata hashes remappings and
 *     settings that execute nothing;
 *   - one byte of executable code is not;
 *   - an immutable not holding the implementation's own address is not, however identical the rest;
 *   - a shorter runtime is skipped, not thrown on - the __self check must run before any masking;
 *   - a tail without solc's key is not metadata, however plausible its length field;
 *   - a length field longer than the code does not reach back past the start.
 *
 * isExactBuild is stricter - whether this build produced the code, not only whether it runs the
 * same - so there the metadata counts:
 *   - the exact build, immutables aside, is the exact build;
 *   - a metadata-only difference is not;
 *   - a runtime too short for the immutable offsets is not, and is not thrown on.
 */
import assert from "node:assert/strict";
import { test } from "node:test";
import { isCompiledRuntime, isExactBuild, withoutMetadata } from "../../deployment/scripts/reference-build.js";

const IMPLEMENTATION = "0x1111111111111111111111111111111111111111";
const SELF = `${"00".repeat(12)}${"11".repeat(20)}`;
const OTHER = `${"00".repeat(12)}${"22".repeat(20)}`;
const UNSET = "00".repeat(32);
const HEAD = "60806040";
const BODY = "5b00fe00";

/** A metadata block shaped as solc writes it: {ipfs: 34 bytes, solc: 3 bytes}, then its length. */
function metadata(hashByte: string): string {
  return `a2 6469706673 5822 ${hashByte.repeat(34)} 64736f6c63 43000823 0033`.replace(/ /g, "");
}

/** The runtime with one immutable slot at byte 4, as compiled (UNSET) or deployed (SELF). */
function runtime(slot: string, body: string, tail: string): Buffer {
  return Buffer.from(`${HEAD}${slot}${body}${tail}`, "hex");
}

function compiled(tail: string): {
  object: string;
  immutableReferences: Record<string, { start: number; length: number }[]>;
} {
  return {
    object: runtime(UNSET, BODY, tail).toString("hex"),
    immutableReferences: { "7": [{ start: 4, length: 32 }] },
  };
}

void test("a build that differs only in its metadata is the same build", () => {
  // What a remapping for an unrelated contract does: every metadata hash moves, no code does.
  assert.equal(isCompiledRuntime(compiled(metadata("aa")), runtime(SELF, BODY, metadata("bb")), IMPLEMENTATION), true);
});

void test("one byte of executable code is a different build", () => {
  const deployed = runtime(SELF, "5b00fe01", metadata("aa"));
  assert.equal(isCompiledRuntime(compiled(metadata("aa")), deployed, IMPLEMENTATION), false);
});

void test("an immutable not holding the implementation's own address is not a match", () => {
  // A wrong __self would refuse every upgrade, and masking alone would never notice it.
  const deployed = runtime(OTHER, BODY, metadata("aa"));
  assert.equal(isCompiledRuntime(compiled(metadata("aa")), deployed, IMPLEMENTATION), false);
});

void test("a runtime shorter than the reference's immutable offsets is skipped, not thrown on", () => {
  // An older reference against newer code: masking at its offsets first would abort the run.
  const deployed = Buffer.from(`${HEAD}${metadata("aa")}`, "hex");
  assert.equal(isCompiledRuntime(compiled(metadata("aa")), deployed, IMPLEMENTATION), false);
});

void test("a tail without solc's key is compared as code, not stripped as metadata", () => {
  // A plausible length field alone must not do: the bytes it spans would never be compared.
  const reference = compiled("aabbcc0003");
  assert.equal(isCompiledRuntime(reference, runtime(SELF, BODY, "aabbcc0003"), IMPLEMENTATION), true);
  assert.equal(isCompiledRuntime(reference, runtime(SELF, BODY, "aabbdd0003"), IMPLEMENTATION), false);
});

void test("a length field longer than the code leaves it whole", () => {
  // A negative start would clamp to zero and pass the code off as all metadata.
  const code = Buffer.from("64736f6c6300ffff", "hex");
  assert.deepEqual(withoutMetadata(code), code);
});

void test("the exact build is identical outside its immutables, metadata included", () => {
  assert.equal(isExactBuild(compiled(metadata("aa")), runtime(SELF, BODY, metadata("aa"))), true);
});

void test("a build that differs only in metadata is not the exact build", () => {
  // Where isCompiledRuntime says the same build, since the same code runs: this asks who built it.
  assert.equal(isExactBuild(compiled(metadata("aa")), runtime(SELF, BODY, metadata("bb"))), false);
});

void test("a runtime too short for the immutable offsets is not the exact build, and is not thrown on", () => {
  // Masking at byte 4 onward would run past these four bytes and throw.
  assert.equal(isExactBuild(compiled(metadata("aa")), Buffer.from(HEAD, "hex")), false);
});
