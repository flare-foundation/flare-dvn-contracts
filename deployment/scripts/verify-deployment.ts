import fs from "node:fs";
import type { Abi } from "viem";
import { createPublicClient, getAddress, http, keccak256, parseAbi } from "viem";
import { chainOf, rpcEnvVar } from "./network-name.js";
import { addressWord, immutableNames, isCompiledRuntime } from "./reference-build.js";

// Post-broadcast verification: reads the target chain and compares what
// actually landed against the chain config and the pinned constants, before
// save-deployed-addresses.ts blesses anything. The broadcast is already
// final either way - this gates only the curated record, so a reorg, RPC
// discontinuity or partially landed run is investigated instead of recorded.
//
// Usage: verify-deployment.ts <network> [--forge-output] [--implementation-only]
// The addresses come from the network's record, or with --forge-output from
// the run the deploy wrapper just made. --implementation-only checks a
// verifier implementation deployed alone, before its proxy is upgraded to it.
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
// Each chain's EndpointV2, from _requirePinnedEndpoint. Local is unpinned.
const ENDPOINT_V2_PINS: Record<number, string> = {
  114: "0x6EDCE65403992e310A62460808c4b910D972f10f",
  11155111: "0x6EDCE65403992e310A62460808c4b910D972f10f",
  421614: "0x6EDCE65403992e310A62460808c4b910D972f10f",
  14: "0x1a44076050125825900e736c501f859c50fE728c",
  1: "0x1a44076050125825900e736c501f859c50fE728c",
};

