/**
 * The explorer submission, run as an operator runs it: the real script in a scratch working
 * directory, with `forge` replaced by a stub that records the time of every call, the whole
 * argument vector, and the environment that mattered.
 *
 * What is pinned, and why each was worth pinning:
 *   - no key reaches an explorer it does not belong to. forge falls back to ETHERSCAN_API_KEY for
 *     any verifier's key flag, so before this was fixed every keyless Blockscout submission
 *     carried the Etherscan key to Blockscout;
 *   - the argument vector of every submission on every supported network, including which
 *     verifiers each chain gets;
 *   - the RPC URL arrives as one argument whatever characters it holds, which a shell string
 *     could not promise;
 *   - the spacing between submissions belongs to the explorer about to be submitted to, and the
 *     override that replaces it is validated;
 *   - a refused submission is reported and named, the rest of the batch still runs, and the exit
 *     code carries the failure - a run that reported a clean verification while submissions had
 *     failed would be the worst of the failures available to it;
 *   - source an explorer already holds is not submitted again, and an explorer that will not say
 *     is not read as having none: the fallback is to submit, at the explorer's own spacing, since
 *     a burst of refused queries turning into a burst of submissions is the failure the spacing
 *     exists to prevent;
 *   - except a partial match this very tree built, which is resubmitted: explorers attach one to
 *     every new deployment of these contracts, and only a submission from the exact build
 *     replaces it. A partial match from any other build, and any full match, stays.
 */
import assert from "node:assert/strict";
import { spawn, type ChildProcess } from "node:child_process";
import { createRequire } from "node:module";
import fs from "node:fs";
import { createServer, type Server } from "node:http";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import { encodeFunctionData, keccak256, pad, parseAbi, stringToBytes } from "viem";

// This package is ESM, so the CommonJS directory globals do not exist here.
const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "../..");
const SCRIPT = path.join(repoRoot, "deployment/scripts/verify-contracts.ts");
// Node runs the TypeScript through tsx's import hook rather than the tsx CLI, which would launch a
// second process: killing the launcher would leave that one alive to finish its wait and submit
// again after the test ended. An absolute URL because a run's working directory is a scratch
// directory with no node_modules to resolve a bare specifier against.
const TSX_HOOK = pathToFileURL(createRequire(import.meta.url).resolve("tsx")).href;
// Replaces `fetch` in the child before the script runs, so the status queries never leave the
// machine. Imported after the tsx hook, which is what lets it be TypeScript at all.
const FAKE_EXPLORERS = pathToFileURL(path.join(here, "fake-explorers.ts")).href;

const DVN = "0xd4841C8D77CC7565a0A362fCE32fdD3142d2B583";
const FEE_LIB = "0x183eD74cF750266aE48b7cA2921d29628C6f6fD4";
const SOURCE = "contracts/dvn/implementation/FdcVerifierDVN.sol";
const FEE_LIB_SOURCE = "contracts/dvn/implementation/FdcDVNFeeLib.sol";

interface Call {
  at: number;
  argv: string[];
  etherscanKeyInEnv: string | null;
}

/** The chain each network's RPC must answer, as the script knows them. */
const CHAIN_IDS: Record<string, number> = {
  coston2: 114,
  coston: 16,
  flare: 14,
  songbird: 19,
  sepolia: 11155111,
  "arbitrum-sepolia": 421614,
  ethereum: 1,
};

/**
 * A fake RPC answering `eth_chainId`, and `eth_getCode` from `code` for the cases that need
 * deployed bytes. The script asks the chain id before its first submission, so every case needs
 * one - and a case can hand over the wrong chain to watch the run stop. Any other address has no
 * code, and the reads are counted.
 */
