import { execFileSync } from "node:child_process";
import fs from "node:fs";
import { globSync } from "node:fs";
import { createPublicClient, decodeFunctionData, type Hex, http, keccak256, pad, parseAbi, stringToBytes } from "viem";
import { chainOf, rpcEnvVar } from "./network-name.js";
import { type CompiledRuntime, isExactBuild } from "./reference-build.js";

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
  /** Whether this explorer already holds source for an address. */
  status: (address: string) => Promise<SourceStatus>;
}

/**
 * What an explorer answered about one address.
 *
 * `unknown` is deliberately not folded into `absent`. What follows a missing
 * answer is a submission, so reading a throttled or unreachable explorer as
 * "no source here" would turn a burst of refused queries into a burst of
 * submissions - rebuilding the rate-limiting the spacing below exists to
 * avoid. Unknown therefore submits, but pays the full wait first.
 *
 * `partial` marks source that matches the code but not its metadata - the
 * kind an explorer attaches by itself, matching a new deployment against
 * source already verified elsewhere.
 */
type SourceStatus =
  { state: "published"; detail: string; partial: boolean } | { state: "absent" } | { state: "unknown"; why: string };

// A status query answers in a second or dies; an explorer that hangs must not
// hold the run, since submitting anyway is a perfectly good answer.
const STATUS_TIMEOUT_MS = 10_000;

// Honoured from Retry-After, but not unboundedly: an explorer asking for ten
// minutes is telling us to give up and submit, not to sit there.
const STATUS_RETRY_CAP_MS = 30_000;

/**
 * One GET, retried once when the explorer says it is overloaded.
 *
 * Returns the parsed body and the code beside it, because the two are read
 * together everywhere below: a 404 and a 200 carrying an empty source field
 * are both "no source", while a 429 is not.
 */
async function ask(url: string): Promise<{ code: number; body: unknown } | { why: string }> {
  let lastWhy = "no answer";
  for (let attempt = 0; attempt < 2; attempt += 1) {
    let answer: Awaited<ReturnType<typeof fetch>>;
    try {
      answer = await fetch(url, { signal: AbortSignal.timeout(STATUS_TIMEOUT_MS) });
    } catch (error) {
      lastWhy = error instanceof Error ? error.message : "unreachable";
      pause(attempt === 0 ? 1_000 : 0);
      continue;
    }
    if (answer.status === 429 || answer.status === 503) {
      lastWhy = `${answer.status} from the explorer`;
      pause(attempt === 0 ? retryAfterMs(answer.headers.get("retry-after")) : 0);
      continue;
    }
    // Parsed rather than trusted: Blockscout answers 200 with an HTML error
    // page often enough that `answer.ok` alone would read a failure as source.
    let body: unknown;
    try {
      body = await answer.json();
    } catch {
      return { why: `${answer.status} with a body that is not JSON` };
    }
    // `null` parses, and every reader below reaches straight into the object
    // it expects. Caught here rather than three times over, because the throw
    // would not fail one query - it would abandon the whole batch.
    //
    // An array is the quieter half of the same problem: `typeof []` is
    // "object", so it survives that check, and the field each reader wants is
    // simply undefined - which reads as "no source here" rather than as an
    // answer nobody understood.
    if (body === null || typeof body !== "object" || Array.isArray(body)) {
      return { why: `${answer.status} with a body that is not an object` };
    }
    return { code: answer.status, body };
  }
  return { why: lastWhy };
}

/** Seconds or an HTTP date, as the header is allowed to carry either. */
function retryAfterMs(header: string | null): number {
  if (header === null) {
    return 1_000;
  }
  const seconds = Number(header);
  const ms = Number.isFinite(seconds) ? seconds * 1_000 : Date.parse(header) - Date.now();
  if (!Number.isFinite(ms) || ms <= 0) {
    return 1_000;
  }
  return Math.min(ms, STATUS_RETRY_CAP_MS);
}

// Blockscout's is the figure that forced spacing on the run at all. A key does
// not shorten it: an instance raises the limit only where it honours one, and
// the public Sepolia instance evidently does not, so a run that shortened its
// wait on seeing a key would fail rather than finish sooner.
const BLOCKSCOUT_DELAY_MS = 20_000;

