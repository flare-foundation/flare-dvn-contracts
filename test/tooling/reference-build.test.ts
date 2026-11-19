/**
 * Matching deployed implementation code to a frozen reference build.
 *
 * Each case is reachable through one guard only, so removing that guard fails exactly that case:
 *   - a metadata-only difference is the same build, since solc's metadata hashes remappings and
 *     settings that execute nothing;
 *   - one byte of executable code is not;
 *   - an immutable not holding the implementation's own address is not, however identical the rest;
 *   - an endpoint immutable must hold the configured EndpointV2, at every copy;
 *   - an immutable with no expected word is not a match, so a new one must be named;
 *   - immutables are named from the build's own AST, by declaration, never by id alone;
 *   - a shorter runtime is skipped, not thrown on - the __self check must run before any masking;
 *   - a tail without solc's key is not metadata, however plausible its length field;
 *   - a length field longer than the code does not reach back past the start;
 *   - the tail is metadata only if it decodes as solc's map to its last byte - a map header, text
 *     keys, a "solc" key, byte, text or boolean values, nothing after - so code that merely
 *     contains the bytes of "solc" ahead of a plausible length is never stripped.
 *
 * isExactBuild is stricter - whether this build produced the code, not only whether it runs the
 * same - so there the metadata counts:
 *   - the exact build, immutables aside, is the exact build;
 *   - a metadata-only difference is not;
 *   - a runtime too short for the immutable offsets is not, and is not thrown on.
 */
import assert from "node:assert/strict";
import { test } from "node:test";
import {
  addressWord,
  immutableNames,
  isCompiledRuntime,
  isExactBuild,
  withoutMetadata,
} from "../../deployment/scripts/reference-build.js";

const IMPLEMENTATION = "0x1111111111111111111111111111111111111111";
const ENDPOINT = "0x3333333333333333333333333333333333333333";
// The words each immutable must hold, by the AST id the fixtures give them.
const EXPECTED = { "7": addressWord(IMPLEMENTATION) };
const EXPECTED_WITH_ENDPOINT = { "7": addressWord(IMPLEMENTATION), "9": addressWord(ENDPOINT) };
const ENDPOINT_WORD = `${"00".repeat(12)}${"33".repeat(20)}`;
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
  assert.equal(isCompiledRuntime(compiled(metadata("aa")), runtime(SELF, BODY, metadata("bb")), EXPECTED), true);
});

void test("one byte of executable code is a different build", () => {
  const deployed = runtime(SELF, "5b00fe01", metadata("aa"));
  assert.equal(isCompiledRuntime(compiled(metadata("aa")), deployed, EXPECTED), false);
});

void test("an immutable not holding the implementation's own address is not a match", () => {
  // A wrong __self would refuse every upgrade, and masking alone would never notice it.
  const deployed = runtime(OTHER, BODY, metadata("aa"));
  assert.equal(isCompiledRuntime(compiled(metadata("aa")), deployed, EXPECTED), false);
});

/** A runtime whose __self (id 7) sits at byte 4 and whose endpoint (id 9) sits at bytes 40 and 76. */
function withEndpoint(
  self: string,
  endpoint: string,
  endpointAgain: string
): {
  compiled: { object: string; immutableReferences: Record<string, { start: number; length: number }[]> };
  deployed: Buffer;
} {
  const layout = (a: string, b: string, c: string) => Buffer.from(`${HEAD}${a}${BODY}${b}${c}${metadata("aa")}`, "hex");
  return {
    compiled: {
      object: layout(UNSET, UNSET, UNSET).toString("hex"),
      immutableReferences: {
        "7": [{ start: 4, length: 32 }],
        "9": [
          { start: 40, length: 32 },
          { start: 72, length: 32 },
        ],
      },
    },
    deployed: layout(self, endpoint, endpointAgain),
  };
}

void test("an endpoint immutable holding the configured EndpointV2 is a match", () => {
  const { compiled: reference, deployed } = withEndpoint(SELF, ENDPOINT_WORD, ENDPOINT_WORD);
  assert.equal(isCompiledRuntime(reference, deployed, EXPECTED_WITH_ENDPOINT), true);
});

void test("an endpoint immutable holding another address is not a match", () => {
  // Masking it blindly would accept a verifier asking the wrong Endpoint who is sending.
  const { compiled: reference, deployed } = withEndpoint(SELF, OTHER, OTHER);
  assert.equal(isCompiledRuntime(reference, deployed, EXPECTED_WITH_ENDPOINT), false);
});

void test("one wrong copy of an immutable is not a match", () => {
  const { compiled: reference, deployed } = withEndpoint(SELF, ENDPOINT_WORD, OTHER);
  assert.equal(isCompiledRuntime(reference, deployed, EXPECTED_WITH_ENDPOINT), false);
});

void test("an immutable with no expected word is not a match", () => {
  // A version that adds an immutable has to say what it holds.
  const { compiled: reference, deployed } = withEndpoint(SELF, ENDPOINT_WORD, ENDPOINT_WORD);
  assert.equal(isCompiledRuntime(reference, deployed, EXPECTED), false);
});