async function startRpc(
  chainId: number,
  code: Record<string, string> = {}
): Promise<{ url: string; close: () => Promise<void>; codeReads: () => number }> {
  let codeReads = 0;
  const server: Server = createServer((req, res) => {
    let body = "";
    req.on("data", (chunk: Buffer) => (body += chunk.toString("utf8")));
    req.on("end", () => {
      const call = JSON.parse(body || "{}") as { id?: number; method?: string; params?: string[] };
      let result = `0x${chainId.toString(16)}`;
      if (call.method === "eth_getCode") {
        codeReads += 1;
        result = code[(call.params?.[0] ?? "").toLowerCase()] ?? "0x";
      }
      res.writeHead(200, { "content-type": "application/json" });
      // "ERROR" in the code map stands for a node that fails the read.
      res.end(
        JSON.stringify(
          result === "ERROR"
            ? { jsonrpc: "2.0", id: call.id ?? 1, error: { code: -32603, message: "internal error" } }
            : { jsonrpc: "2.0", id: call.id ?? 1, result }
        )
      );
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  // Unreferenced so a listening server cannot hold the event loop open after the cases finish: it
  // still answers while they run, and a case that forgets to close one stalls nothing.
  server.unref();
  const address = server.address();
  if (address === null || typeof address === "string") {
    throw new Error("the fake RPC did not bind a port");
  }
  return {
    url: `http://127.0.0.1:${address.port}`,
    close: () => new Promise<void>((resolve) => server.close(() => resolve())),
    codeReads: () => codeReads,
  };
}

/**
 * A working directory holding a two-contract record with their sources, and the forge stub. The
 * stub is node rather than shell so it can stamp each call with a millisecond clock: the spacing
 * cases compare submission times, which total runtime cannot distinguish from a wait in the wrong
 * place.
 */
function scratch(network: string): { dir: string; log: string } {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "verify-contracts-"));
  fs.mkdirSync(path.join(dir, "bin"));
  fs.mkdirSync(path.join(dir, "deployment/deploys"), { recursive: true });
  for (const source of [SOURCE, FEE_LIB_SOURCE]) {
    fs.mkdirSync(path.dirname(path.join(dir, source)), { recursive: true });
    fs.writeFileSync(path.join(dir, source), "");
  }
  fs.writeFileSync(
    path.join(dir, `deployment/deploys/${network}.json`),
    JSON.stringify([
      { name: "FdcVerifierDVN", contractName: "FdcVerifierDVN.sol", address: DVN },
      { name: "FdcDVNFeeLib", contractName: "FdcDVNFeeLib.sol", address: FEE_LIB },
    ])
  );
  const log = path.join(dir, "forge.log");
  fs.writeFileSync(
    path.join(dir, "bin/forge"),
    [
      "#!/usr/bin/env node",
      'const fs = require("node:fs");',
      // Asked what it would submit, the stub prints FORGE_STANDARD_JSON - or fails, as forge can,
      // when a case gives none. Counted apart from submissions, which the cases count exactly.
      'if (process.argv.includes("--show-standard-json-input")) {',
      `  fs.appendFileSync(${JSON.stringify(path.join(dir, "inputs.log"))}, "asked\\n");`,
      "  if (process.env.FORGE_STANDARD_JSON === undefined) process.exit(1);",
      "  process.stdout.write(process.env.FORGE_STANDARD_JSON);",
      "  process.exit(0);",
      "}",
      // The key forge would fall back to is recorded as the stub sees it, so a case can prove the
      // runner blanked it: what reaches an explorer must come through the arguments alone.
      `fs.appendFileSync(${JSON.stringify(log)}, JSON.stringify({`,
      "  at: Date.now(),",
      "  argv: process.argv.slice(2),",
      "  etherscanKeyInEnv: process.env.ETHERSCAN_API_KEY ?? null,",
      '}) + "\\n");',
      // A call carrying the argument named in FORGE_FAIL_WHEN exits non-zero, so a case can stage
      // one explorer refusing while the rest answer.
      "const failWhen = process.env.FORGE_FAIL_WHEN;",
      "process.exit(failWhen && process.argv.includes(failWhen) ? 1 : 0);",
    ].join("\n"),
    { mode: 0o755 }
  );
  return { dir, log };
}

function calls(log: string): Call[] {
  if (!fs.existsSync(log)) {
    return [];
  }
  return fs
    .readFileSync(log, "utf8")
    .split("\n")
    .filter((line) => line.trim() !== "")
    .map((line) => JSON.parse(line) as Call);
}

function childEnvironment(dir: string, env: Record<string, string>): NodeJS.ProcessEnv {
  const childEnv: NodeJS.ProcessEnv = {
    ...process.env,
    PATH: `${path.join(dir, "bin")}${path.delimiter}${process.env["PATH"] ?? ""}`,
    ...env,
  };
  // A variable the case did not name must be absent, not inherited from whoever ran the suite:
  // the whole point of several cases is what happens when a key is missing.
  for (const name of [
    "ETHERSCAN_API_KEY",
    "BLOCKSCOUT_API_KEY",
    "VERIFY_SUBMIT_DELAY_MS",
    "FORGE_FAIL_WHEN",
    "FAKE_EXPLORER_STATUS",
    "FAKE_EXPLORER_LOG",
    "FORGE_STANDARD_JSON",
  ]) {
    if (!(name in env)) {
      delete childEnv[name];
    }
  }
  return childEnv;
}

function spawnScript(dir: string, network: string, env: Record<string, string>, quiet = false): ChildProcess {
  return spawn(process.execPath, ["--import", TSX_HOOK, "--import", FAKE_EXPLORERS, SCRIPT, network], {
    cwd: dir,
    env: childEnvironment(dir, env),
    stdio: quiet ? "ignore" : ["ignore", "pipe", "pipe"],
  });
}

function run(
  dir: string,
  network: string,
  env: Record<string, string>
): Promise<{ status: number | null; output: string }> {
  return new Promise((resolve, reject) => {
    const child = spawnScript(dir, network, env);
    let output = "";
    child.stdout?.on("data", (chunk: Buffer) => (output += chunk.toString("utf8")));
    child.stderr?.on("data", (chunk: Buffer) => (output += chunk.toString("utf8")));
    child.on("error", reject);
    child.on("close", (status) => resolve({ status, output }));
  });
}

const sleep = (ms: number): Promise<void> => new Promise((resolve) => setTimeout(resolve, ms));

/**
 * Starts a run, waits for its first submission, then watches for `windowMs` and kills the child,
 * answering how many submissions landed in that window. Waiting out Blockscout's twenty seconds
 * would make the suite unusable, and the announcement cannot be observed either: the wait blocks
 * the child's event loop before the line reaches the pipe.
 */
async function submissionsWithin(
  dir: string,
  network: string,
  env: Record<string, string>,
  log: string,
  windowMs: number
): Promise<number> {
  const child = spawnScript(dir, network, env, true);
  const ended = new Promise<void>((resolve) => child.on("close", () => resolve()));
  try {
    const deadline = Date.now() + 30_000;
    while (calls(log).length === 0) {
      if (Date.now() > deadline || child.exitCode !== null) {
        throw new Error("the run made no submission at all");
      }
      await sleep(25);
    }
    await sleep(windowMs);
    return calls(log).length;
  } finally {
    child.kill("SIGKILL");
    await ended;
  }
}

interface Query {
  explorer: string;
  address: string;
  mode: string;
  at: number;
}

/** Every status query the run made, in order. */
function queries(dir: string): Query[] {
  const log = path.join(dir, "explorer.log");
  if (!fs.existsSync(log)) {
    return [];
  }
  return fs
    .readFileSync(log, "utf8")
    .split("\n")
    .filter((line) => line.trim() !== "")
    .map((line) => JSON.parse(line) as Query);
}

/** The environment a case needs to drive the fake: its status map, and the log to record in. */
function asking(dir: string, status: Record<string, string>): Record<string, string> {
  return {
    FAKE_EXPLORER_STATUS: JSON.stringify(status),
    FAKE_EXPLORER_LOG: path.join(dir, "explorer.log"),
  };
}

/** The verifier each call named, in order; `default` when forge was given none. */
function verifiers(log: string): string[] {
  return calls(log).map((call) => {
    const at = call.argv.indexOf("--verifier");
    return at === -1 ? "default" : (call.argv[at + 1] ?? "default");
  });
}

/** The value of a flag in one call's vector, or null when the flag is absent. */
function flag(call: Call, name: string): string | null {
  const at = call.argv.indexOf(name);
  return at === -1 ? null : (call.argv[at + 1] ?? null);
}

void test("no key reaches an explorer it does not belong to", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  const { status } = await run(dir, "sepolia", {
    SEPOLIA_RPC_URL: rpc.url,
    ETHERSCAN_API_KEY: "etherscan-key",
    BLOCKSCOUT_API_KEY: "blockscout-key",
    VERIFY_SUBMIT_DELAY_MS: "0",
  });
  assert.equal(status, 0);

  const recorded = calls(log);
  assert.equal(recorded.length, 6, "two contracts on three verifiers");

  for (const call of recorded) {
    // The regression this suite exists for: forge must not be able to fall back to the variable.
    assert.equal(call.etherscanKeyInEnv, "", "ETHERSCAN_API_KEY must be blank in forge's environment");
  }
  for (const call of recorded) {
    const verifier = flag(call, "--verifier") ?? "default";
    const key = flag(call, "--etherscan-api-key");
    if (verifier === "blockscout") {
      assert.equal(key, "blockscout-key");
    } else if (verifier === "sourcify") {
      assert.equal(key, null, "Sourcify takes no key");
    } else {
      assert.equal(key, "etherscan-key");
    }
  }
});

void test("a keyless Blockscout submission carries no key flag at all", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  const { status, output } = await run(dir, "coston2", {
    COSTON2_RPC_URL: rpc.url,
    VERIFY_SUBMIT_DELAY_MS: "0",
  });
  assert.equal(status, 0);
  assert.match(output, /no BLOCKSCOUT_API_KEY/);
  for (const call of calls(log)) {
    assert.equal(flag(call, "--etherscan-api-key"), null);
    assert.equal(call.etherscanKeyInEnv, "");
  }
});

