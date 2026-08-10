// Drops the test tree from forge's lcov before the coverage report is built.
//
// `forge coverage` instruments everything it compiles, so mocks, harnesses and
// the vendored OpenZeppelin v4 copy under test/vendor all land in lcov.info and
// dilute the figure. What stays is what we ship: contracts/ and the deployment
// scripts, both of which have tests of their own.
//
// Adapted from flare-smart-accounts' scripts/forge-lcov-prune.js, which filters
// three specific mock directories; this repo keeps every mock under test/, so
// one prefix covers it.
const fs = require("node:fs");

const source = "lcov.info";
const target = "lcov.info.pruned";

if (fs.existsSync(target)) {
  fs.unlinkSync(target);
}

const lines = fs.readFileSync(source, "utf8").split("\n");
const kept = [];
let dropping = false;

for (const line of lines) {
  if (line.startsWith("SF:")) {
    dropping = line.startsWith("SF:test/");
  }
  if (!dropping) {
    kept.push(line);
  } else if (line.includes("end_of_record")) {
    dropping = false;
  }
}

fs.writeFileSync(target, kept.join("\n"));