// Etherscan's free tier allows several calls a second and Sourcify is
// generous; paying Blockscout's figure for them was most of a run's waiting.
const DEFAULT_SUBMIT_DELAY_MS = 1_000;

// A status query costs an explorer far less than a submission, but not
// nothing. Skipping a submission skips its wait too, so without a figure of
// its own a run that publishes nothing would put every query to one host back
// to back - and a refused query submits, which is the work the skip exists to
// avoid.
const STATUS_QUERY_DELAY_MS = 1_000;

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
  return {
    label: `blockscout (${new URL(url).host})`,
    args,
    delayMs: BLOCKSCOUT_DELAY_MS,
    status: (address) => blockscoutStatus(url, address),
  };
}

/**
 * Blockscout's own v2 resource rather than its Etherscan-compatible endpoint:
 * that one answers `status: "0"` both for a contract it has no source for and
 * for a caller it is refusing, which is the one distinction worth having here.
 * This resource exists only where there is source, so 404 is the answer.
 */
async function blockscoutStatus(apiBase: string, address: string): Promise<SourceStatus> {
  const base = apiBase.endsWith("/") ? apiBase : `${apiBase}/`;
  const answer = await ask(new URL(`v2/smart-contracts/${address}`, base).toString());
  if ("why" in answer) {
    return { state: "unknown", why: answer.why };
  }
  if (answer.code === 404) {
    return { state: "absent" };
  }
  if (answer.code !== 200) {
    return { state: "unknown", why: `HTTP ${answer.code}` };
  }
  const body = answer.body as { is_verified?: boolean; is_partially_verified?: boolean };
  if (body.is_verified !== true) {
    return { state: "absent" };
  }
  const partial = body.is_partially_verified === true;
  return { state: "published", detail: partial ? "partial match" : "full match", partial };
}

// Chain-agnostic, keyless, and owned by no explorer, so the record outlives
// any one of them losing or rebuilding its index. Named explicitly on every
// chain rather than relied on: forge reaches Sourcify by itself only when no
// verifier and no Etherscan key are given, which is neither path here.
// Only for chains Sourcify lists; submitting to one it does not support would
// fail the run for nothing.
function sourcify(id: number): Explorer {
  return {
    label: "sourcify",
    args: ["--verifier", "sourcify"],
    delayMs: DEFAULT_SUBMIT_DELAY_MS,
    status: (address) => sourcifyStatus(id, address),
  };
}

// The server forge submits to, so the question and the answer concern one
// database.
const SOURCIFY_SERVER = "https://sourcify.dev/server";

/** `match` is Sourcify's partial match; only `exact_match` covers the metadata. */
async function sourcifyStatus(id: number, address: string): Promise<SourceStatus> {
  const answer = await ask(`${SOURCIFY_SERVER}/v2/contract/${id}/${address}`);
  if ("why" in answer) {
    return { state: "unknown", why: answer.why };
  }
  if (answer.code === 404) {
    return { state: "absent" };
  }
  if (answer.code !== 200) {
    return { state: "unknown", why: `HTTP ${answer.code}` };
  }
  const match = (answer.body as { match?: string | null }).match;
  return match ? { state: "published", detail: match, partial: match !== "exact_match" } : { state: "absent" };
}

// One Etherscan V2 key covers every chain they support, so one variable serves
// every Etherscan chain. Absent, that explorer is skipped with a note rather
// than failing the run.
function etherscan(chain: string, id: number): Explorer | undefined {
  const key = process.env["ETHERSCAN_API_KEY"];
  if (!key) {
    console.log(`  (no ETHERSCAN_API_KEY - skipping Etherscan for ${chain})`);
    return undefined;
  }
  return {
    label: "etherscan",
    args: ["--chain", chain, "--etherscan-api-key", key],
    delayMs: DEFAULT_SUBMIT_DELAY_MS,
    status: (address) => etherscanStatus(key, id, address),
  };
}