void test("without an Etherscan key that explorer is skipped, the others still submit", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  const { status, output } = await run(dir, "sepolia", {
    SEPOLIA_RPC_URL: rpc.url,
    VERIFY_SUBMIT_DELAY_MS: "0",
  });
  assert.equal(status, 0);
  assert.match(output, /no ETHERSCAN_API_KEY - skipping Etherscan/);
  assert.deepEqual(verifiers(log), ["blockscout", "sourcify", "blockscout", "sourcify"]);
});

void test("each chain gets the verifiers it has", async () => {
  const expected: Record<string, string[]> = {
    coston2: ["blockscout", "sourcify"],
    flare: ["blockscout", "sourcify"],
    songbird: ["blockscout", "sourcify"],
    // Sourcify does not list chain 16, so Coston's source lives in one database.
    coston: ["blockscout"],
    sepolia: ["blockscout", "default", "sourcify"],
    "arbitrum-sepolia": ["blockscout", "default", "sourcify"],
    ethereum: ["blockscout", "default", "sourcify"],
  };
  for (const [network, want] of Object.entries(expected)) {
    const { dir, log } = scratch(network);
    const rpc = await startRpc(CHAIN_IDS[network]!);
    const rpcVar = `${network.toUpperCase().replace(/-/g, "_")}_RPC_URL`;
    const { status } = await run(dir, network, {
      [rpcVar]: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
    });
    assert.equal(status, 0, network);
    // Two contracts, so the per-contract sequence repeats.
    assert.deepEqual(verifiers(log), [...want, ...want], network);
  }
});

void test("a staging stack takes its chain's RPC and explorers, and its own record", async () => {
  // The scratch record exists only under the staging name, so a run reading the chain's record
  // would find nothing to submit.
  const { dir, log } = scratch("coston2-staging");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    const { status } = await run(dir, "coston2-staging", {
      COSTON2_RPC_URL: rpc.url,
      VERIFY_SUBMIT_DELAY_MS: "0",
    });
    assert.equal(status, 0);
    assert.deepEqual(verifiers(log), ["blockscout", "sourcify", "blockscout", "sourcify"]);
  } finally {
    await rpc.close();
  }
});

void test("the RPC URL arrives as one argument whatever it holds", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  // A shell string would split on the ampersand and run the rest as its own command.
  const hostile = `${rpc.url}/?a=1&b=2;touch%20pwned`;
  try {
    const { status } = await run(dir, "coston2", {
      COSTON2_RPC_URL: hostile,
      VERIFY_SUBMIT_DELAY_MS: "0",
    });
    assert.equal(status, 0);
    for (const call of calls(log)) {
      assert.equal(flag(call, "--rpc-url"), hostile);
    }
    assert.ok(!fs.existsSync(path.join(dir, "pwned")), "nothing in the URL may run");
  } finally {
    await rpc.close();
  }
});

void test("an RPC answering another chain stops the run before any submission", async () => {
  const { dir, log } = scratch("coston2");
  // Sepolia's id where Coston2's belongs: naming the variable after the network cannot stop this.
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    const { status, output } = await run(dir, "coston2", {
      COSTON2_RPC_URL: rpc.url,
      VERIFY_SUBMIT_DELAY_MS: "0",
    });
    assert.notEqual(status, 0);
    assert.match(output, /answers chain 11155111, but coston2 is chain 114/);
    assert.equal(calls(log).length, 0, "nothing may be submitted against the wrong chain");
  } finally {
    await rpc.close();
  }
});

void test("the wait belongs to the explorer about to be submitted to", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  // Per contract the order is blockscout, etherscan, sourcify. Only the first carries a long
  // wait, so one contract's three submissions land close together and the next contract's first
  // is held back. Seeing exactly three proves both halves: Blockscout's figure is applied, and it
  // is not charged to the other two.
  const landed = await submissionsWithin(
    dir,
    "sepolia",
    {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
    },
    log,
    4_000
  );
  assert.equal(landed, 3);
});

void test("the override replaces every explorer's figure", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  const landed = await submissionsWithin(
    dir,
    "sepolia",
    {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
    },
    log,
    1_500
  );
  assert.equal(landed, 6, "with the wait disabled every submission lands at once");
});

void test("an unusable override is refused before anything is submitted", async () => {
  for (const value of ["20s", "-5"]) {
    const { dir, log } = scratch("coston2");
    const rpc = await startRpc(CHAIN_IDS["coston2"]!);
    const { status, output } = await run(dir, "coston2", {
      COSTON2_RPC_URL: rpc.url,
      VERIFY_SUBMIT_DELAY_MS: value,
    });
    assert.notEqual(status, 0, value);
    assert.match(output, /VERIFY_SUBMIT_DELAY_MS must be a non-negative number/);
    assert.equal(calls(log).length, 0, "nothing may be submitted before the configuration is refused");
  }
});

void test("a blank override reads as unset rather than as no wait", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  const landed = await submissionsWithin(
    dir,
    "sepolia",
    {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "  ",
    },
    log,
    4_000
  );
  assert.equal(landed, 3, "blank must leave each explorer's own figure in place");
});

void test("a refused submission is reported, the others still run, and the exit code says so", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // Sourcify refuses; the two explorers either side of it must be unaffected.
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      FORGE_FAIL_WHEN: "sourcify",
    });

    // A batch that stopped at the first refusal would leave the rest unattempted, and a run that
    // swallowed the code would report a clean verification while two submissions had failed.
    assert.equal(calls(log).length, 6, "every submission is attempted regardless");
    assert.notEqual(status, 0, "the exit code must carry the failure");
    assert.match(output, /2 of 6 submission\(s\) failed/);
    assert.doesNotMatch(output, /All 6 submission\(s\) succeeded/);
    // Named individually, so an operator knows which explorer to re-run rather than the whole set.
    assert.match(output, new RegExp(`${DVN}\\) on sourcify`));
    assert.match(output, new RegExp(`${FEE_LIB}\\) on sourcify`));
  } finally {
    await rpc.close();
  }
});

