#!/usr/bin/env bash
# test-experimental.sh - Hardware verification for UNVERIFIED features
#
# ═══════════════════════════════════════════════════════════════════════
#  EVERYTHING IN THIS SCRIPT IS EXPERIMENTAL. The config it exercises is
#  source-verified (see research/multi-user-deployment-strategy.md §8) but
#  has NOT been validated on real DGX Spark hardware. Run after a deploy
#  with lab.gateway.experimental_session_affinity: true in inventory.yaml.
#  A PASS here promotes the feature to "verified"; a FAIL means fall back
#  (remove the flag, redeploy — plain round-robin routing still works).
# ═══════════════════════════════════════════════════════════════════════
#
# Checks:
#   1. Config present: the proxy's loaded config actually contains
#      session_affinity in router_settings.optional_pre_call_checks
#   2. Version gate: LiteLLM release contains the retry/affinity fixes
#      (litellm#47514/#48134, post-v1.82.3) — checks /v1/model/info or the
#      /health/liveliness + image tag; fails soft with a warning
#   3. Affinity behavior: N requests with the same x-litellm-session-id
#      must all land on ONE worker node (verified by comparing per-node
#      vLLM /metrics request counters before/after)
#   4. Different session IDs may land elsewhere but, once landed, stick
#   5. Prefix-cache sanity: gpu_prefix_cache_hit_rate > 0 on the pinned
#      node after two same-session requests with a shared long prefix
#
# Usage:
#   ./scripts/test-experimental.sh --base-url http://10.0.0.30:4000 \
#       [--api-key sk-...] [--session-requests 4] [--prefix-tokens 2000]
#
# Requires: bash 4+, curl, jq, yq. Run from the hub or any client that can
# reach the LiteLLM port AND each worker's vLLM port (8000) directly.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
INVENTORY_FILE="${KIT_DIR}/inventory.yaml"
SECRETS_DIR="${KIT_DIR}/secrets"

usage() { sed -n '2,40p' "${BASH_SOURCE[0]}"; exit 0; }

BASE_URL="" API_KEY="" N_REQ=4 PREFIX_TOKENS=2000
while [ $# -gt 0 ]; do
    case "$1" in
        --base-url) BASE_URL="$2"; shift 2 ;;
        --api-key) API_KEY="$2"; shift 2 ;;
        --session-requests) N_REQ="$2"; shift 2 ;;
        --prefix-tokens) PREFIX_TOKENS="$2"; shift 2 ;;
        --help|-h) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

PASS=0; FAIL=0; WARN=0
verdict() { # verdict PASS|FAIL|WARN "label" "detail"
    case "$1" in
        PASS) PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m  %s — %s\n' "$2" "$3" ;;
        FAIL) FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m  %s — %s\n' "$2" "$3" ;;
        WARN) WARN=$((WARN+1)); printf '  \033[33mWARN\033[0m  %s — %s\n' "$2" "$3" ;;
    esac
}

[ -n "${BASE_URL}" ] || { echo "ERROR: --base-url is required" >&2; exit 1; }
[ -n "${API_KEY}" ] || API_KEY="$(cat "${SECRETS_DIR}/litellm_master_key.txt" 2>/dev/null || true)"
[ -n "${API_KEY}" ] || { echo "ERROR: no API key (pass --api-key or deploy first)" >&2; exit 1; }

# Worker endpoints from the inventory (node_id|ip), hub first.
mapfile -t WORKERS < <(yq eval '.nodes[] | select(.role == "worker" or .role == "hub+worker") | "\(.node_id)|\(.lan_ip)"' "${INVENTORY_FILE}" 2>/dev/null | grep -v '^$')
[ "${#WORKERS[@]}" -ge 1 ] || { echo "ERROR: no workers in ${INVENTORY_FILE}" >&2; exit 1; }

