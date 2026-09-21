import { execFileSync } from "node:child_process";
import fs from "node:fs";
import { globSync } from "node:fs";
import { createPublicClient, http } from "viem";

// Source verification on the block explorers, driven by the curated record
// save-deployed-addresses.ts writes. Separate from verify-deployment.ts,
// which checks that the chain agrees with the manifest: this one publishes
// the source behind the addresses that record already blessed, so it can
// only ever verify what a completed, verified run produced.
//
// Every verifier a chain has is submitted to, not just one: a reader who
// arrives at Etherscan should not see unverified source because we happened to
// publish to Blockscout, and Sourcify holds a record no explorer owns. Re-runnable, since --skip-is-verified-check
// resubmits rather than aborting, and failures are collected per explorer
// and reported at the end instead of stopping the batch.

interface Explorer {
  label: string;
  args: string[];
  // How long to wait before submitting to THIS explorer. Rate limits are per
  // host, so the wait that matters is the one the next submission is about to
  // meet, not one figure for the whole run.
  delayMs: number;
}

// Blockscout's is the figure that forced spacing on the run at all. A key does
// not shorten it: an instance raises the limit only where it honours one, and
// the public Sepolia instance evidently does not, so a run that shortened its
// wait on seeing a key would fail rather than finish sooner.
const BLOCKSCOUT_DELAY_MS = 20_000;

// Etherscan's free tier allows several calls a second and Sourcify is
// generous; paying Blockscout's figure for them was most of a run's waiting.
const DEFAULT_SUBMIT_DELAY_MS = 1_000;

// Blockscout's API is Etherscan-compatible, so its key travels in the flag
// forge names for Etherscan. Limits vary by instance: the public Sepolia one
// refused keyless submissions after the first couple, while the Flare
// instances have taken keyless runs - so a keyless run says so and proceeds.
function blockscout(url: string): Explorer {
  const args = ["--verifier", "blockscout", "--verifier-url", url];
  const key = process.env["BLOCKSCOUT_API_KEY"];
  if (key) {
    args.push("--etherscan-api-key", key);
  } else {
    console.log(`  (no BLOCKSCOUT_API_KEY - keyless submissions may be rate-limited on some instances)`);
  }
  return { label: `blockscout (${new URL(url).host})`, args, delayMs: BLOCKSCOUT_DELAY_MS };
}

// Chain-agnostic, keyless, and owned by no explorer, so the record outlives
// any one of them losing or rebuilding its index. Named explicitly on every
// chain rather than relied on: forge reaches Sourcify by itself only when no
// verifier and no Etherscan key are given, which is neither path here.
// Only for chains Sourcify lists; submitting to one it does not support would
// fail the run for nothing.
function sourcify(): Explorer {
  return { label: "sourcify", args: ["--verifier", "sourcify"], delayMs: DEFAULT_SUBMIT_DELAY_MS };
}

// One Etherscan V2 key covers every chain they support, so the same variable
// serves Sepolia and Base Sepolia alike. Absent, that explorer is skipped
// with a note rather than failing the run.
function etherscan(chain: string): Explorer | undefined {
  const key = process.env["ETHERSCAN_API_KEY"];
  if (!key) {
    console.log(`  (no ETHERSCAN_API_KEY - skipping Etherscan for ${chain})`);
    return undefined;
  }
  return {
    label: "etherscan",
    args: ["--chain", chain, "--etherscan-api-key", key],
    delayMs: DEFAULT_SUBMIT_DELAY_MS,
  };
}

function explorersFor(name: string): (Explorer | undefined)[] {
  switch (name) {
    // Flare chains have no Etherscan instance: Blockscout at a predictable
    // host and no key, plus Sourcify wherever it lists the chain. Coston is
    // the exception - Sourcify does not list chain 16 - so it stays Blockscout
    // only, and its source lives in one database.
    case "coston2":
      return [blockscout("https://coston2-explorer.flare.network/api/"), sourcify()];
    case "coston":
      return [blockscout("https://coston-explorer.flare.network/api/")];
    case "flare":
      return [blockscout("https://flare-explorer.flare.network/api/"), sourcify()];
    case "songbird":
      return [blockscout("https://songbird-explorer.flare.network/api/"), sourcify()];
    // Sourcify is named here too. It has been reached on these chains without
    // asking, because forge submits there when given no verifier - but that is
    // a side effect of the Etherscan path's shape, and blanking the key
    // fallback below is exactly the kind of change that would silently end it.
    case "sepolia":
      return [blockscout("https://eth-sepolia.blockscout.com/api/"), etherscan("sepolia"), sourcify()];
    case "base-sepolia":
      return [blockscout("https://base-sepolia.blockscout.com/api/"), etherscan("base-sepolia"), sourcify()];
    default:
      return [];
  }
}

interface DeployedContract {
  name: string;
  contractName: string;
  address: string;
}

// Restated from verify-deployment.ts: the broadcast records live under the
// chain id, not the network name.
const CHAIN_IDS: Record<string, number> = {
  coston2: 114,
  coston: 16,
  flare: 14,
  songbird: 19,
  sepolia: 11155111,
  "base-sepolia": 84532,
};

