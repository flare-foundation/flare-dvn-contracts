/**
 * The explorers' status API, faked in the child process.
 *
 * Loaded with `--import` ahead of the script under test, so `fetch` is already
 * replaced by the time the script asks anything. Nothing in the script is
 * arranged for testing: it holds the real explorer URLs, and the intercept
 * knows them by shape, passing everything else - the fake RPC above all - to
 * the real `fetch`.
 *
 * Without this the suite would ask the public explorers about the fixture
 * addresses, which are real deployments with real source: every case would
 * depend on the network, on a rate limit, and on what happens to be published
 * that day.
 *
 * FAKE_EXPLORER_STATUS carries a JSON object keyed by `explorer` or by
 * `explorer@address`, the more specific winning, with `default` as the
 * fallback. FAKE_EXPLORER_LOG names a file that every request is appended to,
 * so a case can count them - two lines for one query is the retry.
 */
type Mode =
  | "absent"
  | "published"
  | "partial"
  | "throttled"
  // Refuses the first request for an address and answers the next, which is
  // what a retry is for and the only way to see one recover.
  | "throttled-once"
  | "garbage"
  // Bodies that parse and are still nothing an explorer would send. The array
  // is the one that survives a `typeof` check.
  | "null-body"
  | "array-body"
  | "offline";

interface Canned {
  code: number;
  body: unknown;
  headers?: Record<string, string>;
}

const modes: Record<string, Mode> = JSON.parse(process.env["FAKE_EXPLORER_STATUS"] ?? "{}") as Record<string, Mode>;
const logPath = process.env["FAKE_EXPLORER_LOG"];

/** Which explorer a URL belongs to, or undefined when it is not one of theirs. */
function explorerOf(url: string): "blockscout" | "etherscan" | "sourcify" | undefined {
  if (url.includes("/v2/smart-contracts/")) {
    return "blockscout";
  }
  if (url.includes("api.etherscan.io")) {
    return "etherscan";
  }
  if (url.includes("sourcify.dev")) {
    return "sourcify";
  }
  return undefined;
}

/** The trailing path segment or `address` parameter, whichever carries it. */
function addressOf(url: string): string {
  const parsed = new URL(url);
  return parsed.searchParams.get("address") ?? parsed.pathname.split("/").pop() ?? "";
}

function modeFor(explorer: string, address: string): Mode {
  return modes[`${explorer}@${address}`] ?? modes[explorer] ?? modes["default"] ?? "absent";
}

/** How many times each address has been asked about, so a mode can vary by attempt. */
const asked = new Map<string, number>();

function blockscoutAnswer(mode: Mode): Canned {
  switch (mode) {
    case "published":
      return { code: 200, body: { is_verified: true, is_partially_verified: false } };
    case "partial":
      return { code: 200, body: { is_verified: true, is_partially_verified: true } };
    case "throttled":
      return { code: 429, body: { message: "Too many requests" }, headers: { "retry-after": "0" } };
    default:
      return { code: 404, body: { message: "Not found" } };
  }
}

function etherscanAnswer(mode: Mode): Canned {
  switch (mode) {
    case "published":
    case "partial":
      return { code: 200, body: { status: "1", message: "OK", result: [{ SourceCode: "contract Fixture {}" }] } };
    case "throttled":
      // Etherscan refuses with a 200, which is the whole reason the script
      // reads the body rather than the code.
      return { code: 200, body: { status: "0", message: "NOTOK", result: "Max rate limit reached" } };
    default:
      return { code: 200, body: { status: "1", message: "OK", result: [{ SourceCode: "" }] } };
  }
}

function sourcifyAnswer(mode: Mode): Canned {
  switch (mode) {
    case "published":
      return { code: 200, body: { match: "exact_match" } };
    case "partial":
      return { code: 200, body: { match: "match" } };
    case "throttled":
      return { code: 429, body: { message: "Too many requests" }, headers: { "retry-after": "0" } };
    default:
      return { code: 404, body: { match: null } };
  }
}

const answerers = {
  blockscout: blockscoutAnswer,
  etherscan: etherscanAnswer,
  sourcify: sourcifyAnswer,
};

const realFetch = globalThis.fetch.bind(globalThis);

type FetchInput = Parameters<typeof fetch>[0];

globalThis.fetch = async (input: FetchInput, init?: RequestInit) => {
  const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
  const explorer = explorerOf(url);
  if (explorer === undefined) {
    return realFetch(input, init);
  }

  const address = addressOf(url);
  const key = `${explorer}@${address}`;
  const attempt = (asked.get(key) ?? 0) + 1;
  asked.set(key, attempt);

  const wanted = modeFor(explorer, address);
  const mode: Mode = wanted === "throttled-once" ? (attempt === 1 ? "throttled" : "published") : wanted;
  if (logPath !== undefined) {
    const { appendFileSync } = await import("node:fs");
    appendFileSync(logPath, `${JSON.stringify({ explorer, address, mode, at: Date.now() })}\n`);
  }

  if (mode === "offline") {
    throw new TypeError("fetch failed");
  }
  if (mode === "null-body" || mode === "array-body") {
    const body = mode === "null-body" ? "null" : "[]";
    return new Response(body, { status: 200, headers: { "content-type": "application/json" } });
  }
  if (mode === "garbage") {
    // A 200 that is not JSON at all: the shape a Blockscout error page takes,
    // and the reason `answer.ok` is not enough to read as source.
    return new Response("<html>upstream error</html>", {
      status: 200,
      headers: { "content-type": "text/html" },
    });
  }

  const canned = answerers[explorer](mode);
  return new Response(JSON.stringify(canned.body), {
    status: canned.code,
    headers: { "content-type": "application/json", ...canned.headers },
  });
};
