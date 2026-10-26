/**
 * Network names, as the deploy tooling reads them. Mirrors the script's own split, which the
 * Foundry suite pins: a staging name deploys to the chain in front of its suffix, through that
 * chain's RPC, while a bare suffix or a near miss stays whole and matches no chain.
 */
import assert from "node:assert/strict";
import { test } from "node:test";
import { chainOf, rpcEnvVar } from "../../deployment/scripts/network-name.js";

void test("a staging name deploys to the chain in front of its suffix", () => {
  assert.equal(chainOf("flare-staging"), "flare");
  assert.equal(chainOf("arbitrum-sepolia-staging"), "arbitrum-sepolia");
});

void test("a chain name is its own chain, dashes and all", () => {
  assert.equal(chainOf("flare"), "flare");
  assert.equal(chainOf("arbitrum-sepolia"), "arbitrum-sepolia");
});

void test("a bare suffix or a near miss stays whole", () => {
  assert.equal(chainOf("-staging"), "-staging");
  assert.equal(chainOf("flare-staged"), "flare-staged");
});

void test("both stacks on a chain read the chain's RPC variable", () => {
  assert.equal(rpcEnvVar("flare"), "FLARE_RPC_URL");
  assert.equal(rpcEnvVar("flare-staging"), "FLARE_RPC_URL");
  assert.equal(rpcEnvVar("arbitrum-sepolia-staging"), "ARBITRUM_SEPOLIA_RPC_URL");
});