void test("the wait still falls between submissions when one is refused", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // Blockscout refuses this time. Its wait precedes the attempt, so a refusal must not let the
    // next contract's Blockscout submission follow immediately - which is exactly what would
    // happen if the spacing had been hung off a successful call.
    const landed = await submissionsWithin(
      dir,
      "sepolia",
      {
        SEPOLIA_RPC_URL: rpc.url,
        ETHERSCAN_API_KEY: "etherscan-key",
        FORGE_FAIL_WHEN: "blockscout",
      },
      log,
      4_000
    );
    assert.equal(landed, 3, "one contract's three, then the wait, refusal or not");
  } finally {
    await rpc.close();
  }
});

void test("a recorded contract with no source in this repo is skipped, not failed", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    // A record may name something this repo does not build - a dependency deployed alongside.
    fs.writeFileSync(
      path.join(dir, "deployment/deploys/coston2.json"),
      JSON.stringify([
        { name: "FdcVerifierDVN", contractName: "FdcVerifierDVN.sol", address: DVN },
        { name: "SomeoneElses", contractName: "SomeoneElses.sol", address: FEE_LIB },
      ])
    );
    const { status, output } = await run(dir, "coston2", {
      COSTON2_RPC_URL: rpc.url,
      VERIFY_SUBMIT_DELAY_MS: "0",
    });
    assert.equal(status, 0, "an absent source is not a failure");
    assert.match(output, /Skipping .*no source in this repo/);
    // Only the contract that has source is submitted, on both of Coston2's verifiers.
    assert.equal(calls(log).length, 2);
    for (const call of calls(log)) {
      assert.ok(call.argv.includes(DVN), "the skipped address must not be submitted");
    }
  } finally {
    await rpc.close();
  }
});

// ── Constructor arguments ──────────────────────────────────────────────────
//
// Recovering them means finding a contract's initcode in a forge broadcast and
// stripping the compiled creation code off the front. Every case below is a way
// that can go wrong, and each was a real defect before it was a test.

const CREATION = "0x60806040";
const ARGS = "00".repeat(32);

/** An artifact with the given creation code and constructor arity. */
function writeArtifact(dir: string, contractName: string, creation: string, inputs: number): void {
  const at = path.join(dir, `artifacts/${contractName}.sol`);
  fs.mkdirSync(at, { recursive: true });
  fs.writeFileSync(
    path.join(at, `${contractName}.json`),
    JSON.stringify({
      abi: [{ type: "constructor", inputs: Array.from({ length: inputs }, () => ({ type: "address" })) }],
      bytecode: { object: creation },
    })
  );
}

/** A broadcast record under a named script, with the transactions given. */
function writeBroadcast(
  dir: string,
  script: string,
  chainId: number,
  transactions: unknown[],
  file = "run-latest.json"
): void {
  const at = path.join(dir, `broadcast/${script}/${chainId}`);
  fs.mkdirSync(at, { recursive: true });
  const receipts = (transactions as { hash?: string; mined?: boolean; logs?: unknown[] }[])
    .filter((tx) => tx.hash !== undefined && tx.mined !== false)
    .map((tx) => ({ transactionHash: tx.hash, status: "0x1", logs: tx.logs ?? [] }));
  fs.writeFileSync(path.join(at, file), JSON.stringify({ chain: chainId, transactions, receipts }));
}

const created = (hash: string, type: string, address: string, input: string, mined = true) => ({
  hash,
  mined,
  transactionType: type,
  contractAddress: address,
  transaction: { input },
});

const FACTORY = "0x51a24b38b2a5793f65258fd37ee92706fadefe96";
const CONTRACT_DEPLOYED = keccak256(stringToBytes("ContractDeployed(address,bytes32,address)"));
const DEPLOYER = "0xe5df05a88d575bb5c86005e1a67c6af50ec3a7c1";
const SALT = `0x${"99".repeat(32)}` as const;

/** A ContractDeployed log; unless overridden, the one the factory emits for factoryCall's own deployment. */
const deployedLog = (
  deployed: string,
  over: { address?: string; topic?: string; deployer?: string; salt?: string } = {}
) => ({
  address: over.address ?? FACTORY,
  topics: [over.topic ?? CONTRACT_DEPLOYED, pad((over.deployer ?? DEPLOYER) as `0x${string}`), over.salt ?? SALT],
  data: pad(deployed.toLowerCase() as `0x${string}`),
});

/**
 * DEPLOYER calling the CREATE3 factory with SALT, as forge records it under
 * --skip-simulation: no additionalContracts unless given, so the deployment
 * shows only in the call's input and the receipt's logs.
 */
const factoryCall = (hash: string, initCode: string, logs: unknown[], additionalContracts?: unknown[]) => ({
  hash,
  transactionType: "CALL",
  contractAddress: FACTORY,
  transaction: {
    from: DEPLOYER,
    input: encodeFunctionData({
      abi: parseAbi(["function deploy(bytes32 _salt, bytes _initCode) payable returns (address)"]),
      args: [SALT, initCode as `0x${string}`],
    }),
  },
  logs,
  ...(additionalContracts === undefined ? {} : { additionalContracts }),
});

/** The arguments the runner handed forge for one contract, from the stub's log. */
function argsFor(log: string, contractName: string): string {
  const call = calls(log).find((c) => c.argv.some((a) => a.endsWith(`:${contractName}`)));
  if (call === undefined) {
    return "not submitted";
  }
  const at = call.argv.indexOf("--constructor-args");
  if (at !== -1) {
    return call.argv[at + 1] ?? "";
  }
  return call.argv.includes("--guess-constructor-args") ? "guess" : "none";
}

void test("a constructor taking nothing is submitted with no arguments and no guess", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    // No inputs in the ABI, so there is nothing to look up and nothing to guess.
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 0);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), "none");
  } finally {
    await rpc.close();
  }
});

void test("arguments come from a direct CREATE in any script's record", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    // A record from a differently named script: the lookup must not be tied to one.
    writeBroadcast(dir, "SomeOtherScript.s.sol", 114, [created("0xaa", "CREATE", DVN, CREATION + ARGS)]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), `0x${ARGS}`);
  } finally {
    await rpc.close();
  }
});

