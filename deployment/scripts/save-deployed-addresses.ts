import fs from "node:fs";
import { chainOf } from "./network-name.js";

// Read Forge output from the output file the deploy wrapper tees into
const outputPath = "forge-deploy-output.txt";
const output = fs.readFileSync(outputPath, "utf8");

// CRLF too, so it reads the same rows verify-deployment.ts checked.
const lines = output.split(/\r?\n/);
type ContractInfo = {
  name: string;
  contractName: string;
  address: string;
};

const contracts: ContractInfo[] = [];
let network: string = "unknown";

lines.forEach((line: string) => {
  // WIRED is legacy Forge output: current runs emit only DEPLOYED, but the
  // parser keeps accepting both in case an old output file is reprocessed.
  // The file keeps the latest known address per component; it is not an
  // authoritative current-stack manifest (an unmatched old entry is
  // retained).
  const match = line.match(/^\s*(?:DEPLOYED|WIRED):\s*([^,]+),\s*([^:]+):\s*(0x[a-fA-F0-9]{40})$/);
  const matchNetwork = line.match(/^\s*NETWORK:\s*([a-zA-Z0-9_-]+)/);
  if (match && match[1] && match[2] && match[3]) {
    contracts.push({
      name: match[1].trim(),
      contractName: match[2].trim(),
      address: match[3].trim(),
    });
  } else if (matchNetwork && matchNetwork[1]) {
    network = matchNetwork[1].trim();
  }
});

if (network === "unknown") {
  throw new Error("Network name not found in output");
}

// A staging stack is recorded under its own name, beside its chain's
// production record.
const allowedNetworks = ["coston2", "sepolia", "arbitrum-sepolia", "flare", "ethereum", "local"];
if (!allowedNetworks.includes(chainOf(network))) {
  throw new Error(`Invalid network: ${network}`);
}

if (contracts.length === 0) {
  throw new Error("No DEPLOYED/WIRED lines found in output");
}

fs.mkdirSync("deployment/deploys", { recursive: true });
const filePath = `deployment/deploys/${network}.json`;

let existingContracts: ContractInfo[] = [];
if (fs.existsSync(filePath)) {
  const raw: unknown = JSON.parse(fs.readFileSync(filePath, "utf8"));
  if (!Array.isArray(raw)) {
    throw new Error(`Existing ${filePath} is not an array`);
  }
  existingContracts = raw as ContractInfo[];
}

// Replace entries with the same name, keep the rest, append new ones
for (const contract of contracts) {
  const index = existingContracts.findIndex((c) => c.name === contract.name);
  if (index >= 0) {
    existingContracts[index] = contract;
  } else {
    existingContracts.push(contract);
  }
}

fs.writeFileSync(filePath, JSON.stringify(existingContracts, null, 2) + "\n");
console.log(`Saved ${contracts.length} deployed address(es) to ${filePath}`);
