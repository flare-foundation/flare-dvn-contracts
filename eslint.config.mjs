// @ts-check
import { includeIgnoreFile } from "@eslint/config-helpers";
import { defaultConfig } from "@flarenetwork/eslint-config-flare";
import prettier from "eslint-config-prettier";
import path from "node:path";
import { fileURLToPath } from "node:url";

const gitignorePath = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  ".gitignore",
);

export default [
  includeIgnoreFile(gitignorePath),
  ...defaultConfig,
  // CI helpers, outside tsconfig's deployment-only project. The shared config
  // type-checks whatever it lints, so an editor linting these reports a
  // parsing error rather than any rule.
  { ignores: ["scripts/*.js"] },
  prettier,
];
