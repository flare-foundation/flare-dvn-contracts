import fs from "node:fs";
import type { Abi } from "viem";
import { createPublicClient, getAddress, http, keccak256 } from "viem";

// Post-broadcast verification: reads the target chain and compares what
// actually landed against the chain config and the pinned constants, before
// save-deployed-addresses.ts blesses anything. The broadcast is already
// final either way - this gates only the curated record, so a reorg, RPC
// discontinuity or partially landed run is investigated instead of recorded.
//
// Reads default to the latest block: --slow already waited for each
// transaction's confirmation. Set VERIFY_BLOCK_TAG=finalized for reorg-proof
// reads at the cost of waiting out the chain's finality delay.

// Restated from DeployDvnStack.s.sol, deliberately: a drift between the
// script's pins and these fails verification rather than passing silently.
const KEYLESS_CREATE2_DEPLOYER = "0x4e59b44847b379578588920cA78FbF26c0B4956C" as const;
const KEYLESS_CREATE2_DEPLOYER_CODE_HASH = "0x2fa86add0aed31f33a762c9d88e807c475bd51d0f52bd0955754b2608f7e4989";
const CREATE3_FACTORY = "0x51a24B38b2a5793F65258Fd37EE92706FadeFE96" as const;
const CREATE3_FACTORY_CODE_HASH = "0x0a117137c9c565cf27bc0aa3041fdac794f8dd6590d76119899ae80b8eae52b4";
const ERC1967_IMPLEMENTATION_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";

const CHAIN_IDS: Record<string, number> = {
  coston2: 114,
  sepolia: 11155111,
  "base-sepolia": 84532,
  local: 31337,
};

// ABIs come from the forge artifacts by contract name, Hardhat-style, so
// nothing is pasted here - at the cost of compile-time typing (reads return
// `unknown` and are cast at the use sites) and of requiring a fresh
// `forge build` before a standalone run.
function loadAbi(name: string): Abi {
  const path = `artifacts/${name}.sol/${name}.json`;
  if (!fs.existsSync(path)) {
    throw new Error(`${path} missing - run forge build first`);
  }
  return (JSON.parse(fs.readFileSync(path, "utf8")) as { abi: Abi }).abi;
}

const dvnAbi = loadAbi("FdcVerifierDVN");
const feeLibAbi = loadAbi("FdcDVNFeeLib");

// Foreign Relay surface, pasted rather than loaded: the Relay is not built
// here.
const relayAbi = [
  {
    type: "function",
    name: "signingPolicySetter",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "address" }],
  },
  {
    type: "function",
    name: "feeExemptAddress",
    stateMutability: "view",
    inputs: [{ type: "address" }],
    outputs: [{ type: "bool" }],
  },
] as const;

const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000";

type Check = { name: string; ok: boolean; detail?: string };
const checks: Check[] = [];

function check(name: string, ok: boolean, expected?: unknown, actual?: unknown): void {
  const detail =
    expected === undefined && actual === undefined ? undefined : `expected ${String(expected)}, got ${String(actual)}`;
  checks.push({ name, ok, ...(ok || detail === undefined ? {} : { detail }) });
}

function checkEq(name: string, expected: unknown, actual: unknown): void {
  check(name, String(expected).toLowerCase() === String(actual).toLowerCase(), expected, actual);
}

function checkEidSet(name: string, expected: number[], actual: readonly number[]): void {
  const want = [...expected].sort((a, b) => a - b).join(",");
  const got = [...actual].sort((a, b) => a - b).join(",");
  check(name, want === got, `[${want}]`, `[${got}]`);
}

// The same forge-output convention the recorder parses; verification runs
// first, so a mismatch stops the record from ever being written.
function deployedAddress(output: string, name: string): `0x${string}` {
  const match = output.match(new RegExp(`^\\s*DEPLOYED:\\s*${name},\\s*[^:]+:\\s*(0x[a-fA-F0-9]{40})$`, "m"));
  if (!match?.[1]) {
    throw new Error(`No DEPLOYED line for ${name} in forge output`);
  }
  return getAddress(match[1]);
}

// The frozen reference builds under deployment/build-info-v*/, which the
// upgrade gate validates against. A deployed implementation must be one of
// them - otherwise the gate is guarding a layout that is not what is live.
// On-chain code differs from the compiled runtime only inside the immutable
// ranges (UUPS's __self, filled at construction), so both sides are compared
// with those ranges zeroed; a raw codehash can never match.
type BuildInfo = {
  output: {
    contracts: Record<
      string,
      Record<
        string,
        {
          evm: {
            deployedBytecode: {
              object: string;
              immutableReferences?: Record<string, { start: number; length: number }[]>;
            };
          };
        }
      >
    >;
  };
};