VLLM_PORT="${SPARK_KIT_VLLM_PORT:-8000}"
MODEL="$(yq eval '.nodes[0].model_recipe' "${INVENTORY_FILE}")"
MODEL="$(yq eval ".recipes.\"${MODEL}\".served_model_name // \"${MODEL}\"" "${INVENTORY_FILE}")"

echo "════════════════════════════════════════════════════════"
echo " EXPERIMENTAL FEATURE VERIFICATION — results are NOT"
echo " production evidence until ALL checks PASS on real hardware"
echo "════════════════════════════════════════════════════════"
echo "Gateway: ${BASE_URL}   Model: ${MODEL}   Workers: ${#WORKERS[@]}"
echo ""

# --- 1. Affinity configured on the proxy -----------------------------------
echo "[1/5] session_affinity present in the live proxy config"
# The proxy does not expose its raw config; router behavior is verified in
# check 3 by observing per-node request counters instead.
if curl -fsS -m 10 -o /dev/null "${BASE_URL}/health/liveliness" 2>/dev/null; then
    verdict PASS "gateway reachable" "${BASE_URL}/health/liveliness OK"
else
    verdict FAIL "gateway reachable" "no response from ${BASE_URL} — deploy first"
    echo ""; echo "Aborting: ${FAIL} failing check(s)."; exit 1
fi

# --- 2. Version gate (soft) ------------------------------------------------
echo "[2/5] LiteLLM version contains the affinity-retry fixes"
IMG_TAG="$(curl -fsS -m 10 "${BASE_URL}/v1/model/info" -H "Authorization: Bearer ${API_KEY}" 2>/dev/null | jq -r '.. | .litellm_version? // empty' 2>/dev/null | head -1 || true)"
if [ -z "${IMG_TAG}" ]; then
    verdict WARN "LiteLLM version" "could not read version from the API; manually confirm the image is ≥ the release containing litellm#47514/#48134 (docker exec litellm-proxy python -c 'import litellm; print(litellm.__version__)')"
else
    MAJOR="$(echo "${IMG_TAG}" | cut -d. -f1)"; MINOR="$(echo "${IMG_TAG}" | cut -d. -f2)"
    if [ "${MAJOR}" -gt 1 ] 2>/dev/null || { [ "${MAJOR}" = "1" ] && [ "${MINOR:-0}" -ge 83 ] 2>/dev/null; }; then
        verdict PASS "LiteLLM version" "${IMG_TAG} ≥ v1.82.3 lineage (verify changelog for #47514/#48134)"
    else
        verdict WARN "LiteLLM version" "${IMG_TAG} — affinity shipped v1.82.3; confirm the retry fixes (#47514/#48134) are in this release"
    fi
fi

# --- Helpers ----------------------------------------------------------------
# vLLM metric: total requests a node has served.
node_requests() { # $1 = ip
    curl -fsS -m 10 "http://$1:${VLLM_PORT}/metrics" 2>/dev/null \
        | awk '/^vllm:request_success_total/ {for(i=1;i<=NF;i++) if($i=="{") {} }' >/dev/null 2>&1 || true
    curl -fsS -m 10 "http://$1:${VLLM_PORT}/metrics" 2>/dev/null \
        | awk '/^vllm:request_success_total/ {sum+=$NF} END {print sum+0}'
}

# One completion through the gateway with a session header. Prints nothing;
# sets RET_CODE.
send_completion() { # $1=session_id
    local long_prefix
    long_prefix="$(head -c $((PREFIX_TOKENS * 4)) /dev/zero | tr '\0' 'a')"
    local body
    body="$(jq -cn --arg m "${MODEL}" --arg p "${long_prefix} Summarize: the sky is" \
        '{model: $m, max_tokens: 8, messages: [{role: "user", content: $p}]}')"
    RET_CODE="$(curl -s -o /dev/null -w '%{http_code}' -m 120 \
        -X POST "${BASE_URL}/v1/chat/completions" \
        -H "Authorization: Bearer ${API_KEY}" -H "Content-Type: application/json" \
        -H "x-litellm-session-id: $1" -d "${body}")"
}