void test("a CREATE2's salt is not mistaken for its arguments", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    // forge puts the 32-byte salt in front of the initcode for a CREATE2.
    const salt = "11".repeat(32);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [
      created("0xbb", "CREATE2", DVN, `0x${salt}${CREATION.slice(2)}${ARGS}`),
    ]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), `0x${ARGS}`);
  } finally {
    await rpc.close();
  }
});

void test("a CREATE3 deployment forge did not trace supplies its arguments from the factory call", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [factoryCall("0xf1", CREATION + ARGS, [deployedLog(DVN)])]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), `0x${ARGS}`);
  } finally {
    await rpc.close();
  }
});

void test("a ContractDeployed event from a contract other than the one called names nothing", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [
      factoryCall("0xf2", CREATION + ARGS, [deployedLog(DVN, { address: "0x" + "12".repeat(20) })]),
    ]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), "guess");
  } finally {
    await rpc.close();
  }
});

void test("another event from the factory naming the address is not a deployment", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    const other = keccak256(stringToBytes("Other(address,bytes32,address)"));
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [
      factoryCall("0xf3", CREATION + ARGS, [deployedLog(DVN, { topic: other })]),
    ]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), "guess");
  } finally {
    await rpc.close();
  }
});

void test("a deployment nested inside the factory call is not given the call's arguments", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    // The outer proxy's constructor deploys another through the same factory:
    // same emitter, same event, but the deployer is the outer proxy.
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    writeArtifact(dir, "FdcDVNFeeLib", CREATION, 1);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [
      factoryCall("0xf4", CREATION + ARGS, [deployedLog(FEE_LIB, { deployer: DVN }), deployedLog(DVN)]),
    ]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcDVNFeeLib"), "guess");
    assert.equal(argsFor(log, "FdcVerifierDVN"), `0x${ARGS}`);
  } finally {
    await rpc.close();
  }
});

void test("a factory event for another salt is not this call's deployment", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [
      factoryCall("0xf5", CREATION + ARGS, [deployedLog(DVN, { salt: `0x${"77".repeat(32)}` })]),
    ]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), "guess");
  } finally {
    await rpc.close();
  }
});

void test("a nested deployment forge traced keeps its own arguments", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    // With the call traced, additionalContracts holds both deployments; the
    // nested event must not add the outer call's arguments as a rival.
    const inner = "33".repeat(32);
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    writeArtifact(dir, "FdcDVNFeeLib", CREATION, 1);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [
      factoryCall(
        "0xf6",
        CREATION + ARGS,
        [deployedLog(FEE_LIB, { deployer: DVN, salt: `0x${"77".repeat(32)}` }), deployedLog(DVN)],
        [
          { address: DVN, initCode: CREATION + ARGS },
          { address: FEE_LIB, initCode: CREATION + inner },
        ]
      ),
    ]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcDVNFeeLib"), `0x${inner}`);
    assert.equal(argsFor(log, "FdcVerifierDVN"), `0x${ARGS}`);
  } finally {
    await rpc.close();
  }
});

void test("a transaction that was never mined supplies no arguments", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    // An interrupted run leaves this behind; a later run can put a different
    // contract at the same address, so its arguments were never real.
    const wrong = "ff".repeat(32);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [created("0xcc", "CREATE", DVN, CREATION + wrong, false)]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), "guess");
  } finally {
    await rpc.close();
  }
});

void test("a build that has moved since the deployment guesses rather than aborting", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    // The recorded initcode was built from different settings - a remapping
    // change is enough, since the metadata hash ends the creation code. Both
    // contracts must still be submitted.
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    writeArtifact(dir, "FdcDVNFeeLib", CREATION, 1);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [created("0xdd", "CREATE", DVN, `0xdeadbeef${ARGS}`)]);
    const { status, output } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0, "a moved build must not abort the batch");
    assert.equal(argsFor(log, "FdcVerifierDVN"), "guess");
    assert.match(output, /deployed from a different build than the current artifacts/);
    assert.equal(calls(log).length, 4, "both contracts still reach both verifiers");
  } finally {
    await rpc.close();
  }
});

void test("a run the chain's next deployment archived still supplies its arguments", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    // Production first, then the staging stack from the same script: forge moves the first run to
    // its timestamp, and run-latest.json now holds only the second.
    writeBroadcast(
      dir,
      "DeployDvnStack.s.sol",
      114,
      [created("0xa1", "CREATE", DVN, CREATION + ARGS)],
      "run-1790000000000.json"
    );
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [created("0xa2", "CREATE", FEE_LIB, CREATION + ARGS)]);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), `0x${ARGS}`);
  } finally {
    await rpc.close();
  }
});

void test("the latest run and its own archive are one deployment, not two", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    // forge writes every run twice: under its timestamp and as run-latest.json.
    const deployment = [created("0xa3", "CREATE", DVN, CREATION + ARGS)];
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, deployment, "run-1790000000000.json");
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, deployment);
    const { status } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), `0x${ARGS}`);
  } finally {
    await rpc.close();
  }
});

void test("two different recorded deployments of one address are not chosen between", async () => {
  const { dir, log } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [created("0xee", "CREATE", DVN, CREATION + ARGS)]);
    writeBroadcast(dir, "Redeploy.s.sol", 114, [created("0xef", "CREATE", DVN, CREATION + "22".repeat(32))]);
    const { status, output } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.equal(status, 0);
    assert.equal(argsFor(log, "FdcVerifierDVN"), "guess", "ambiguity must not be resolved by record order");
    // The reason is the diagnosis: an operator reading this needs to know the
    // records disagree, not that none was found.
    assert.match(output, /2 different recorded deployments/);
  } finally {
    await rpc.close();
  }
});

void test("source an explorer already holds is not submitted again", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    const started = Date.now();
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      ...asking(dir, { default: "published" }),
    });

    assert.equal(calls(log).length, 0, "nothing may be submitted when every explorer already has it");
    assert.equal(queries(dir).length, 6, "both contracts are asked about on all three explorers");
    assert.equal(status, 0, "a run with nothing to do has succeeded, not failed");
    assert.match(output, /6 submission\(s\) skipped/);
    assert.match(output, /already has source on blockscout \(eth-sepolia\.blockscout\.com\) \(full match\)/);
    assert.doesNotMatch(output, /submission\(s\) succeeded/, "no submission was made to succeed");

    // The skip has to skip the wait too, or it saves nothing: Blockscout's own figure is twenty
    // seconds, and a run that still paid it per contract would be slower than it is useful.
    assert.ok(Date.now() - started < 10_000, "a fully published run must not pay the submission waits");
  } finally {
    await rpc.close();
  }
});

