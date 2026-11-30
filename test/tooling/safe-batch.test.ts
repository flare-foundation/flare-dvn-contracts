/**
 * The Transaction Builder checksum. The fixture and its checksum are the app's
 * own, from its lib/checksum.test.js, so a match means the port hashes what
 * the app hashes; the app computes it there with `meta.checksum` set to "".
 * Import hashes the batch without that key instead, which IMPORT_CHECKSUM
 * pins: computed by running the app's code on the fixture, independently of
 * this port.
 */
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import { checksumOf, hasValidChecksum, type SafeBatch, withChecksum } from "../../deployment/scripts/safe-batch.js";

const APP_CHECKSUM = "0x4ecbfd364aa6759983915644e73f8bd411e85a2dc306f252a387c2728c4db64c";
const IMPORT_CHECKSUM = "0x86c81826dbf7e8a37612153294cc85fdf5c81998dd0a44b86d945502a7eace7c";

const here = path.dirname(fileURLToPath(import.meta.url));
const CLI = path.resolve(here, "../../deployment/scripts/checksum-safe-batch.ts");
const TSX_HOOK = pathToFileURL(createRequire(import.meta.url).resolve("tsx")).href;

// Runs the CLI on `content` written to a scratch file; returns its exit code and the file after.
function runCli(content: string): { status: number | null; after: string } {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "safe-batch-"));
  const file = path.join(dir, "batch.json");
  fs.writeFileSync(file, content);
  const { status } = spawnSync(process.execPath, ["--import", TSX_HOOK, CLI, file], { encoding: "utf8" });
  const after = fs.readFileSync(file, "utf8");
  fs.rmSync(dir, { recursive: true });
  return { status, after };
}

const fixture = (): SafeBatch => ({
  version: "1.0",
  chainId: "4",
  createdAt: 1646321521061,
  meta: {
    name: "test batch file",
    txBuilderVersion: "1.4.0",
    checksum: "",
    createdFromSafeAddress: "0xDF8a1Ce35c9a6ACE153B4e0767942f1E2291a1Aa",
    createdFromOwnerAddress: "0x49d4450977E2c95362C13D3a31a09311E0Ea26A6",
  },
  transactions: [
    {
      to: "0x49d4450977E2c95362C13D3a31a09311E0Ea26A6",
      value: "0",
      contractMethod: {
        inputs: [{ internalType: "address", name: "paramAddress", type: "address" }],
        name: "testAddress",
        payable: false,
      },
      contractInputsValues: { paramAddress: "0x49d4450977E2c95362C13D3a31a09311E0Ea26A6" },
    },
    {
      to: "0x49d4450977E2c95362C13D3a31a09311E0Ea26A6",
      value: "0",
      contractMethod: {
        inputs: [{ internalType: "bool", name: "paramBool", type: "bool" }],
        name: "testBool",
        payable: false,
      },
      contractInputsValues: { paramAddress: "", paramBool: "false" },
    },
    {
      to: "0x49d4450977E2c95362C13D3a31a09311E0Ea26A6",
      value: "2000000000000000000",
      data: "0x42f4579000000000000000000000000049d4450977e2c95362c13d3a31a09311e0ea26a6",
    },
  ],
});

void test("the port computes the app's checksum for the app's fixture", () => {
  assert.equal(checksumOf(fixture()), APP_CHECKSUM);
});

void test("key order does not change the checksum", () => {
  const batch = fixture();
  const reversed = Object.fromEntries(Object.entries(batch).reverse()) as SafeBatch;
  reversed.meta = Object.fromEntries(Object.entries(batch.meta).reverse());
  assert.equal(checksumOf(reversed), APP_CHECKSUM);
});

void test("the name does not change the checksum, the transaction order does", () => {
  const renamed = fixture();
  renamed.meta["name"] = "another name";
  assert.equal(checksumOf(renamed), APP_CHECKSUM);

  const reordered = fixture();
  (reordered["transactions"] as unknown[]).reverse();
  assert.notEqual(checksumOf(reordered), APP_CHECKSUM);
});

void test("an added checksum is the one import computes, whatever was there before", () => {
  const added = withChecksum(fixture());
  assert.equal(added.meta["checksum"], IMPORT_CHECKSUM);
  assert.ok(hasValidChecksum(added));
  assert.equal(withChecksum(added).meta["checksum"], added.meta["checksum"]);

  const bare = fixture();
  delete bare.meta["checksum"];
  assert.equal(withChecksum(bare).meta["checksum"], added.meta["checksum"]);
});

void test("a changed transaction no longer verifies", () => {
  const batch = withChecksum(fixture());
  const tampered: SafeBatch = { ...batch, transactions: [...(batch["transactions"] as unknown[])].slice(1) };
  assert.equal(hasValidChecksum(tampered), false);
  assert.equal(hasValidChecksum(fixture()), false);
});

void test("the CLI checksums a batch in place", () => {
  const { status, after } = runCli(JSON.stringify(fixture()));
  assert.equal(status, 0);
  const written = JSON.parse(after) as SafeBatch;
  assert.equal(written.meta["checksum"], IMPORT_CHECKSUM);
  assert.ok(hasValidChecksum(written));
});

void test("the CLI refuses what is not a batch and leaves the file as it was", () => {
  const notBatches = [
    { ...fixture(), meta: ["entry"] },
    { ...fixture(), meta: null },
    { ...fixture(), transactions: {} },
    [fixture()],
  ];
  for (const notBatch of notBatches) {
    const content = JSON.stringify(notBatch);
    const { status, after } = runCli(content);
    assert.equal(status, 1, content);
    assert.equal(after, content);
  }
});