// Public Blockscout instances rate-limit hard: eight submissions back to back
// exhausted the window, and forge's own five retries five seconds apart could
// not outlast it, so every Blockscout submission of a run failed at once.
// Spacing them trades a few minutes for not needing the retries at all.
// Zero disables the wait, for a re-run of one already-verified contract or an
// explorer that does not care.
//
// The operator's override, or undefined to let each explorer ask for what it
// needs. It overrules every explorer rather than refining them: someone naming
// a figure is overruling the judgement, not adjusting it.
//
// Validated rather than coerced, and before any work is done: `Number("20s")`
// is NaN, and a NaN delay would silently skip every wait - removing the
// protection while looking configured. Blank is the other coercion to refuse,
// since `Number("")` is 0, which would read as "no wait" rather than as the
// unset variable it almost certainly is.
const submitDelayMs = ((raw): number | undefined => {
  if (raw === undefined || raw.trim() === "") {
    return undefined;
  }
  const parsed = Number(raw);
  if (!Number.isFinite(parsed) || parsed < 0) {
    throw new Error(`VERIFY_SUBMIT_DELAY_MS must be a non-negative number of milliseconds, got "${raw}"`);
  }
  return parsed;
})(process.env["VERIFY_SUBMIT_DELAY_MS"]);

// Synchronous on purpose: the submissions are execFileSync, and threading
// async through the loop would buy nothing but reordering hazards.
function pause(ms: number): void {
  if (ms > 0) {
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
  }
}

const network = process.argv[2];
if (!network) {
  throw new Error("Usage: tsx verify-contracts.ts <network>");
}
const chainId = CHAIN_IDS[network];
if (chainId === undefined) {
  throw new Error(`Unknown network: ${network} (known: ${Object.keys(CHAIN_IDS).join(", ")})`);
}
const explorers = explorersFor(network).filter((e): e is Explorer => e !== undefined);
if (explorers.length === 0) {
  throw new Error(`No explorer available for ${network}`);
}

// The same env var the deploy wrapper dials.
const rpcEnvVar = `${network.toUpperCase().replace(/-/g, "_")}_RPC_URL`;
const rpcUrl = process.env[rpcEnvVar];
if (!rpcUrl) {
  throw new Error(`${rpcEnvVar} is required`);
}

// ...but naming the variable after the network does not stop it holding
// another chain's URL. forge reads the deployed bytecode through this RPC to
// match it against the source, so a wrong chain fails as if the source were
// wrong. Asked before the first submission, as verify-deployment.ts asks it.
const answeredChainId = await createPublicClient({ transport: http(rpcUrl) }).getChainId();
if (answeredChainId !== chainId) {
  throw new Error(`${rpcEnvVar} answers chain ${answeredChainId}, but ${network} is chain ${chainId}`);
}

// Recovers a contract's constructor arguments from the broadcast record:
// forge lists every contract a transaction created under
// `additionalContracts`, with the initcode it was handed. Stripping the
// compiled creation code off that leaves the encoded arguments exactly -
// no padding to trim, unlike reading them out of the factory's calldata.
// Returns no flag when the contract takes no arguments or the record is
// absent, in which case forge is left to decide.
function constructorArgs(address: string, contractName: string): string[] {
  // Every script's record for this chain, not one script's: a contract may have
  // been deployed by any of them, and a record that does not name it is simply
  // the wrong one to look in.
  const records = globSync(`broadcast/*/${chainId}/run-latest.json`);
  if (records.length === 0) {
    console.log(`  (no broadcast record for chain ${chainId} - letting forge guess)`);
    return ["--guess-constructor-args"];
  }
  const artifactPath = `artifacts/${contractName}.sol/${contractName}.json`;
  const artifact = JSON.parse(fs.readFileSync(artifactPath, "utf8")) as {
    bytecode: { object: string };
  };
  const creationCode = artifact.bytecode.object.toLowerCase();

  interface Created {
    address?: string | undefined;
    initCode?: string | undefined;
  }
  interface BroadcastTx {
    transactionType?: string;
    contractAddress?: string;
    transaction?: { input?: string; data?: string };
    additionalContracts?: Created[];
  }

  for (const record of records) {
    const broadcast = JSON.parse(fs.readFileSync(record, "utf8")) as { transactions: BroadcastTx[] };
    for (const tx of broadcast.transactions) {
      // Two shapes, both of which occur in one run: a contract the script
      // deployed itself is the transaction's own CREATE, while one deployed by
      // another contract - anything through the CREATE3 factory - is listed
      // under additionalContracts. Only a CREATE carries initcode in `input`;
      // a CALL sets contractAddress too, and its input is calldata.
      const candidates: Created[] = [
        ...(tx.transactionType === "CREATE"
          ? [{ address: tx.contractAddress, initCode: tx.transaction?.input ?? tx.transaction?.data }]
          : []),
        ...(tx.additionalContracts ?? []),
      ];
      for (const created of candidates) {
        if (created.address?.toLowerCase() !== address.toLowerCase() || !created.initCode) {
          continue;
        }
        const initCode = created.initCode.toLowerCase();
        if (!initCode.startsWith(creationCode)) {
          throw new Error(
            `${contractName} at ${address}: broadcast initcode does not start with the compiled ` +
              `creation code - rebuild, or the record is from a different build`
          );
        }
        const encoded = initCode.slice(creationCode.length);
        if (encoded.length === 0) {
          return [];
        }
        console.log(`  constructor args from ${record}: ${encoded.length / 2} bytes`);
        return ["--constructor-args", `0x${encoded}`];
      }
    }
  }
  // Named in the record but in no broadcast we hold: guessing is a better
  // answer than submitting no arguments, which silently fails for anything
  // whose constructor takes some.
  console.log(`  (${address} is in no broadcast record for chain ${chainId} - letting forge guess)`);
  return ["--guess-constructor-args"];
}