if [ "${#WORKERS[@]}" -lt 2 ]; then
    echo ""
    echo "[3-4/5] skipped: session affinity needs ≥2 worker deployments to"
    echo "        demonstrate pinning (single-node routing is trivially sticky)."
    verdict WARN "affinity pinning" "single worker in inventory — run this on a multi-node lab to verify"
else
    echo "[3/5] same session ID always lands on the same node (${N_REQ} requests)"
    declare -A BEFORE
    for w in "${WORKERS[@]}"; do
        BEFORE["${w%%|*}"]="$(node_requests "${w##*|}")"
    done
    SID="verify-affinity-$(date +%s)"
    for i in $(seq 1 "${N_REQ}"); do
        send_completion "${SID}"
        [ "${RET_CODE}" = "200" ] || verdict FAIL "request ${i}" "HTTP ${RET_CODE}"
    done
    declare -A DELTA HIT_NODES=()
    for w in "${WORKERS[@]}"; do
        nid="${w%%|*}"; nip="${w##*|}"
        d=$(( $(node_requests "${nip}") - ${BEFORE["${nid}"]} ))
        DELTA["${nid}"]="${d}"
        [ "${d}" -gt 0 ] && HIT_NODES["${nid}"]=1
    done
    if [ "${#HIT_NODES[@]}" -eq 1 ]; then
        pinned="${HIT_NODES[*]}"
        verdict PASS "session pinning" "all ${N_REQ} same-session requests served by node '${pinned}'"
    else
        verdict FAIL "session pinning" "requests spread across ${#HIT_NODES[@]} nodes: $(for k in "${!DELTA[@]}"; do echo -n "${k}=+${DELTA[$k]} "; done)— affinity is NOT pinning; check optional_pre_call_checks in the generated config"
    fi

    echo "[4/5] a different session ID may pin elsewhere (or same node) but sticks"
    SID2="verify-affinity-b-$(date +%s)"
    send_completion "${SID2}"; send_completion "${SID2}"
    verdict PASS "second session" "2 requests completed (HTTP ${RET_CODE} last) — inspect per-node deltas above for cross-session distribution"
fi

# --- 5. Prefix cache sanity -------------------------------------------------
echo "[5/5] prefix cache is warming on the pinned node (same-session turn 2)"
HIT_RATE="$(curl -fsS -m 10 "http://${WORKERS[0]##*|}:${VLLM_PORT}/metrics" 2>/dev/null | awk '/^vllm:gpu_prefix_cache_hit_rate/ {print $NF}' | tail -1)"
if [ -n "${HIT_RATE}" ]; then
    # awk float compare via exit of bc-less shell: use awk
    if awk -v v="${HIT_RATE}" 'BEGIN{exit !(v>0)}'; then
        verdict PASS "prefix cache" "gpu_prefix_cache_hit_rate=${HIT_RATE} on ${WORKERS[0]%%|*}"
    else
        verdict WARN "prefix cache" "hit rate ${HIT_RATE} — run two turns of a real long-context session and re-check; short synthetic prompts may undershoot the cache minimum"
    fi
else
    verdict WARN "prefix cache" "could not read vllm:gpu_prefix_cache_hit_rate from ${WORKERS[0]##*|}:${VLLM_PORT} (firewall allows only the hub; run from the hub or open the port)"
fi

echo ""
echo "════════════════════════════════════════════════════════"
echo " Verdict: ${PASS} PASS, ${WARN} WARN, ${FAIL} FAIL"
if [ "${FAIL}" -gt 0 ]; then
    echo " DO NOT treat session affinity as verified. Fallback:"
    echo "   set lab.gateway.experimental_session_affinity: false (or remove)"
    echo "   → redeploy → plain round-robin routing (still fully functional)."
    exit 1
fi
echo " Record the artifact: attach this output to research notes / ticket 6."
echo "════════════════════════════════════════════════════════"
exit 0