/**
 * Etherscan answers `status: "1"` with an empty `SourceCode` for a contract it
 * has no source for, and reserves `status: "0"` for refusing the question - a
 * spent rate limit, a rejected key - so the two never have to be told apart by
 * reading the message.
 */
async function etherscanStatus(key: string, id: number, address: string): Promise<SourceStatus> {
  const url = new URL("https://api.etherscan.io/v2/api");
  url.searchParams.set("chainid", String(id));
  url.searchParams.set("module", "contract");
  url.searchParams.set("action", "getsourcecode");
  url.searchParams.set("address", address);
  url.searchParams.set("apikey", key);

  const answer = await ask(url.toString());
  if ("why" in answer) {
    return { state: "unknown", why: answer.why };
  }
  const body = answer.body as { status?: string; message?: string; result?: unknown };
  if (body.status !== "1" || !Array.isArray(body.result)) {
    return { state: "unknown", why: typeof body.result === "string" ? body.result : (body.message ?? "refused") };
  }
  const source = (body.result[0] as { SourceCode?: string } | undefined)?.SourceCode;
  return source ? { state: "published", detail: "source published", partial: false } : { state: "absent" };
}

function explorersFor(name: string, id: number): (Explorer | undefined)[] {
  switch (name) {
    // Flare chains have no Etherscan instance: Blockscout at a predictable
    // host and no key, plus Sourcify wherever it lists the chain. Coston is
    // the exception - Sourcify does not list chain 16 - so it stays Blockscout
    // only, and its source lives in one database.
    case "coston2":
      return [blockscout("https://coston2-explorer.flare.network/api/"), sourcify(id)];
    case "coston":
      return [blockscout("https://coston-explorer.flare.network/api/")];
    case "flare":
      return [blockscout("https://flare-explorer.flare.network/api/"), sourcify(id)];
    case "songbird":
      return [blockscout("https://songbird-explorer.flare.network/api/"), sourcify(id)];
    // Sourcify is named here too. It has been reached on these chains without
    // asking, because forge submits there when given no verifier - but that is
    // a side effect of the Etherscan path's shape, and blanking the key
    // fallback below is exactly the kind of change that would silently end it.
    case "sepolia":
      return [blockscout("https://eth-sepolia.blockscout.com/api/"), etherscan("sepolia", id), sourcify(id)];
    case "arbitrum-sepolia":
      return [
        blockscout("https://arbitrum-sepolia.blockscout.com/api/"),
        etherscan("arbitrum-sepolia", id),
        sourcify(id),
      ];
    case "ethereum":
      return [blockscout("https://eth.blockscout.com/api/"), etherscan("mainnet", id), sourcify(id)];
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
  "arbitrum-sepolia": 421614,
  ethereum: 1,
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
const chainId = CHAIN_IDS[chainOf(network)];
if (chainId === undefined) {
  throw new Error(`Unknown network: ${network} (known: ${Object.keys(CHAIN_IDS).join(", ")}, each also -staging)`);
}
const explorers = explorersFor(chainOf(network), chainId).filter((e): e is Explorer => e !== undefined);
if (explorers.length === 0) {
  throw new Error(`No explorer available for ${network}`);
}

// The same env var the deploy wrapper dials.
const rpcVar = rpcEnvVar(network);
const rpcUrl = process.env[rpcVar];
if (!rpcUrl) {
  throw new Error(`${rpcVar} is required`);
}

// ...but naming the variable after the network does not stop it holding
// another chain's URL. forge reads the deployed bytecode through this RPC to
// match it against the source, so a wrong chain fails as if the source were
// wrong. Asked before the first submission, as verify-deployment.ts asks it.
const client = createPublicClient({ transport: http(rpcUrl) });
const answeredChainId = await client.getChainId();
if (answeredChainId !== chainId) {
  throw new Error(`${rpcVar} answers chain ${answeredChainId}, but ${network} is chain ${chainId}`);
}

// Recovers a contract's constructor arguments from the broadcast record:
// forge lists every contract a transaction created under
// `additionalContracts`, with the initcode it was handed. Stripping the
// compiled creation code off that leaves the encoded arguments exactly -
// no padding to trim, unlike reading them out of the factory's calldata.
// Returns no flag when the contract takes no arguments or the record is
// absent, in which case forge is left to decide.
interface Artifact {
  abi: { type?: string; inputs?: unknown[] }[];
  bytecode: { object: string };
  deployedBytecode?: CompiledRuntime;
  rawMetadata?: string;
}

// The parts of compiler input that can differ between what forge built with and
// what it would submit: metadata records each source's hash, a submission its
// content.
interface CompilerInputs {
  settings?: { remappings?: string[] };
  sources?: Record<string, { keccak256?: string; content?: string }>;
}

// Contracts whose local build was found to differ from what was deployed. Not
// a failure, but the reason a partial match was kept or constructor arguments
// guessed, and the remedy lies outside this script - so the run names them.
const unlikeTheDeployment = new Set<string>();

// Contracts this tree built whose partial matches were kept anyway, because
// forge would not submit the build's own inputs. Named for the same reason.
const unreproducible = new Set<string>();

/**
 * Which build produced the code at `address`: "this" when its runtime matches
 * the local artifact byte for byte, metadata included - the only case in which
 * a resubmission can upgrade a partial match. "unknown" when there is nothing
 * to compare, no artifact or no code, which is not evidence of another build.
 */
async function deployedBuild(address: string, contractName: string): Promise<"this" | "other" | "unknown"> {
  const runtime = artifactFor(contractName)?.deployedBytecode;
  if (runtime === undefined) {
    return "unknown";
  }
  let code: `0x${string}` | undefined;
  try {
    code = await client.getCode({ address: address as `0x${string}` });
  } catch {
    // A failed read says nothing about which build is deployed, and must not
    // end the batch: the contracts after this one still need their run.
    return "unknown";
  }
  // viem answers undefined for an address with no code.
  if (code === undefined) {
    return "unknown";
  }
  return isExactBuild(runtime, Buffer.from(code.slice(2), "hex")) ? "this" : "other";
}

/**
 * Whether forge's own verification input would reproduce this build: it would
 * submit the remappings and the source files the build's metadata records.
 * They can differ even for the exact build - forge can build with remapping
 * contexts expanded to absolute paths and submit them unexpanded - and then an
 * explorer compiling the submission gets other metadata, so a partial match
 * could never become exact. Anything uncertain answers no.
 */
function forgeWouldReproduce(address: string, sourcePath: string, contractName: string): boolean {
  const recorded = artifactFor(contractName)?.rawMetadata;
  if (recorded === undefined) {
    return false;
  }
  let built: CompilerInputs;
  let submitted: CompilerInputs;
  try {
    built = JSON.parse(recorded) as CompilerInputs;
    const shown = execFileSync(
      "forge",
      ["verify-contract", address, `${sourcePath}:${contractName}`, "--show-standard-json-input"],
      { stdio: ["ignore", "pipe", "ignore"] }
    );
    submitted = JSON.parse(shown.toString()) as CompilerInputs;
  } catch {
    return false;
  }
  // Order-insensitive: the strings are what solc records.
  const same = (a: string[], b: string[]): boolean =>
    a.length === b.length && JSON.stringify([...a].sort()) === JSON.stringify([...b].sort());
  const builtSources = built.sources ?? {};
  const sentSources = submitted.sources ?? {};
  return (
    same(built.settings?.remappings ?? [], submitted.settings?.remappings ?? []) &&
    same(Object.keys(builtSources), Object.keys(sentSources)) &&
    // By content: a source edited since the build keeps its path.
    Object.entries(sentSources).every(
      ([path, source]) =>
        source.content !== undefined &&
        keccak256(stringToBytes(source.content)).toLowerCase() === (builtSources[path]?.keccak256 ?? "").toLowerCase()
    )
  );
}

// flare-smart-contracts-v2's Create3Factory: the call that deploys, and the
// event naming the address it deployed to.
const CREATE3_DEPLOY = parseAbi(["function deploy(bytes32 _salt, bytes _initCode) payable returns (address)"]);
const CONTRACT_DEPLOYED = keccak256(stringToBytes("ContractDeployed(address,bytes32,address)"));

/** The compiled artifact, or undefined when this contract has not been built here. */
function artifactFor(contractName: string): Artifact | undefined {
  const path = `artifacts/${contractName}.sol/${contractName}.json`;
  return fs.existsSync(path) ? (JSON.parse(fs.readFileSync(path, "utf8")) as Artifact) : undefined;
}

/**
 * The arguments to verify with, recovered from a forge broadcast: a deployment's
 * initcode is the compiled creation code followed by its encoded arguments.
 *
 * Only confirmed deployments count. A record also holds transactions that were
 * never mined - an interrupted run leaves them - and a later run can reuse that
 * nonce for a different contract at the same address, so an unconfirmed entry
 * can carry arguments that were never real.
 */
function constructorArgs(address: string, contractName: string): string[] {
  const guess = ["--guess-constructor-args"];

  // Without a local build there is nothing to measure the initcode against, and
  // forge compiles for itself when it verifies, so a missing artifact is a
  // reason to let it guess rather than to stop.
  const artifact = artifactFor(contractName);
  if (artifact === undefined) {
    console.log(`  (no local artifact for ${contractName} - letting forge guess)`);
    return guess;
  }
  // No arguments to find, so nothing can be got wrong by looking: neither a
  // record lookup nor a guess is worth the request.
  const constructorAbi = artifact.abi.find((entry) => entry.type === "constructor");
  if ((constructorAbi?.inputs?.length ?? 0) === 0) {
    return [];
  }

  // Every script's record for this chain, not one script's: a contract may have
  // been deployed by any of them. Archived runs too: a later run of the same
  // script on this chain - the chain's other stack, say - replaces
  // run-latest.json, and forge keeps the earlier one only under its timestamp.
  // run-latest.json repeats the newest archive, which `found` absorbs.
  const records = globSync(`broadcast/*/${chainId}/run-*.json`);
  if (records.length === 0) {
    console.log(`  (no broadcast record for chain ${chainId} - letting forge guess)`);
    return guess;
  }
  const creationCode = artifact.bytecode.object.toLowerCase();

  interface Created {
    address?: string | undefined;
    initCode?: string | undefined;
  }
  interface BroadcastTx {
    hash?: string;
    transactionType?: string;
    contractAddress?: string;
    transaction?: { from?: string; input?: string; data?: string };
    additionalContracts?: Created[];
  }
  interface Log {
    address?: string;
    topics?: string[];
    data?: string;
  }
  interface Broadcast {
    chain?: number;
    transactions: BroadcastTx[];
    receipts?: { transactionHash?: string; status?: string; logs?: Log[] }[];
  }

  // What a CREATE3 factory call deployed: the initcode from the call's input,
  // the address from the event the factory emitted for it. Only the event
  // naming this call's sender and salt: a deployment nested inside the call
  // emits the same event.
  const viaFactory = (tx: BroadcastTx, logs: Log[]): Created[] => {
    const input = tx.transaction?.input ?? tx.transaction?.data;
    const from = tx.transaction?.from;
    if (tx.transactionType !== "CALL" || input === undefined || from === undefined) {
      return [];
    }
    let salt: string;
    let initCode: string;
    try {
      [salt, initCode] = decodeFunctionData({ abi: CREATE3_DEPLOY, data: input as Hex }).args;
    } catch {
      return []; // a call, but not a factory deployment
    }
    const deployer = pad(from.toLowerCase() as Hex);
    return logs.flatMap((log) =>
      log.address?.toLowerCase() === tx.contractAddress?.toLowerCase() &&
      log.topics?.[0] === CONTRACT_DEPLOYED &&
      log.topics[1]?.toLowerCase() === deployer &&
      log.topics[2]?.toLowerCase() === salt.toLowerCase() &&
      log.data?.length === 66
        ? [{ address: `0x${log.data.slice(26)}`, initCode }]
        : []
    );
  };

  const found = new Set<string>();
  let sawAddressUnmatched = false;

  for (const record of records) {
    const broadcast = JSON.parse(fs.readFileSync(record, "utf8")) as Broadcast;
    if (broadcast.chain !== undefined && broadcast.chain !== chainId) {
      continue; // a record filed under the wrong chain is not evidence about this one
    }
    const mined = new Map(
      (broadcast.receipts ?? [])
        .filter((receipt) => receipt.status === "0x1")
        .map((receipt) => [(receipt.transactionHash ?? "").toLowerCase(), receipt.logs ?? []])
    );
    for (const tx of broadcast.transactions) {
      const logs = tx.hash ? mined.get(tx.hash.toLowerCase()) : undefined;
      if (logs === undefined) {
        continue; // never mined, or reverted
      }
      // A contract the script deployed itself is the transaction's own CREATE
      // or CREATE2; one deployed by another contract - anything through the
      // CREATE3 factory - is listed under additionalContracts, but only when
      // forge traced the call, which --skip-simulation turns off, so the
      // factory call itself is read too. A CREATE2's input carries the 32-byte
      // salt first. Any other CALL sets contractAddress too, and its input is
      // calldata, so it is not a deployment at all.
      const own = tx.transaction?.input ?? tx.transaction?.data;
      const candidates: Created[] = [
        ...(tx.transactionType === "CREATE" ? [{ address: tx.contractAddress, initCode: own }] : []),
        ...(tx.transactionType === "CREATE2" && own
          ? [{ address: tx.contractAddress, initCode: `0x${own.replace(/^0x/, "").slice(64)}` }]
          : []),
        ...(tx.additionalContracts ?? []),
        ...viaFactory(tx, logs),
      ];
      for (const created of candidates) {
        if (created.address?.toLowerCase() !== address.toLowerCase() || !created.initCode) {
          continue;
        }
        const initCode = created.initCode.toLowerCase();
        if (!initCode.startsWith(creationCode)) {
          // The build moved since this was deployed - a source, settings or
          // remapping change is enough, since the metadata hash ends the
          // creation code. Not fatal and not this contract's arguments, so
          // note it and keep looking rather than abort the whole batch.
          sawAddressUnmatched = true;
          continue;
        }
        found.add(initCode.slice(creationCode.length));
      }
    }
  }

  if (found.size === 1) {
    const [encoded] = [...found];
    console.log(`  constructor args from broadcast: ${(encoded?.length ?? 0) / 2} bytes`);
    return encoded ? ["--constructor-args", `0x${encoded}`] : [];
  }
  if (found.size > 1) {
    console.log(`  (${address} has ${found.size} different recorded deployments - letting forge guess)`);
    return guess;
  }
  if (sawAddressUnmatched) {
    unlikeTheDeployment.add(contractName);
  }
  console.log(
    sawAddressUnmatched
      ? `  (${address} was deployed from a different build than the current artifacts - letting forge guess)`
      : `  (${address} is in no broadcast record for chain ${chainId} - letting forge guess)`
  );
  return guess;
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

// When each explorer was last spoken to, of either kind. Only the queries are
// paced from it - a submission's own wait already spaces what follows it.
const lastContactAt = new Map<string, number>();

let attempted = 0;
let skipped = 0;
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

  // The proxies and the verifier implementation take constructor arguments.
  // `--guess-constructor-args` cannot serve the DVN proxy: it lands through
  // the CREATE3 factory, and an explorer answers "fetching of constructor
  // arguments is not supported for contracts created by contracts". The
  // broadcast record carries the initcode the factory was handed, so the
  // arguments are recovered exactly instead of guessed.
  //
  // Resolved on first use and reused across explorers, so a contract every
  // explorer already has costs neither the record search nor a note about a
  // build that has moved on - neither of which concerns a run that submits
  // nothing.
  let argsFlag: string[] | undefined;
  // Asked once per contract, and only if some explorer holds a partial match.
  let build: "this" | "other" | "unknown" | undefined;
  // Asked once per contract, and only for a partial match this tree built.
  let reproducible: boolean | undefined;

  for (const explorer of explorers) {
    // Asked before submitting, because most runs have nothing to do: the
    // record is re-verified far more often than it changes, and a submission
    // that republishes what is already there costs the wait below and can
    // fail outright once the build has moved on from the deployment.
    const sinceContact = lastContactAt.get(explorer.label);
    if (sinceContact !== undefined) {
      pause(sinceContact + (submitDelayMs ?? STATUS_QUERY_DELAY_MS) - Date.now());
    }
    const status = await explorer.status(contract.address);
    // Stamped when the query finished rather than when it began: one that
    // retried inside itself has already gone to the host twice, and pacing the
    // next from the first request would let it follow the retry immediately.
    lastContactAt.set(explorer.label, Date.now());

    if (status.state === "published") {
      // A partial match from this very build is upgraded rather than kept:
      // explorers attach one to every new deployment of these contracts,
      // matching against source verified elsewhere - for a proxy, even a
      // stranger's - and only a submission from the exact build replaces it.
      if (status.partial) {
        build ??= await deployedBuild(contract.address, contractName);
      }
      if (
        build === "this" &&
        status.partial &&
        (reproducible ??= forgeWouldReproduce(contract.address, matches[0] ?? "", contractName))
      ) {
        console.log(
          `\n${contract.name} at ${contract.address} has only a partial match on ${explorer.label}, and this tree built it - resubmitting`
        );
      } else {
        // Not "verified": what is published there is source someone submitted,
        // which is not itself proof that this address holds the deployment we
        // mean. That is verify-deployment.ts's question, and it stays there.
        console.log(
          `\n${contract.name} at ${contract.address} already has source on ${explorer.label} (${status.detail})`
        );
        if (build === "other") {
          unlikeTheDeployment.add(contractName);
        }
        if (status.partial && build === "this" && reproducible === false) {
          unreproducible.add(contractName);
        }
        skipped += 1;
        continue;
      }
    }
    if (status.state === "unknown") {
      console.log(`\n${explorer.label} would not say whether ${contract.address} has source: ${status.why}`);
    }

    // The wait belongs to the explorer about to be submitted to, not to the
    // run: limits are per host, so Blockscout's twenty seconds must not be
    // charged to Sourcify. Naming it makes a long wait attributable.
    // The first submission of a run has nothing to space itself from, so it
    // goes immediately - unless the explorer would not answer, which is the
    // one thing it has said about its willingness to be asked. Submitting into
    // that without a pause is how a run spends a window it was already at the
    // edge of.
    const waitMs = submitDelayMs ?? explorer.delayMs;
    if ((attempted > 0 || status.state === "unknown") && waitMs > 0) {
      console.log(`\nWaiting ${Math.round(waitMs / 1000)}s before submitting to ${explorer.label}...`);
      pause(waitMs);
    }
    attempted += 1;
    // An argument vector, not a shell string: an RPC URL or a key carrying a
    // space or a shell metacharacter would otherwise split, or run. It also
    // keeps both keys off the command line other processes can read.
    argsFlag ??= constructorArgs(contract.address, contractName);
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
    } finally {
      lastContactAt.set(explorer.label, Date.now());
    }
  }
}

if (skipped > 0) {
  console.log(`\n${skipped} submission(s) skipped: that explorer already has source`);
}
// Before the exit code, since a failed run is the one most likely to need it.
if (unlikeTheDeployment.size > 0) {
  console.log(`\nThe local build is not what was deployed for: ${[...unlikeTheDeployment].join(", ")}.`);
  console.log("  If nothing has changed since the deploy, the artifacts are probably stale - forge's cache can");
  console.log("  keep artifacts that a fresh build would change - so rebuild with `forge build --force` and run");
  console.log("  this again. If the tree has moved on since, verify from the commit that deployed.");
}
if (unreproducible.size > 0) {
  console.log(`\nPartial matches kept for: ${[...unreproducible].join(", ")}.`);
  console.log("  This tree built them, but forge would not submit the build's own remappings or sources,");
  console.log("  so no explorer compiling the submission could reach an exact match.");
}
if (failed.length > 0) {
  console.log(`\n${failed.length} of ${attempted} submission(s) failed:`);
  failed.forEach((entry) => console.log(`  ${entry}`));
  process.exit(1);
}
if (attempted === 0) {
  console.log(`\nNothing to submit on ${network}: every explorer already has source for every contract`);
} else {
  console.log(`\nAll ${attempted} submission(s) succeeded on ${network}`);
}