function referenceBuildDirs(): string[] {
  return fs
    .readdirSync("deployment")
    .filter((d) => /^build-info-v\d+$/.test(d))
    .sort((a, b) => Number(a.slice("build-info-v".length)) - Number(b.slice("build-info-v".length)));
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

// Returns the reference directory whose compiled runtime the deployed code
// matches, or undefined. Lengths are compared before any offset is applied:
// an older reference's immutable offsets can lie beyond a shorter runtime, and
// that candidate must be skipped rather than abort the run. The only immutable
// is UUPS's __self, which must hold the implementation's own address, so every
// occurrence is checked for exactly that before it is masked - a runtime with
// a wrong __self would refuse every upgrade and must not read as a match. An
// immutable of any other shape fails the same test, so a future version that
// adds one has to extend this check deliberately.
function matchingReferenceBuild(
  contractName: string,
  implementation: `0x${string}`,
  deployedCode: string
): string | undefined {
  const sourcePath = `contracts/dvn/implementation/${contractName}.sol`;
  const deployed = Buffer.from(deployedCode.replace(/^0x/, ""), "hex");
  const self = Buffer.from(implementation.slice(2).toLowerCase().padStart(64, "0"), "hex");
  for (const dir of referenceBuildDirs()) {
    for (const file of fs.readdirSync(`deployment/${dir}`).filter((f) => f.endsWith(".json"))) {
      const info = JSON.parse(fs.readFileSync(`deployment/${dir}/${file}`, "utf8")) as BuildInfo;
      const compiled = info.output.contracts[sourcePath]?.[contractName]?.evm.deployedBytecode;
      if (!compiled) {
        continue;
      }
      const object = Buffer.from(compiled.object, "hex");
      if (object.length !== deployed.length) {
        continue;
      }
      const ranges = Object.values(compiled.immutableReferences ?? {}).flat();
      if (!ranges.every(({ start, length }) => deployed.subarray(start, start + length).equals(self))) {
        continue;
      }
      if (masked(object, ranges).equals(masked(deployed, ranges))) {
        return dir;
      }
    }
  }
  return undefined;
}

async function main(): Promise<void> {
  const network = process.argv[2];
  if (!network || !(network in CHAIN_IDS)) {
    throw new Error(`Usage: verify-deployment.ts <${Object.keys(CHAIN_IDS).join("|")}>`);
  }
  const rpcEnv = `${network.toUpperCase().replaceAll("-", "_")}_RPC_URL`;
  const rpcUrl = process.env[rpcEnv];
  if (!rpcUrl) {
    throw new Error(`${rpcEnv} is required`);
  }

  const output = fs.readFileSync("forge-deploy-output.txt", "utf8");
  const dvn = deployedAddress(output, "FdcVerifierDVN");
  const dvnImplementation = deployedAddress(output, "FdcVerifierDVNImplementation");
  const feeLib = deployedAddress(output, "FdcDVNFeeLib");
  const feeLibImplementation = deployedAddress(output, "FdcDVNFeeLibImplementation");
  const config = JSON.parse(fs.readFileSync(`deployment/chain-config/${network}.json`, "utf8")) as {
    relay: string;
    receiveUln302: string;
    localEid: number;
    owner: string;
    timelockDurationSeconds: number;
    sendLibs?: string[];
    srcConfigs?: { srcEid: number; fdcSourceId: string; srcEndpointV2: string; requiredConfirmations: number }[];
    feeLib?: {
      srcNativeDecimals: number;
      priceFeed: string;
      verifyGasUnits: number;
      verifyCallDataSize: number;
      rootRelayGasUnits: number;
      rootRelayCallDataSize: number;
      fdcHomeEid: number;
    };
    dstConfigs?: { dstEid: number; fixedUsd: string; minFeeWei: string }[];
  };

  const blockTag = process.env["VERIFY_BLOCK_TAG"] === "finalized" ? ("finalized" as const) : ("latest" as const);
  const client = createPublicClient({ transport: http(rpcUrl) });
  const at = { blockTag };

  // The chain behind the RPC is the one the record will claim.
  checkEq("chain id", CHAIN_IDS[network], await client.getChainId());

  // Custody: both fixed-address links hold their pinned runtimes.
  const keylessCode = await client.getCode({ address: KEYLESS_CREATE2_DEPLOYER, ...at });
  check(
    "keyless CREATE2 deployer code hash",
    keylessCode !== undefined && keccak256(keylessCode) === KEYLESS_CREATE2_DEPLOYER_CODE_HASH
  );
  const factoryCode = await client.getCode({ address: CREATE3_FACTORY, ...at });
  check("Create3Factory code hash", factoryCode !== undefined && keccak256(factoryCode) === CREATE3_FACTORY_CODE_HASH);

  // Proxies exist and their ERC-1967 slots hold this run's implementations.
  const readable: Record<string, boolean> = {};
  for (const [name, proxy, implementation] of [
    ["DVN", dvn, dvnImplementation],
    ["fee lib", feeLib, feeLibImplementation],
  ] as const) {
    const hasCode = ((await client.getCode({ address: proxy, ...at })) ?? "0x").length > 2;
    readable[name] = hasCode;
    check(`${name} proxy has code`, hasCode);
    const implementationCode = (await client.getCode({ address: implementation, ...at })) ?? "0x";
    check(`${name} implementation has code`, implementationCode.length > 2);
    // Ties what landed to a frozen reference the upgrade gate knows about.
    const contractName = name === "DVN" ? "FdcVerifierDVN" : "FdcDVNFeeLib";
    const reference =
      implementationCode.length > 2
        ? matchingReferenceBuild(contractName, implementation, implementationCode)
        : undefined;
    // The matched version goes in the name: check() keeps details only on
    // failure, and which reference a chain runs is the point of the check.
    check(
      reference === undefined
        ? `${name} implementation is a frozen reference build`
        : `${name} implementation is frozen reference ${reference}`,
      reference !== undefined,
      `one of ${referenceBuildDirs().join(", ") || "(none frozen)"}`,
      `none (raw keccak ${keccak256(implementationCode)})`
    );
    const slot = await client.getStorageAt({ address: proxy, slot: ERC1967_IMPLEMENTATION_SLOT, ...at });
    checkEq(`${name} ERC-1967 slot`, implementation, getAddress(`0x${(slot ?? "0x").slice(-40)}`));
  }

  // Governance on both: each ownership transfer is one step, and governance
  // finalization is the run's final phase, so a named owner already holds
  // control. A config may instead leave
  // `owner` zero under keepDeployerAsOwner - as `local` does - and then the
  // deployer keeps it at an address the config never states, so only
  // nonzero is checkable. keepDeployerAsOwner does not imply that: the two
  // deployed configs, coston2 and sepolia, name the deployer explicitly and
  // are checked like any other named owner. base-sepolia is tracked with a
  // zero owner and no flag, so it does not deploy at all.
  for (const [name, address] of [
    ["DVN", dvn],
    ["fee lib", feeLib],
  ] as const) {
    if (!readable[name]) {
      continue; // already failed the has-code check; reads can only throw
    }
    const abi = dvnAbi;
    const owner = (await client.readContract({ address, abi, functionName: "owner", ...at })) as string;
    check(`${name} has an owner`, owner !== "0x0000000000000000000000000000000000000000");
    if (config.owner !== "0x0000000000000000000000000000000000000000") {
      checkEq(`${name} owner`, config.owner, owner);
    }
    const timelock = await client.readContract({ address, abi, functionName: "getTimelockDurationSeconds", ...at });
    checkEq(`${name} timelock duration`, config.timelockDurationSeconds, timelock);
  }

  // DVN wiring, against the manifest that deployed it. A codeless proxy
  // already failed above, and its reads can only throw.
  if (!readable["DVN"]) {
    finish(network, blockTag);
    return;
  }
  checkEq(
    "DVN relay",
    config.relay,
    await client.readContract({ address: dvn, abi: dvnAbi, functionName: "relay", ...at })
  );
  checkEq(
    "DVN receiveUln302",
    config.receiveUln302,
    await client.readContract({ address: dvn, abi: dvnAbi, functionName: "receiveUln302", ...at })
  );
  checkEq(
    "DVN localEid",
    config.localEid,
    await client.readContract({ address: dvn, abi: dvnAbi, functionName: "localEid", ...at })
  );
  checkEq(
    "DVN feeLib",
    feeLib,
    await client.readContract({ address: dvn, abi: dvnAbi, functionName: "feeLib", ...at })
  );
  const messageLibs = (await client.readContract({
    address: dvn,
    abi: dvnAbi,
    functionName: "getMessageLibs",
    ...at,
  })) as readonly string[];
  const wantLibs = (config.sendLibs ?? []).map((a) => a.toLowerCase()).sort();
  const gotLibs = [...messageLibs].map((a) => a.toLowerCase()).sort();
  check(
    "DVN message libs",
    wantLibs.join(",") === gotLibs.join(","),
    `[${wantLibs.join(",")}]`,
    `[${gotLibs.join(",")}]`
  );

  // The invariant verifyPacket rests on: whichever Relay serves a round this
  // DVN verifies charges it zero. The Relay's code delivers payment safety
  // and its immediate predecessor link; the chain beyond that is reviewed
  // deployment history, validated at Relay migration review. The one
  // mutable deployment state to recheck here is the mirror exemption,
  // against the address that actually landed.
  const relayAddr = config.relay as `0x${string}`;
  const setter = (await client.readContract({
    address: relayAddr,
    abi: relayAbi,
    functionName: "signingPolicySetter",
    ...at,
  })) as string;
  if (setter === ZERO_ADDRESS) {
    check(
      "mirror Relay fee-exempts the deployed DVN",
      await client.readContract({
        address: relayAddr,
        abi: relayAbi,
        functionName: "feeExemptAddress",
        args: [dvn],
        ...at,
      })
    );
  }

  const srcConfigs = config.srcConfigs ?? [];
  const srcEids = (await client.readContract({
    address: dvn,
    abi: dvnAbi,
    functionName: "getConfiguredSrcEids",
    ...at,
  })) as readonly number[];
  checkEidSet(
    "DVN configured sources",
    srcConfigs.map((s) => s.srcEid),
    srcEids
  );
  for (const srcConfig of srcConfigs) {
    const [fdcSourceId, srcEndpointV2, requiredConfirmations] = (await client.readContract({
      address: dvn,
      abi: dvnAbi,
      functionName: "srcConfigs",
      args: [srcConfig.srcEid],
      ...at,
    })) as readonly [string, string, number];
    checkEq(`source ${srcConfig.srcEid} fdcSourceId`, srcConfig.fdcSourceId, fdcSourceId);
    checkEq(`source ${srcConfig.srcEid} endpoint`, srcConfig.srcEndpointV2, srcEndpointV2);
    checkEq(`source ${srcConfig.srcEid} confirmations`, srcConfig.requiredConfirmations, requiredConfirmations);
  }

  // Fee-lib globals and the complete destination set.
  if (config.feeLib && readable["fee lib"]) {
    const globals = [
      ["srcNativeDecimals", config.feeLib.srcNativeDecimals],
      ["priceFeed", config.feeLib.priceFeed],
      ["verifyGasUnits", config.feeLib.verifyGasUnits],
      ["verifyCallDataSize", config.feeLib.verifyCallDataSize],
      ["rootRelayGasUnits", config.feeLib.rootRelayGasUnits],
      ["rootRelayCallDataSize", config.feeLib.rootRelayCallDataSize],
      ["fdcHomeEid", config.feeLib.fdcHomeEid],
    ] as const;
    for (const [fn, expected] of globals) {
      checkEq(
        `fee lib ${fn}`,
        expected,
        await client.readContract({ address: feeLib, abi: feeLibAbi, functionName: fn, ...at })
      );
    }
    const dstConfigs = config.dstConfigs ?? [];
    const dstEids = (await client.readContract({
      address: feeLib,
      abi: feeLibAbi,
      functionName: "getConfiguredDstEids",
      ...at,
    })) as readonly number[];
    checkEidSet(
      "fee lib configured destinations",
      dstConfigs.map((d) => d.dstEid),
      dstEids
    );
    for (const dst of dstConfigs) {
      const [fixedUsd, minFeeWei] = (await client.readContract({
        address: feeLib,
        abi: feeLibAbi,
        functionName: "dstConfigs",
        args: [dst.dstEid],
        ...at,
      })) as readonly [bigint, bigint];
      checkEq(`destination ${dst.dstEid} fixedUsd`, dst.fixedUsd, fixedUsd);
      checkEq(`destination ${dst.dstEid} minFeeWei`, dst.minFeeWei, minFeeWei);
    }
  }

  finish(network, blockTag);
}

function printChecks(): number {
  const failed = checks.filter((c) => !c.ok);
  for (const c of checks) {
    console.log(`${c.ok ? "ok  " : "FAIL"}  ${c.name}${c.detail ? ` — ${c.detail}` : ""}`);
  }
  return failed.length;
}

function finish(network: string, blockTag: string): void {
  const failed = printChecks();
  console.log(`Verified ${checks.length - failed}/${checks.length} checks against ${network} (${blockTag})`);
  if (failed > 0) {
    console.error("Verification failed: the chain disagrees with the manifest; nothing will be recorded.");
    process.exit(1);
  }
}

main().catch((error: unknown) => {
  // A read that throws is itself a failed verification; keep the table so
  // the operator sees what passed before it.
  printChecks();
  console.error(error instanceof Error ? `Verification errored: ${error.message}` : error);
  process.exit(1);
});
