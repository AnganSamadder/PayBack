#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/config" "$tmp/bin"
cp "$root/scripts/purchase-acceptance-smoke.mjs" "$tmp/scripts/"
printf '%s\n' '#!/bin/sh' ': > called-npm' 'exit 99' > "$tmp/bin/npm"
chmod +x "$tmp/bin/npm"

# Never invoke a real CLI, even when exercising the preflight success case.
node="$(command -v node)"
for expiry in "2000-01-01T00:00:00Z" "invalid" "" "2098-02-30T00:00:00Z" "2099-01-01T00:00:00Z"; do
    "$node" -e '
      const manifest = require(process.argv[1]);
      manifest.expiresAt = process.argv[2] || undefined;
      console.log(JSON.stringify(manifest));
    ' "$root/config/PurchaseAcceptanceTarget.json" "$expiry" > "$tmp/config/PurchaseAcceptanceTarget.json"
    if env -i PATH="$tmp/bin" "$node" "$tmp/scripts/purchase-acceptance-smoke.mjs" > "$tmp/result" 2>&1; then
        echo "Smoke unexpectedly completed with a disabled CLI" >&2
        exit 1
    fi
    if [[ "$expiry" == 2099-* ]]; then
        test -f "$tmp/called-npm"
    elif [[ -e "$tmp/called-npm" ]] || ! grep -q 'requires an unexpired' "$tmp/result"; then
        echo "Invalid or expired manifest reached the CLI or failed for the wrong reason" >&2
        exit 1
    fi
done
echo "Acceptance expiry checks passed (five cases, no network)"

# A future date cannot redirect the test to another project, a shared service or
# a different account. The disabled npm executable records any attempted call.
rm "$tmp/called-npm"
for variant in production shared otherHost project deployment reference argument override provider; do
    "$node" -e '
      const manifest = require(process.argv[1]);
      const overrides = {
        production: { deploymentUrl: "https://tacit-marmot-746.convex.cloud" },
        shared: { deploymentUrl: "https://flippant-bobcat-304.convex.cloud" },
        otherHost: { deploymentUrl: "https://test.convex.cloud.example.org" },
        project: { projectId: 0 }, deployment: { deploymentId: 0 }, reference: { reference: "prod" }
      };
      console.log(JSON.stringify({ ...manifest, expiresAt: "2099-01-01T00:00:00Z", ...overrides[process.argv[2]] }));
    ' "$root/config/PurchaseAcceptanceTarget.json" "$variant" > "$tmp/config/PurchaseAcceptanceTarget.json"
    variable=CI=1
    set --
    if [[ "$variant" == "argument" ]]; then set -- --prod; fi
    if [[ "$variant" == "override" ]]; then variable=CONVEX_DEPLOYMENT=prod:fixture; fi
    if [[ "$variant" == "provider" ]]; then variable=PLAID_ENV=production; fi
    if env -i PATH="$tmp/bin" "$variable" "$node" "$tmp/scripts/purchase-acceptance-smoke.mjs" "$@" > "$tmp/result" 2>&1 ||
        [[ -e "$tmp/called-npm" ]] || ! grep -Fq 'AssertionError' "$tmp/result"; then
        echo "Invalid acceptance configuration did not stop before CLI ($variant)" >&2
        exit 1
    fi
done
echo "Acceptance target checks passed (nine cases, no network)"

# Even with the right URL, do not start the fixture if a server setting changed.
mkdir "$tmp/scripts/fixtures"
printf '%s\n' 'export function exercisePurchaseSmoke() { throw new Error("Fixture started"); }' > "$tmp/scripts/fixtures/purchase-smoke.mjs"
cat > "$tmp/bin/npm" <<'EOF'
#!/bin/sh
case "$6" in
    function-spec)
        printf '{"url":"%s","functions":[{"identifier":"purchases.js:createReceipt","visibility":{"kind":"public"}}]}\n' "$EXPECTED_URL"
        ;;
    env)
        test "$9" = "list" && test "${10}" = "--names-only" || exit 94
        printf 'PAYBACK_AUTH_ENV\nPAYBACK_ACCEPTANCE_EXPIRES_AT\n'
        if test "$SCENARIO" = "provider"; then printf 'PLAID_SANDBOX_SECRET\n'; fi
        ;;
    run)
        test "$9" = "--inline-query" || exit 95
        case "${10}" in "return "*PAYBACK_ACCEPTANCE_EXPIRES_AT*2099-01-01T00:00:00Z*) ;; *) exit 96;; esac
        if test "$SCENARIO" = "deadline"; then echo false; else echo true; fi
        ;;
    *) exit 97 ;;
esac
EOF
host="$("$node" -p 'require(process.argv[1]).deploymentUrl' "$tmp/config/PurchaseAcceptanceTarget.json")"
for scenario in provider deadline matched; do
    case "$scenario" in
        provider) reason="Unexpected deployment settings" ;;
        deadline) reason="Server target or deadline mismatch" ;;
        matched) reason="Fixture started" ;;
    esac
    if env -i PATH="$tmp/bin" EXPECTED_URL="$host" SCENARIO="$scenario" "$node" "$tmp/scripts/purchase-acceptance-smoke.mjs" > "$tmp/result" 2>&1 ||
        ! grep -Fq "$reason" "$tmp/result"; then
        echo "Unexpected hosted preflight outcome ($scenario)" >&2
        exit 1
    fi
done
echo "Hosted setting checks passed (three cases, no network)"

# The local runner must stop before starting even a fake backend or CLI.
mkdir -p "$tmp/local/apps/backend/convex"
cd "$tmp/local"
touch apps/backend/convex/schema.ts convex.json
check_local_refusal() {
    local reason="$1" variable="$2"
    shift 2
    if env -i PATH="$tmp/bin" PAYBACK_CONVEX_BINARY="$tmp/bin/npm" PAYBACK_CONVEX_CLI="$tmp/bin/npm" \
        "$variable" "$node" "$root/scripts/purchase-local-smoke.mjs" "$@" > "$tmp/result" 2>&1; then
        echo "The loopback smoke accepted unsafe configuration" >&2
        exit 1
    fi
    if [[ -e called-npm ]] || ! grep -Fq "$reason" "$tmp/result"; then
        echo "Expected loopback preflight refusal ($reason)" >&2
        exit 1
    fi
}
check_local_refusal "Local smoke accepts no deployment arguments" CI=1 --prod
check_local_refusal "Refusing deployment and provider overrides" CONVEX_DEPLOYMENT=prod:fixture
check_local_refusal "Refusing deployment and provider overrides" PLAID_ENV=production
touch .env.local
check_local_refusal "Refusing default environment files" CI=1
echo "Loopback isolation checks passed (four cases, no network)"