void test("immutables are named from the build's own AST", () => {
  const sources = {
    "a.sol": { ast: { nodes: [{ nodeType: "VariableDeclaration", id: 7, name: "__self" }] } },
    "b.sol": {
      ast: {
        nodes: [
          { nodeType: "VariableDeclaration", id: 9, name: "endpoint" },
          // Same id in another node type, and an unreferenced declaration: neither is named.
          { nodeType: "FunctionDefinition", id: 9, name: "wrong" },
          { nodeType: "VariableDeclaration", id: 11, name: "unrelated" },
        ],
      },
    },
  };
  const { compiled: reference } = withEndpoint(SELF, ENDPOINT_WORD, ENDPOINT_WORD);
  assert.deepEqual(immutableNames(sources, reference), { "7": "__self", "9": "endpoint" });
});

void test("a runtime shorter than the reference's immutable offsets is skipped, not thrown on", () => {
  // An older reference against newer code: masking at its offsets first would abort the run.
  const deployed = Buffer.from(`${HEAD}${metadata("aa")}`, "hex");
  assert.equal(isCompiledRuntime(compiled(metadata("aa")), deployed, EXPECTED), false);
});

void test("a tail without solc's key is compared as code, not stripped as metadata", () => {
  // A plausible length field alone must not do: the bytes it spans would never be compared.
  const reference = compiled("aabbcc0003");
  assert.equal(isCompiledRuntime(reference, runtime(SELF, BODY, "aabbcc0003"), EXPECTED), true);
  assert.equal(isCompiledRuntime(reference, runtime(SELF, BODY, "aabbdd0003"), EXPECTED), false);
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

/** `hex` followed by its length, as solc appends metadata: the tail withoutMetadata inspects. */
function withLength(hex: string): string {
  const clean = hex.replace(/ /g, "");
  return clean + (clean.length / 2).toString(16).padStart(4, "0");
}

const CODE = `${HEAD}${BODY}`;
const SOLC = "64736f6c63 43000823"; // "solc": bytes(3)

void test("two programs without metadata that differ are not the same build", () => {
  // Each contains the bytes of "solc" ahead of a length that reaches back to its first byte:
  // searching for the key alone stripped both to nothing and called them equal.
  const answers42 = Buffer.from("602a60005260206000f364736f6c63000f", "hex");
  const answers43 = Buffer.from("602b60005260206000f364736f6c63000f", "hex");
  assert.equal(isCompiledRuntime({ object: answers42.toString("hex") }, answers43, EXPECTED), false);
});

void test("under two bytes is returned as it is", () => {
  const one = Buffer.from("00", "hex");
  assert.deepEqual(withoutMetadata(one), one);
});

void test("a tail that does not open with a map header is not metadata", () => {
  const code = Buffer.from(CODE + withLength(`02 6469706673 5822 ${"aa".repeat(34)} ${SOLC}`), "hex");
  assert.deepEqual(withoutMetadata(code), code);
});

void test("a well-formed map without a solc key is not metadata", () => {
  const code = Buffer.from(CODE + withLength(`a1 6469706673 5822 ${"aa".repeat(34)}`), "hex");
  assert.deepEqual(withoutMetadata(code), code);
});

void test("a map whose key is not text is not metadata", () => {
  const code = Buffer.from(CODE + withLength("a1 44736f6c63 43000823"), "hex");
  assert.deepEqual(withoutMetadata(code), code);
});

void test("bytes left over after the map are not metadata", () => {
  const code = Buffer.from(CODE + withLength(`a1 ${SOLC} 00`), "hex");
  assert.deepEqual(withoutMetadata(code), code);
});

void test("a boolean entry, as solc writes for experimental features, is still metadata", () => {
  const code = Buffer.from(CODE + withLength(`a2 6c6578706572696d656e74616c f5 ${SOLC}`), "hex");
  assert.deepEqual(withoutMetadata(code), Buffer.from(CODE, "hex"));
});

void test("a compiler version written as text, as prereleases are, is still metadata", () => {
  const code = Buffer.from(CODE + withLength("a1 64736f6c63 65 302e382e33"), "hex");
  assert.deepEqual(withoutMetadata(code), Buffer.from(CODE, "hex"));
});

void test("a string with a two-byte length is not read as one with a one-byte length", () => {
  // Read as a one-byte length this would decode cleanly; solc never writes the longer form.
  const code = Buffer.from(CODE + withLength("a1 64736f6c63 59 03 000823"), "hex");
  assert.deepEqual(withoutMetadata(code), code);
});

void test("a map header that carries its count in the next byte is not read as a count of 24", () => {
  // b8 means "count follows"; read as short it counts 24, and one solc entry plus 23 empty ones
  // decode cleanly to the length field. solc never writes the long form.
  const code = Buffer.from("6000b864736f6c6343000823" + "6060".repeat(23) + "0038", "hex");
  assert.deepEqual(withoutMetadata(code), code);
});