void test("the skip is per explorer, not per contract", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // The case the record is full of: Sourcify holds everything, Etherscan and Blockscout do not.
    // Skipping the contract outright would leave the two that need it unpublished.
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { sourcify: "published", default: "absent" }),
    });

    assert.equal(status, 0);
    assert.deepEqual(
      verifiers(log),
      // forge is given no --verifier for Etherscan, so its submissions read as the default.
      ["blockscout", "default", "blockscout", "default"],
      "every explorer missing it is submitted to, and only Sourcify is spared"
    );
    assert.match(output, /2 submission\(s\) skipped/);
    assert.match(output, /All 4 submission\(s\) succeeded/);
  } finally {
    await rpc.close();
  }
});

void test("a partial match counts as source and is left alone", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // It verifies the bytecode and differs only in metadata, and nothing here could improve it:
    // a resubmission would have to come from the build that produced the deployment.
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      ...asking(dir, { default: "partial" }),
    });

    assert.equal(calls(log).length, 0);
    assert.equal(status, 0);
    assert.match(output, /already has source on blockscout \(eth-sepolia\.blockscout\.com\) \(partial match\)/);
    assert.match(output, /already has source on sourcify \(match\)/);
  } finally {
    await rpc.close();
  }
});

void test("an explorer refusing the question is not read as having no source", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // Etherscan refuses with a 200 carrying `status: "0"`, which is why the body is read rather
    // than the code. Submitting anyway is the safe direction - the wrong one is silently deciding
    // there is no source and reporting a clean run.
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { etherscan: "throttled", default: "published" }),
    });

    assert.equal(status, 0);
    assert.deepEqual(verifiers(log), ["default", "default"], "the refusal submits, the answers do not");
    assert.match(output, /would not say whether .* has source: Max rate limit reached/);
  } finally {
    await rpc.close();
  }
});

void test("a 200 that is not JSON is not read as source", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // Blockscout serves an HTML error page with a 200 often enough that trusting the code alone
    // would skip a contract that has nothing published at all.
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { blockscout: "garbage", default: "published" }),
    });

    assert.equal(status, 0);
    assert.deepEqual(verifiers(log), ["blockscout", "blockscout"]);
    assert.match(output, /would not say whether .* has source: 200 with a body that is not JSON/);
  } finally {
    await rpc.close();
  }
});

void test("an unreachable explorer is retried once, then submitted to", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { sourcify: "offline", default: "published" }),
    });

    assert.equal(status, 0);
    assert.deepEqual(verifiers(log), ["sourcify", "sourcify"]);
    // Two queries per contract: an explorer that drops one request is usually still there for the
    // next, and giving up on the first would submit far more often than it needs to.
    assert.equal(queries(dir).filter((query) => query.explorer === "sourcify").length, 4);
    assert.match(output, /would not say whether .* has source: fetch failed/);
  } finally {
    await rpc.close();
  }
});

void test("the queries are spaced even when nothing is submitted", async () => {
  const { dir } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // A submission's own wait usually spaces what follows it. When every submission is skipped
    // there is no such wait, and firing every query at one host back to back is how a run gets
    // itself throttled - at which point it submits, which is the work the skip exists to avoid.
    await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      ...asking(dir, { default: "published" }),
    });

    const blockscout = queries(dir).filter((query) => query.explorer === "blockscout");
    assert.equal(blockscout.length, 2);
    assert.ok(
      blockscout[1]!.at - blockscout[0]!.at >= 900,
      `two queries to one host landed ${blockscout[1]!.at - blockscout[0]!.at}ms apart`
    );
  } finally {
    await rpc.close();
  }
});

void test("a body that parses but is not an object submits rather than ending the run", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // `null` is valid JSON, and every reader goes straight into the object it expects. Left
    // unguarded the throw would not fail one query - it would abandon the whole batch, after the
    // earlier contracts had already been submitted.
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { blockscout: "null-body", default: "published" }),
    });

    assert.equal(status, 0, "the run must finish, not die on the reply");
    assert.deepEqual(verifiers(log), ["blockscout", "blockscout"]);
    assert.match(output, /would not say whether .* has source: 200 with a body that is not an object/);
  } finally {
    await rpc.close();
  }
});

void test("a refusal is spaced before it is submitted into, even as the run's first submission", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // The first submission of a run has nothing to space itself from, so it normally goes
    // immediately. An explorer that just refused the query is the exception: submitting into a
    // window it is already at the edge of is how the throttling gets worse, not better.
    const { status } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "2000",
      ...asking(dir, { blockscout: "throttled", default: "published" }),
    });

    assert.equal(status, 0);
    // Measured from the query rather than from the process, which also carries node's startup.
    const firstQuery = queries(dir)[0]!.at;
    const firstSubmission = calls(log)[0]!.at;
    assert.ok(
      firstSubmission - firstQuery >= 1_800,
      `the first submission followed the refusal after ${firstSubmission - firstQuery}ms`
    );
  } finally {
    await rpc.close();
  }
});

void test("a query that retried inside itself still spaces the next one", async () => {
  const { dir } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // The retry has already gone to the host a second time. Pacing the next query from when the
    // first request left would let it follow that retry with no gap at all - the burst the
    // spacing exists to prevent, arriving by the path meant to survive it.
    await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      ...asking(dir, { blockscout: "throttled-once", default: "published" }),
    });

    // The mode refuses each address once, so both contracts cost two requests. The gap that
    // matters is between the first contract's retry and the second contract's first request.
    const blockscout = queries(dir).filter((query) => query.explorer === "blockscout");
    assert.equal(blockscout.length, 4);
    assert.ok(
      blockscout[2]!.at - blockscout[1]!.at >= 900,
      `the retry was followed after ${blockscout[2]!.at - blockscout[1]!.at}ms`
    );
  } finally {
    await rpc.close();
  }
});

void test("an array body is not read as an answer either", async () => {
  const { dir, log } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // The quieter half of the same problem: `typeof []` is "object", so it survives that check,
    // and the field each reader wants is simply missing - which would read as "no source here"
    // rather than as a reply nobody understood, and submit without the wait a refusal earns.
    const started = Date.now();
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "2000",
      ...asking(dir, { blockscout: "array-body", default: "published" }),
    });

    assert.equal(status, 0);
    assert.deepEqual(verifiers(log), ["blockscout", "blockscout"]);
    assert.match(output, /would not say whether .* has source: 200 with a body that is not an object/);
    // Classified as absent it would have submitted at once, the run's first submission having
    // nothing to space itself from.
    assert.ok(calls(log)[0]!.at - started >= 1_800, "an unreadable reply must still buy the wait");
  } finally {
    await rpc.close();
  }
});

