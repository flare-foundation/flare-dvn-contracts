# Contributing

If you want to contribute to this project, you MUST follow the guidelines below.

Any changes you make SHOULD be noted in the changelog.

For a merge request to be accepted, it MUST pass all linter checks, MUST pass
all tests, and MUST be reviewed by at least one other contributor.

## Set up your dev environment

Node **>= 24** is required, and pnpm is pinned through Corepack rather than
installed globally.

```bash
# install Foundryup
curl -L https://foundry.paradigm.xyz | bash
foundryup

# install Solidity dependencies (into ./dependencies, gitignored)
forge soldeer install

# enable the pinned pnpm, then install Node tooling
# (solhint, ESLint, Prettier, cspell)
corepack enable pnpm
pnpm install

# compile contracts
forge build
```

### How to run

```bash
# all forge tests
forge test

# all tests of a test contract
forge test --mc <ContractName>

# specific test function
forge test --mt <testName>

# coverage report (lcov); skips the ULN integration suite, whose real
# EndpointV2 cannot compile without via_ir (coverage disables via_ir)
pnpm coverage
```

The default behavior for `forge test` is to only display a summary of passing
and failing tests. To show more information change the verbosity level with the
`-v` flag:

- `-vv`: displays logs emitted during tests, including assertion errors (e.g., expected vs. actual values);
- `-vvv`: shows execution traces for failing tests, in addition to logs;
- `-vvvv`: displays execution traces for all tests and setup traces for failing tests;
- `-vvvvv`: provides the most detailed output, showing execution and setup traces for all tests, including storage changes.

## Linting and formatting

- **Solidity** is linted with `solhint` and hand-formatted in the house style
  (see below). Prettier is **not** used for Solidity.
- **Static analysis** runs `slither` over `contracts/`, in CI on every
  pipeline and locally as described below.
- **TypeScript** (the deployment helpers under `deployment/`) is linted with
  ESLint and formatted with Prettier, and type-checked with `tsc`.
- **Spelling** across contracts, tests, deployment scripts, and docs is
  checked with `cspell`.
- **Upgrade safety** — both implementations (verifier and fee lib) sit behind
  ERC-1967 proxies under UUPS, so their storage layouts must stay
  append-only. The OpenZeppelin `upgrades-core` validator checks the compiled
  implementation and blocks on failure. After the first implementation
  is deployed, wire it to also diff storage against that frozen build-info
  (`--referenceBuildInfoDirs`/`--reference`/`--requireReference`); after later
  upgrades, validate against every distinct implementation still live on any
  chain.

```bash
# Solidity (solhint)
pnpm lint-sol             # contracts + tests + deployment
pnpm lint-sol-contracts   # only contracts/
pnpm lint-sol-test        # only test/
pnpm lint-sol-deployment  # only deployment/

# TypeScript
pnpm lint:check           # ESLint (auto-fix: pnpm lint:fix)
pnpm format:check         # Prettier (auto-fix: pnpm format:fix)
pnpm typecheck            # tsc --noEmit

# Spelling
pnpm spellcheck           # cspell; add legit new words to .vscode/cspell.json

# Upgrade safety
pnpm build:upgrade-info   # emit build-info for the validator
pnpm validate-upgrade     # OpenZeppelin upgrade-safety check

# Dependencies
pnpm audit:deps           # fails on a high or critical npm advisory
```

`audit:deps` fails on a high or critical npm advisory, and so does its CI job,
which also prints every lower one. Prefer a compatible update or override;
record an advisory accepted after review in `pnpm-workspace.yaml`'s
`auditConfig.ignoreGhsas`, with the reason beside it. Never fill that list with
`pnpm audit --ignore` or `--ignore-unfixable`: both write it themselves, with
no reason.

### Static analysis (slither)

Slither compiles through `forge`, so run it with this repo's pinned Foundry
toolchain. Install it into a virtualenv rather than globally:

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install slither-analyzer

slither . --filter-paths "dependencies|node_modules|test"
```

`.venv/` is gitignored. The filter drops vendored code and the test tree,
which are not ours to fix. CI installs the latest release, so upgrade
before comparing findings — they differ between versions.

CI runs the same command and pipes the JSON through
`scripts/slither-parse.js`, which prints findings by severity and **fails
the job only on High impact** — Medium and below are advisory, so read them
rather than assuming a green pipeline means a clean report.

Warnings are acceptable; lint **errors** must be resolved before a merge
request is accepted. Spelling is advisory — the CI `spellcheck` job surfaces
unknown words without blocking a merge.

### Solidity style

- **Version:** `^0.8.27` for implementations, proxies, and deployment
  contracts (compiled with solc 0.8.35, EVM target `cancun`, `via_ir`
  enabled). Public and internal interfaces use `>=0.8.4 <0.9`;
  compiler-specific test harnesses may pin an exact version.
- **Named imports** only: `import {Foo} from "path/to/Foo.sol";`
- **Custom errors** instead of revert strings: `require(condition, CustomError());`
- **NatSpec** on public interfaces.
- Max line length: 119 characters. Double quotes.
- Function parameters: each on its own line, prefixed with `_`.
- Visibility and mutability on one indented line after the parameter list,
  `returns` on the next; opening brace on its own line. Example:
  ```solidity
  function doSomething(
      uint256 _value,
      address _target
  )
      external view
      returns (uint256)
  {
      ...
  }
  ```

## Commits

Follow [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/).
No co-authored-by lines.

| Type | When to use |
| --- | --- |
| `feat` | Adding new features or functionality |
| `fix` | Fixing a bug |
| `refactor` | Changing code structure, names, or logic without changing behavior |
| `perf` | Improving performance (e.g. gas) without changing behavior |
| `style` | Formatting or whitespace only; the code tokens are unchanged |
| `test` | Adding or updating tests |
| `docs` | Documentation changes |
| `chore` | Maintenance tasks (dependencies, tooling, etc.) |
| `ci` | CI/CD pipeline changes |