const recordPath = `deployment/deploys/${network}.json`;
const raw: unknown = JSON.parse(fs.readFileSync(recordPath, "utf8"));
if (!Array.isArray(raw)) {
  throw new Error(`${recordPath} is not an array`);
}
const contracts: DeployedContract[] = raw.map((item) => {
  const record = item as Partial<DeployedContract>;
  if (
    typeof record.name !== "string" ||
    typeof record.contractName !== "string" ||
    typeof record.address !== "string"
  ) {
    throw new Error(`Invalid entry in ${recordPath}: ${JSON.stringify(item)}`);
  }
  return { name: record.name, contractName: record.contractName, address: record.address };
});

console.log(`Verifying ${contracts.length} contract(s) on ${network} at: ${explorers.map((e) => e.label).join(", ")}`);

const failed: string[] = [];
let attempted = 0;
for (const contract of contracts) {
  const contractName = contract.contractName.replace(/\.sol$/, "");
  const matches = globSync(`contracts/**/${contract.contractName}`);
  if (matches.length === 0) {
    console.log(`Skipping ${contract.address} (${contract.contractName}): no source in this repo`);
    continue;
  }
  if (matches.length > 1) {
    throw new Error(`Multiple sources for ${contract.contractName}: ${matches.join(", ")}`);
  }

  // The proxies take constructor arguments; the implementations take none.
  // `--guess-constructor-args` cannot serve the proxies: both land through
  // the CREATE3 factory, and an explorer answers "fetching of constructor
  // arguments is not supported for contracts created by contracts". The
  // broadcast record carries the initcode the factory was handed, so the
  // arguments are recovered exactly instead of guessed. Resolved once and
  // reused across explorers.
  const argsFlag = constructorArgs(contract.address, contractName);

  for (const explorer of explorers) {
    // The wait belongs to the explorer about to be submitted to, not to the
    // run: limits are per host, so Blockscout's twenty seconds must not be
    // charged to Sourcify. Naming it makes a long wait attributable.
    const waitMs = submitDelayMs ?? explorer.delayMs;
    if (attempted > 0 && waitMs > 0) {
      console.log(`\nWaiting ${Math.round(waitMs / 1000)}s before submitting to ${explorer.label}...`);
      pause(waitMs);
    }
    attempted += 1;
    // An argument vector, not a shell string: an RPC URL or a key carrying a
    // space or a shell metacharacter would otherwise split, or run. It also
    // keeps both keys off the command line other processes can read.
    const args = [
      "verify-contract",
      contract.address,
      `${matches[0]}:${contractName}`,
      "--rpc-url",
      rpcUrl,
      ...explorer.args,
      ...argsFlag,
      "--skip-is-verified-check",
      "--watch",
    ];

    console.log(`\nVerifying ${contract.name} at ${contract.address} (${contractName}) on ${explorer.label}`);
    try {
      // The nightly banner would repeat once per submission and bury the
      // result it precedes.
      //
      // ETHERSCAN_API_KEY is blanked rather than left alone: forge falls back
      // to it for ANY verifier's key flag - from the environment, or from the
      // env file forge loads on its own, which is why deleting the variable is
      // not enough - so a keyless Blockscout submission would carry the
      // Etherscan key to Blockscout. Each explorer is handed its own key by
      // argument above, and an explicit empty value is what stops the fallback.
      execFileSync("forge", args, {
        stdio: "inherit",
        env: { ...process.env, FOUNDRY_DISABLE_NIGHTLY_WARNING: "1", ETHERSCAN_API_KEY: "" },
      });
    } catch {
      console.log(`FAILED: ${contract.name} at ${contract.address} on ${explorer.label}`);
      failed.push(`${contract.name} (${contract.address}) on ${explorer.label}`);
    }
  }
}

if (failed.length > 0) {
  console.log(`\n${failed.length} of ${attempted} submission(s) failed:`);
  failed.forEach((entry) => console.log(`  ${entry}`));
  process.exit(1);
}
console.log(`\nAll ${attempted} submission(s) succeeded on ${network}`);