/** A runtime ending in metadata shaped as solc writes it, so a build differs by its hash alone. */
function runtimeCode(hashByte: string): string {
  return `0x60806040${"5b".repeat(8)}a26469706673 5822${hashByte.repeat(34)}64736f6c6343000823 0033`.replace(/ /g, "");
}

/** An artifact carrying the runtime this tree compiled, with no constructor to look up. */
/** The source files and remappings a build saw. */
const SOURCES: Record<string, string> = {
  "contracts/dvn/implementation/FdcVerifierDVN.sol": "contract FdcVerifierDVN {}",
  "dependencies/dep/Lib.sol": "library Lib {}",
};
const REMAPPINGS = ["forge-std/=dependencies/forge-std/src/", "dep/=dependencies/dep/"];

/** Compiler inputs as a build's metadata records them: each source by its hash. */
function recordedInputs(sources = SOURCES, remappings = REMAPPINGS): unknown {
  const hashed = Object.entries(sources).map(([file, content]) => [
    file,
    { keccak256: keccak256(stringToBytes(content)) },
  ]);
  return { settings: { remappings }, sources: Object.fromEntries(hashed) };
}

/** The same inputs as forge would submit them: each source by its content. */
function submittedInputs(sources = SOURCES, remappings = REMAPPINGS): unknown {
  const shown = Object.entries(sources).map(([file, content]) => [file, { content }]);
  return { settings: { remappings }, sources: Object.fromEntries(shown) };
}

const INPUTS = recordedInputs();
const SUBMITTED = submittedInputs();

/** The environment that makes the forge stub answer with these inputs. */
function forgeShows(inputs: unknown): Record<string, string> {
  return { FORGE_STANDARD_JSON: JSON.stringify(inputs) };
}

/** How many times the run asked forge what it would submit. */
function inputsAsked(dir: string): number {
  const log = path.join(dir, "inputs.log");
  return fs.existsSync(log) ? fs.readFileSync(log, "utf8").split("\n").filter(Boolean).length : 0;
}

/** `inputs` null writes an artifact with no recorded metadata at all. */
function writeRuntime(dir: string, contractName: string, runtime: string, inputs: unknown = INPUTS): void {
  const at = path.join(dir, `artifacts/${contractName}.sol`);
  fs.mkdirSync(at, { recursive: true });
  fs.writeFileSync(
    path.join(at, `${contractName}.json`),
    JSON.stringify({
      abi: [],
      bytecode: { object: "0x00" },
      deployedBytecode: { object: runtime, immutableReferences: {} },
      ...(inputs === null ? {} : { rawMetadata: JSON.stringify(inputs) }),
    })
  );
}

/** The submissions made for one address, by verifier. */
function submittedFor(log: string, address: string): string[] {
  return calls(log)
    .filter((call) => call.argv[1]?.toLowerCase() === address.toLowerCase())
    .map((call) => {
      const at = call.argv.indexOf("--verifier");
      return at === -1 ? "default" : (call.argv[at + 1] ?? "default");
    });
}

void test("a partial match this tree built is resubmitted to each explorer holding one", async () => {
  const { dir, log } = scratch("sepolia");
  // The DVN's deployed code is the local build byte for byte, and forge would submit that build's
  // own inputs; the fee lib has no artifact here, so whether this tree built it cannot be known.
  writeRuntime(dir, "FdcVerifierDVN", runtimeCode("aa"));
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!, { [DVN.toLowerCase()]: runtimeCode("aa") });
  try {
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...forgeShows(SUBMITTED),
      ...asking(dir, { blockscout: "partial", sourcify: "partial", default: "published" }),
    });

    assert.equal(status, 0);
    assert.deepEqual(submittedFor(log, DVN), ["blockscout", "sourcify"], "each partial match is upgraded");
    assert.deepEqual(submittedFor(log, FEE_LIB), [], "without its artifact, a partial match is left alone");
    assert.match(output, /has only a partial match on blockscout .* and this tree built it - resubmitting/);
  } finally {
    await rpc.close();
  }
});

void test("a partial match is kept when this tree did not build the deployment", async () => {
  const { dir, log } = scratch("sepolia");
  // The same code with another build's metadata: resubmitting could not do better than partial.
  writeRuntime(dir, "FdcVerifierDVN", runtimeCode("aa"));
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!, { [DVN.toLowerCase()]: runtimeCode("bb") });
  try {
    const { status } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { blockscout: "partial", sourcify: "partial", default: "published" }),
    });

    assert.equal(status, 0);
    assert.equal(calls(log).length, 0);
  } finally {
    await rpc.close();
  }
});

void test("a full match is never resubmitted, even from the very build that made it", async () => {
  const { dir, log } = scratch("sepolia");
  writeRuntime(dir, "FdcVerifierDVN", runtimeCode("aa"));
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!, { [DVN.toLowerCase()]: runtimeCode("aa") });
  try {
    const { status } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...forgeShows(SUBMITTED),
      ...asking(dir, { default: "published" }),
    });

    assert.equal(status, 0);
    assert.equal(calls(log).length, 0);
    // Only a partial match raises the question at all.
    assert.equal(rpc.codeReads(), 0, "the chain is not read for a contract with only full matches");
    assert.equal(inputsAsked(dir), 0, "nor is forge asked what it would submit");
  } finally {
    await rpc.close();
  }
});

void test("the chain and forge are asked about a contract once, however many explorers hold a partial match", async () => {
  const { dir } = scratch("sepolia");
  writeRuntime(dir, "FdcVerifierDVN", runtimeCode("aa"));
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!, { [DVN.toLowerCase()]: runtimeCode("aa") });
  try {
    await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...forgeShows(SUBMITTED),
      ...asking(dir, { default: "partial" }),
    });
    // Three explorers answer partial for the DVN; the fee lib, with no artifact, is never read.
    assert.equal(rpc.codeReads(), 1);
    assert.equal(inputsAsked(dir), 1);
  } finally {
    await rpc.close();
  }
});

