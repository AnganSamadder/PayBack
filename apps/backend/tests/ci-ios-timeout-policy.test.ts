import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";

const workflow = readFileSync(resolve(process.cwd(), "../../.github/workflows/ci.yml"), "utf8");
const build = workflow.split("\n  ios-build:")[1].split("\n  ios-tests:")[0];
const tests = workflow.split("\n  ios-tests:")[1];

function plan(event: string) {
  const script = workflow.match(/id: ios-test-plan\n +run: \|\n((?: {10}.*\n)+)/)?.[1];
  if (!script) throw new Error("Missing iOS test planner");
  const directory = mkdtempSync(resolve(tmpdir(), "ios-plan-"));
  const output = resolve(directory, "output");
  try {
    execFileSync("bash", ["-ec", script], {
      env: { GITHUB_EVENT_NAME: event, GITHUB_OUTPUT: output }
    });
    const line = readFileSync(output, "utf8");
    expect(line).toMatch(/^matrix=/);
    return JSON.parse(line.slice("matrix=".length));
  } finally {
    rmSync(directory, { recursive: true });
  }
}

describe("iOS CI policy", () => {
  it("runs only the normal suite on PRs", () => {
    expect(plan("pull_request")).toEqual({ include: [{ sanitizer: "none", timeout: 90 }] });
  });

  it("runs the normal suite and both sanitizers on main pushes", () => {
    expect(plan("push")).toEqual({
      include: [
        { sanitizer: "none", timeout: 90 },
        { sanitizer: "thread", timeout: 90 },
        { sanitizer: "address", timeout: 90 }
      ]
    });
  });

  it("uses the quality gate matrix and its timeout for iOS tests", () => {
    expect(workflow).toContain("ios-test-matrix: ${{ steps.ios-test-plan.outputs.matrix }}");
    expect(tests).toContain("matrix: ${{ fromJSON(needs.quality-gate.outputs.ios-test-matrix) }}");
    expect(tests).toContain("timeout-minutes: ${{ matrix.timeout }}");
    expect(tests).not.toContain("matrix.run_on_pr");
  });

  it("boots a simulator only for tests and propagates build failures through xcpretty", () => {
    expect(build).not.toMatch(/simctl boot|open -a Simulator/);
    expect(build).toContain("set -o pipefail");
    expect(build).toContain("clean build | xcpretty");
    expect(tests).toContain("simctl bootstatus");
  });

  it("keeps the local parity script's documented budgets synchronized", () => {
    const localParityScript = readFileSync(
      resolve(process.cwd(), "../../scripts/test-ci-locally.sh"),
      "utf8"
    );
    expect(localParityScript).not.toContain("CI_JOB_TIMEOUT_MINUTES=75");
    expect(localParityScript.match(/CI_JOB_TIMEOUT_MINUTES=90/g)).toHaveLength(1);
  });
});