const CHAIN_IDS: Record<string, number> = {
  coston2: 114,
  sepolia: 11155111,
  "arbitrum-sepolia": 421614,
  flare: 14,
  ethereum: 1,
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
// first, so a mismatch stops the record from ever being written. Exactly one
// line per name: the recorder keeps the last, so with two this would check
// one address and record another.
function deployedAddress(output: string, name: string): `0x${string}` {
  const matches = [
    ...output.matchAll(new RegExp(`^\\s*DEPLOYED:\\s*${name},\\s*[^:]+:\\s*(0x[a-fA-F0-9]{40})$`, "gm")),
  ];
  const address = matches[0]?.[1];
  if (matches.length !== 1 || address === undefined) {
    throw new Error(`Expected one DEPLOYED line for ${name} in forge output, found ${matches.length}`);
  }
  return getAddress(address);
}

// Where each named address comes from: the run's output, which must be this
// network's, or the record save-deployed-addresses.ts keeps. The recorder
// saves every row of the output, so it may hold only the rows checked here.
function addressSource(
  network: string,
  fromForgeOutput: boolean,
  checked: readonly string[]
): (name: string) => `0x${string}` {
  if (fromForgeOutput) {
    const output = fs.readFileSync("forge-deploy-output.txt", "utf8");
    const runs = [...output.matchAll(/^\s*NETWORK:\s*([a-zA-Z0-9_-]+)/gm)].map((m) => m[1]);
    if (runs.length !== 1 || runs[0] !== network) {
      throw new Error(`forge-deploy-output.txt names ${runs.join(", ") || "no network"}, not one run on ${network}`);
    }
    // The recorder's own pattern, so a row it would save cannot escape this.
    const rows = [...output.matchAll(/^\s*(?:DEPLOYED|WIRED):\s*([^,]+),\s*([^:]+):\s*(0x[a-fA-F0-9]{40})$/gm)]
      .map((m) => (m[1] ?? "").trim())
      .sort();
    const expected = [...checked].sort();
    if (rows.join(",") !== expected.join(",")) {
      throw new Error(`forge-deploy-output.txt records [${rows.join(", ")}], expected [${expected.join(", ")}]`);
    }
    return (name) => deployedAddress(output, name);
  }
  const recordPath = `deployment/deploys/${network}.json`;
  const record = JSON.parse(fs.readFileSync(recordPath, "utf8")) as { name: string; address: string }[];
  return (name) => {
    const entry = record.find((c) => c.name === name);
    if (!entry) {
      throw new Error(`No ${name} in ${recordPath}`);
    }
    return getAddress(entry.address);
  };
}

// The frozen reference builds under deployment/build-info-v*/, which the
// upgrade gate validates against. A deployed implementation must be one of
// them - otherwise the gate is guarding a layout that is not what is live.
// On-chain code differs from the compiled runtime inside the immutable ranges
// (UUPS's __self and the verifier's endpoint, filled at construction) and, once a remapping or setting has
// moved, in the metadata tail - so both sides are compared with the one zeroed
// and the other stripped; a raw codehash can never match.
type BuildInfo = {
  output: {
    sources: Record<string, { ast?: unknown }>;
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

// Returns the reference directory whose compiled runtime the deployed code
// matches, with the names of the immutables that build holds, or undefined.
// Each immutable is checked by name: __self against the implementation's own
// address, endpoint against the configured EndpointV2.
function matchingReferenceBuild(
  contractName: string,
  implementation: `0x${string}`,
  deployedCode: string,
  endpointV2: `0x${string}` | undefined
): { dir: string; immutables: string[] } | undefined {
  const sourcePath = `contracts/dvn/implementation/${contractName}.sol`;
  const deployed = Buffer.from(deployedCode.replace(/^0x/, ""), "hex");
  const values = new Map<string, `0x${string}` | undefined>([
    ["__self", implementation],
    ["endpoint", endpointV2],
  ]);
  for (const dir of referenceBuildDirs()) {
    for (const file of fs.readdirSync(`deployment/${dir}`).filter((f) => f.endsWith(".json"))) {
      const info = JSON.parse(fs.readFileSync(`deployment/${dir}/${file}`, "utf8")) as BuildInfo;
      const compiled = info.output.contracts[sourcePath]?.[contractName]?.evm.deployedBytecode;
      if (!compiled) {
        continue;
      }
      const names = immutableNames(info.output.sources, compiled);
      const expected: Record<string, Buffer> = {};
      for (const [id, name] of Object.entries(names)) {
        const value = values.get(name);
        if (value !== undefined) {
          expected[id] = addressWord(value);
        }
      }
      if (isCompiledRuntime(compiled, deployed, expected)) {
        return { dir, immutables: Object.values(names) };
      }
    }
  }
  return undefined;
}

async function main(): Promise<void> {
  const [network, ...flags] = process.argv.slice(2);
  const chainId = network === undefined ? undefined : CHAIN_IDS[chainOf(network)];
  const known = ["--forge-output", "--implementation-only"];
  if (!network || chainId === undefined || flags.some((f) => !known.includes(f))) {
    throw new Error(
      `Usage: verify-deployment.ts <${Object.keys(CHAIN_IDS).join("|")}>[-staging] [--forge-output] [--implementation-only]`
    );
  }
  const rpcEnv = rpcEnvVar(network);
  const rpcUrl = process.env[rpcEnv];
  if (!rpcUrl) {
    throw new Error(`${rpcEnv} is required`);
  }

  const implementationOnly = flags.includes("--implementation-only");
  const address = addressSource(
    network,
    flags.includes("--forge-output"),
    implementationOnly
      ? ["FdcVerifierDVNImplementation"]
      : ["FdcVerifierDVN", "FdcVerifierDVNImplementation", "FdcDVNFeeLib", "FdcDVNFeeLibImplementation"]
  );
  const config = JSON.parse(fs.readFileSync(`deployment/chain-config/${network}.json`, "utf8")) as {
    relay: string;
    receiveUln302: string;
    endpointV2: string;
    localEid: number;
    owner: string;
    timelockDurationSeconds: number;
    sendLibs?: string[];
    srcConfigs?: { srcEid: number; fdcSourceId: string; srcDvn: string; requiredConfirmations: number }[];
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
  // A migration that closes sends keeps the allowlist empty until it
  // reopens them (docs/operations.md).
  const sendsClosed = process.env["VERIFY_SENDS_CLOSED"] === "1";
  const client = createPublicClient({ transport: http(rpcUrl) });
  const at = { blockTag };

  // The chain behind the RPC is the one the record will claim.
  checkEq("chain id", chainId, await client.getChainId());
  if (chainId !== CHAIN_IDS["local"]) {
    check("an EndpointV2 is pinned for this chain", ENDPOINT_V2_PINS[chainId] !== undefined);
    checkEq("endpointV2 is the chain's pinned EndpointV2", ENDPOINT_V2_PINS[chainId], config.endpointV2);
  }

  // A send library would match the config just as well, and no vote could
  // be cast through it. MessageLibType.Receive is 1.
  const checkReceiveLibrary = async (): Promise<void> => {
    checkEq(
      "receiveUln302 is a receive library",
      1,
      await client.readContract({
        address: config.receiveUln302 as `0x${string}`,
        abi: parseAbi(["function messageLibType() view returns (uint8)"]),
        functionName: "messageLibType",
        ...at,
      })
    );
  };
  // The Endpoint a build holding one asks on every send.
  const checkEndpointV2 = async (): Promise<void> => {
    check(
      "receiveUln302 is registered on EndpointV2",
      (await client.readContract({
        address: config.endpointV2 as `0x${string}`,
        abi: parseAbi(["function isRegisteredLibrary(address) view returns (bool)"]),
        functionName: "isRegisteredLibrary",
        args: [config.receiveUln302 as `0x${string}`],
        ...at,
      })) === true
    );
    checkEq(
      "EndpointV2 eid",
      config.localEid,
      await client.readContract({
        address: config.endpointV2 as `0x${string}`,
        abi: parseAbi(["function eid() view returns (uint32)"]),
        functionName: "eid",
        ...at,
      })
    );
    // assignJob reads it on every send; outside one it names no sender.
    const [, sendingOApp] = (await client.readContract({
      address: config.endpointV2 as `0x${string}`,
      abi: parseAbi(["function getSendContext() view returns (uint32, address)"]),
      functionName: "getSendContext",
      ...at,
    })) as readonly [number, string];
    checkEq("EndpointV2 getSendContext", ZERO_ADDRESS, sendingOApp);
  };

  if (implementationOnly) {
    // Before the proxy is upgraded to it, so the slot and the wiring still
    // describe the old one; prepare_dvn_upgrade rehearses the upgrade itself.
    const implementation = address("FdcVerifierDVNImplementation");
    const code = (await client.getCode({ address: implementation, ...at })) ?? "0x";
    check("DVN implementation has code", code.length > 2);
    const reference =
      code.length > 2
        ? matchingReferenceBuild("FdcVerifierDVN", implementation, code, config.endpointV2 as `0x${string}`)
        : undefined;
    check(
      reference === undefined
        ? "DVN implementation is a frozen reference build"
        : `DVN implementation is frozen reference ${reference.dir}`,
      reference !== undefined,
      `one of ${referenceBuildDirs().join(", ") || "(none frozen)"}`,
      `none (raw keccak ${keccak256(code)})`
    );
    const holdsEndpoint = reference?.immutables.includes("endpoint") ?? false;
    check("DVN implementation is a build the config describes", holdsEndpoint);
    if (holdsEndpoint) {
      checkEq(
        "DVN implementation endpoint",
        config.endpointV2,
        await client.readContract({ address: implementation, abi: dvnAbi, functionName: "endpoint", ...at })
      );
    }
    await checkReceiveLibrary();
    await checkEndpointV2();
    finish(network, blockTag);
    return;
  }
  const dvn = address("FdcVerifierDVN");
  const dvnImplementation = address("FdcVerifierDVNImplementation");
  const feeLib = address("FdcDVNFeeLib");
  const feeLibImplementation = address("FdcDVNFeeLibImplementation");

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
  // Whether the DVN's matched build holds an endpoint: v1 has none to read.
  let dvnHoldsEndpoint = false;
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
        ? matchingReferenceBuild(
            contractName,
            implementation,
            implementationCode,
            name === "DVN" ? (config.endpointV2 as `0x${string}`) : undefined
          )
        : undefined;
    if (name === "DVN") {
      dvnHoldsEndpoint = reference?.immutables.includes("endpoint") ?? false;
      // The configs name each source's DVN, which a build without the
      // endpoint (one proving PacketSent) would take for its Endpoint.
      if (reference !== undefined) {
        check(
          "DVN implementation is a build the config describes",
          dvnHoldsEndpoint,
          "a build holding the endpoint",
          reference.dir
        );
      }
    }
    // The matched version goes in the name: check() keeps details only on
    // failure, and which reference a chain runs is the point of the check.
    check(
      reference === undefined
        ? `${name} implementation is a frozen reference build`
        : `${name} implementation is frozen reference ${reference.dir}`,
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
  // are checked like any other named owner.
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
  await checkReceiveLibrary();
  checkEq(
    "DVN localEid",
    config.localEid,
    await client.readContract({ address: dvn, abi: dvnAbi, functionName: "localEid", ...at })
  );
  if (dvnHoldsEndpoint) {
    // The reference match already read the immutable from the code; the
    // getter is what assignJob's caller sees through the proxy.
    checkEq(
      "DVN endpoint",
      config.endpointV2,
      await client.readContract({ address: dvn, abi: dvnAbi, functionName: "endpoint", ...at })
    );
    await checkEndpointV2();
  }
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
  const wantLibs = sendsClosed ? [] : (config.sendLibs ?? []).map((a) => a.toLowerCase()).sort();
  const gotLibs = [...messageLibs].map((a) => a.toLowerCase()).sort();
  check(
    sendsClosed ? "DVN message libs (sends closed)" : "DVN message libs",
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
    const [fdcSourceId, srcDvn, requiredConfirmations] = (await client.readContract({
      address: dvn,
      abi: dvnAbi,
      functionName: "srcConfigs",
      args: [srcConfig.srcEid],
      ...at,
    })) as readonly [string, string, number];
    checkEq(`source ${srcConfig.srcEid} fdcSourceId`, srcConfig.fdcSourceId, fdcSourceId);
    // A build without the endpoint stores the source's Endpoint here, and
    // already failed above.
    if (dvnHoldsEndpoint) {
      checkEq(`source ${srcConfig.srcEid} DVN`, srcConfig.srcDvn, srcDvn);
      // A mesh shares one address, so a source naming another is another
      // stack's logs, e.g. staging's. Local lands wherever its key does.
      if (chainId !== CHAIN_IDS["local"]) {
        checkEq(`source ${srcConfig.srcEid} DVN is this mesh's DVN`, dvn, srcDvn);
      }
    }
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