void test("a partial match kept because the local build differs ends the run naming the contract", async () => {
  const { dir } = scratch("sepolia");
  // The same code, another build's metadata: stale artifacts look exactly like this, and so does
  // a deployment from an older commit, so the advice has to cover both.
  writeRuntime(dir, "FdcVerifierDVN", runtimeCode("aa"));
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!, { [DVN.toLowerCase()]: runtimeCode("bb") });
  try {
    const { output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { blockscout: "partial", sourcify: "partial", default: "published" }),
    });
    assert.match(output, /The local build is not what was deployed for: FdcVerifierDVN\./);
    assert.match(output, /forge build --force/);
    assert.match(output, /verify from the commit that deployed/);
  } finally {
    await rpc.close();
  }
});

void test("constructor arguments guessed because the recorded build differs end the run the same way", async () => {
  const { dir } = scratch("coston2");
  const rpc = await startRpc(CHAIN_IDS["coston2"]!);
  try {
    // The DVN's recorded initcode is another build's; the fee lib is simply unrecorded, which is
    // not a mismatch and must not be named.
    writeArtifact(dir, "FdcVerifierDVN", CREATION, 1);
    writeArtifact(dir, "FdcDVNFeeLib", CREATION, 1);
    writeBroadcast(dir, "DeployDvnStack.s.sol", 114, [created("0xdd", "CREATE", DVN, `0xdeadbeef${ARGS}`)]);
    const { output } = await run(dir, "coston2", { COSTON2_RPC_URL: rpc.url, VERIFY_SUBMIT_DELAY_MS: "0" });
    assert.match(output, /The local build is not what was deployed for: FdcVerifierDVN\./);
  } finally {
    await rpc.close();
  }
});

void test("a contract with no local artifact is not reported as a different build", async () => {
  const { dir } = scratch("sepolia");
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    // Nothing to compare is not evidence of another build, and saying otherwise would send the
    // operator off to rebuild for nothing.
    const { output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { default: "partial" }),
    });
    assert.doesNotMatch(output, /local build is not what was deployed/);
  } finally {
    await rpc.close();
  }
});

void test("an address with no code is not reported as a different build", async () => {
  const { dir } = scratch("sepolia");
  // An artifact, but nothing at the address to compare it with.
  writeRuntime(dir, "FdcVerifierDVN", runtimeCode("aa"));
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!);
  try {
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { default: "partial" }),
    });
    assert.equal(status, 0, "no code must read as unknown, not crash the run");
    assert.doesNotMatch(output, /local build is not what was deployed/);
  } finally {
    await rpc.close();
  }
});

/** A partial-match run on Sepolia for a DVN this tree built, with forge showing `shown`. */
async function keptOrResubmitted(
  built: unknown,
  shown: Record<string, string>
): Promise<{ status: number | null; output: string; submitted: string[] }> {
  const { dir, log } = scratch("sepolia");
  writeRuntime(dir, "FdcVerifierDVN", runtimeCode("aa"), built);
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!, { [DVN.toLowerCase()]: runtimeCode("aa") });
  try {
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...shown,
      ...asking(dir, { blockscout: "partial", sourcify: "partial", default: "published" }),
    });
    return { status, output, submitted: submittedFor(log, DVN) };
  } finally {
    await rpc.close();
  }
}

void test("a partial match this tree built is kept when forge would submit other remappings", async () => {
  // What this repository's build does today: remappings recorded context-prefixed, submitted bare.
  const built = recordedInputs(
    SOURCES,
    REMAPPINGS.map((r) => `:${r}`)
  );
  const { status, output, submitted } = await keptOrResubmitted(built, forgeShows(SUBMITTED));
  assert.equal(status, 0, "a kept partial match is not a failure");
  assert.deepEqual(submitted, [], "a submission that cannot reproduce the build could only fail");
  assert.match(output, /Partial matches kept for: FdcVerifierDVN\./);
});

void test("a partial match this tree built is kept when forge would submit other sources", async () => {
  const [first] = Object.entries(SOURCES);
  const shown = submittedInputs(Object.fromEntries([first!]));
  const { submitted } = await keptOrResubmitted(INPUTS, forgeShows(shown));
  assert.deepEqual(submitted, []);
});

void test("a partial match this tree built is kept when forge will not say what it would submit", async () => {
  // Uncertain answers no: forge failing to show its input is not a license to submit blind.
  const { status, submitted } = await keptOrResubmitted(INPUTS, {});
  assert.equal(status, 0);
  assert.deepEqual(submitted, []);
});

void test("the same remappings in another order still reproduce the build", async () => {
  const shown = submittedInputs(SOURCES, [...REMAPPINGS].reverse());
  const { submitted } = await keptOrResubmitted(INPUTS, forgeShows(shown));
  assert.deepEqual(submitted, ["blockscout", "sourcify"]);
});

void test("a partial match this tree built is kept when its artifact records no metadata", async () => {
  // Nothing to compare forge's input against, so no way to know a submission would help.
  const { submitted } = await keptOrResubmitted(null, forgeShows(SUBMITTED));
  assert.deepEqual(submitted, []);
});

void test("a partial match this tree built is kept when a source has changed since the build", async () => {
  // The same files at the same paths, one edited after the artifacts were written: the artifacts
  // still match the deployment, but forge would submit the edit.
  const edited = submittedInputs({ ...SOURCES, "dependencies/dep/Lib.sol": "library Lib { uint256 x; }" });
  const { submitted } = await keptOrResubmitted(INPUTS, forgeShows(edited));
  assert.deepEqual(submitted, []);
});

void test("a failing code read is unknown, and the rest of the batch still runs", async () => {
  const { dir, log } = scratch("sepolia");
  writeRuntime(dir, "FdcVerifierDVN", runtimeCode("aa"));
  const rpc = await startRpc(CHAIN_IDS["sepolia"]!, { [DVN.toLowerCase()]: "ERROR" });
  try {
    // The DVN comes first and its read fails; the fee lib after it still has a submission due.
    const { status, output } = await run(dir, "sepolia", {
      SEPOLIA_RPC_URL: rpc.url,
      ETHERSCAN_API_KEY: "etherscan-key",
      VERIFY_SUBMIT_DELAY_MS: "0",
      ...asking(dir, { [`blockscout@${FEE_LIB}`]: "absent", default: "partial" }),
    });
    assert.equal(status, 0, "one failed read must not end the run");
    assert.deepEqual(submittedFor(log, FEE_LIB), ["blockscout"], "the contract after it was still handled");
    assert.deepEqual(submittedFor(log, DVN), [], "not knowing the build is not a reason to resubmit");
    assert.doesNotMatch(output, /local build is not what was deployed/, "nor evidence of another build");
  } finally {
    await rpc.close();
  }
});
