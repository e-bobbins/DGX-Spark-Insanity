#!/usr/bin/env bash
# benchmark.sh - Verdict-driven performance benchmark for the DGX Spark LLM Stack
#
# Answers "does it work under load?" with a verdict per scenario:
#   PASS     - within thresholds
#   DEGRADED - outside thresholds but no failures (triage hint printed)
#   FAIL     - errors, timeouts, or hung requests
#
# Runs against the LiteLLM gateway from the hub or any client on the
# lab network. Emits a summary table, triage hints mapped to the tuning
# hypothesis tickets, and a machine-readable artifact JSON per run in
# benchmark-results/.
#
# Usage:
#   ./scripts/benchmark.sh --base-url http://10.0.0.30:4000 --api-key sk-...
#   ./scripts/benchmark.sh --help
#
# Requires: bash 4+, curl, jq. No other dependencies.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RESULTS_DIR="${KIT_DIR}/benchmark-results"
RUN_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_DIR="${RESULTS_DIR}/${RUN_STAMP}"
mkdir -p "${RUN_DIR}"

# ---------------------------------------------------------------------------
# Configuration (single block - adjust thresholds once real numbers exist)
# ---------------------------------------------------------------------------
BASE_URL="${BASE_URL:-}"
API_KEY="${API_KEY:-}"
MODEL="${MODEL:-qwen3.6-35b-a3b-nvfp4}"

# Scenarios: name             concurrency  prompt_tokens  max_output
SCENARIOS=(
  "single:1:2048:256"
  "medium:5:4096:256"
  "slam:15:8192:256"
)

# Verdict thresholds per scenario (applied to ALL scenarios; the slam
# scenario is expected to be slower, but a hang is a hang).
THRESH_TTFT_FAIL_S=30    # p95 time-to-first-token beyond this = FAIL
THRESH_TTFT_WARN_S=8     # p95 beyond this = DEGRADED
THRESH_TPS_WARN=15       # decode tok/s below this = DEGRADED
THRESH_TPS_FAIL=5        # below this = FAIL
THRESH_ERR_RATE_FAIL=0   # any non-2xx/hung request = at least DEGRADED
THRESH_ERR_RATE=5        # percent errors beyond this = FAIL
THRESH_HANGS_FAIL=0      # hung requests (no first token) always DEGRADE

# Optional direct vLLM /metrics (worker) URL for counter snapshots. When set,
# key scheduler counters are captured before/after each run - the primary
# KV-preemption diagnosis (research/vllm-v1-scheduler-agentic-concurrency-dgx-spark.md).
VLLM_METRICS_URL="${VLLM_METRICS_URL:-}"
METRICS_GREP='vllm:(num_preemptions|kv_cache_usage_perc|num_requests_waiting|num_requests_running|gpu_prefix_cache_hit_rate|gpu_prefix_cache_queries)'

snapshot_metrics() {
  local tag="$1"
  [ -n "${VLLM_METRICS_URL}" ] || return 0
  curl -sS -m 5 "${VLLM_METRICS_URL}" \
    | grep -E "${METRICS_GREP}" > "${RUN_DIR}/metrics-${tag}.txt" 2>/dev/null
}

# Map of triage hints for DEGRADED verdicts.
triage_hint() {
  # $1 = scenario, $2 = dominant symptom
  case "$2" in
    ttft)    echo "TTFT-dominated: prefill or queueing. If cache hit rate is low, check prefix caching (research/); if queue depth ~> concurrency, check vLLM max_num_seqs and max_num_batched_tokens (tickets/ticket-2-vllm-concurrency-tuning.md)" ;;
    tps)     echo "Decode-throughput-bound: check GB10 bandwidth expectations (research/gb10-throughput-ceilings.md), quantization path, and whether the harness measures total/elapsed (prefill included) vs true decode rate" ;;
    errors)  echo "Errors at the gateway: LiteLLM timeouts/retries, key limits, or model load. Check hub logs before touching vLLM" ;;
    hangs)   echo "Completion-less requests: scheduler queue overflow or preemption storms. Correlate with vLLM /metrics (num_requests_waiting, preempted) (tickets/ticket-2-vllm-concurrency-tuning.md)" ;;
    *)       echo "No single dominant symptom - inspect the raw artifact"
  esac
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
usage() { grep '^#   ' "${BASH_SOURCE[0]}" | head -6; exit 0; }

while [ $# -gt 0 ]; do
  case "$1" in
    --base-url) BASE_URL="$2"; shift 2 ;;
    --api-key)  API_KEY="$2"; shift 2 ;;
    --model)    MODEL="$2"; shift 2 ;;
    --vllm-metrics-url) VLLM_METRICS_URL="$2"; shift 2 ;;
    --help|-h)  usage ;;
    *) echo "Unknown arg: $1" >&2; usage ;;
  esac
done

[ -z "${BASE_URL}" ] && { echo "ERROR: --base-url (or BASE_URL env) required" >&2; exit 2; }
[ -z "${API_KEY}" ]  && { echo "ERROR: --api-key (or API_KEY env) required" >&2; exit 2; }
command -v jq >/dev/null || { echo "ERROR: jq is required" >&2; exit 2; }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# Generate approx N pseudowords of prompt text (deterministic, no shuf deps)
gen_prompt() {
  local n=$1 out="" i
  for ((i=0; i<n; i+=7)); do
    out="${out} the quick brown fox jumps over lazy dog"
  done
  printf 'Summarize the following text in one short paragraph: %s' "${out}"
}


# One request: streams and records TTFT + usage in seconds-based timing.
# Appends a JSON object line to $OUTFILE. Never dies: errors become JSON.
run_request() {
  local id="$1" outfile="$2" ptok="$3" maxout="$4" total=-1 ttft=-1 first_line body usage
  body=$(gen_prompt "${ptok}")
  first_line="./.bench-${id}.txt"
  rm -f "${first_line}"
  # Stream; capture http code + time-to-first-data via curl -w.
  local http_code timings ttft
  http_code=; timings=
  timings=$(curl -sN -o "${first_line}" -w '%{http_code} %{time_starttransfer} %{time_total}' -m 600 \
    -H "Authorization: Bearer ${API_KEY}" \
    -H 'Content-Type: application/json' \
    -X POST "${BASE_URL}/v1/chat/completions" \
    -d '{"model":"'"${MODEL}"'","stream":true,"stream_options":{"include_usage":true},"max_tokens":'"${maxout}"',"messages":[{"role":"user","content":"'"${body//\"/}"'"}]}' \
  ) || http_code="curl-err"
  if [ -z "${timings}" ]; then
    http_code="${http_code:-curl-err}"
    ttft="-1"; total="-1"
  else
    code="${timings%% *}"
    rest="${timings#* }"
    ttft="${rest%% *}"
    total="${rest##* }"
    [ -n "${http_code}" ] || http_code="${code}"
  fi
  # Usage rides the final SSE chunk (we request stream_options.include_usage).
  usage="null"
  if [ -s "${first_line}" ]; then
    usage=$(sed -n 's/^data: //p' "${first_line}" 2>/dev/null |
      grep '"usage"' | tail -1 | jq -c '.usage // empty' 2>/dev/null || echo "")
    [ -n "${usage}" ] || usage="null"
  fi
  jq -cn \
    --arg id "${id}" --arg http "${http_code}" \
    --argjson total "${total}" --argjson ttft "${ttft}" \
    --argjson usage "${usage}" \
    '{id:$id, http_code:$http, ftft:$ttft, elapsed:$total, usage:$usage}' \
    >> "${outfile}"
  rm -f "${first_line}"
}

# ---------------------------------------------------------------------------
# Scenario runner
# ---------------------------------------------------------------------------
run_scenario() {
  local name="$1" conc="$2" ptok="$3" maxout="$4"
  local outfile="${RUN_DIR}/${name}.jsonl"
  local i pids=()
  snapshot_metrics "${name}-before"
  : > "${outfile}"
  echo "--- scenario: ${name} (concurrency=${conc}, prompt~${ptok} tokens, max_output=${maxout})"

  for ((i=1; i<=conc; i++)); do
    run_request "${name}-${i}" "${outfile}" "${ptok}" "${maxout}" &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do wait "${pid}" 2>/dev/null || true; done
  snapshot_metrics "${name}-after"

  # Aggregate metrics from artifact lines.
  local n ttfts errs hangs p95ttft sum_out sum_total cache_tok
  n=$(wc -l < "${outfile}")
  errs=$(jq -s '[.[] | select(.http_code != "200")] | length' "${outfile}")
  hangs=$(jq -s '[.[] | select(.ftft < 0)] | length' "${outfile}")
  ttfts=$(jq -s '[.[] | select(.ftft >= 0) | .ftft] | sort' "${outfile}")
  p95ttft=$(jq -r 'if length > 0 then .[length*95/100 | floor] else -1 end' <<< "${ttfts}")
  sum_out=$(jq -s '[.[] | .usage.completion_tokens // 0] | add' "${outfile}")
  sum_total=$(jq -s '[.[] | .elapsed] | add' "${outfile}")
  cache_tok=$(jq -s '[.[] | .usage.prompt_tokens_details.cached_tokens // 0] | add' "${outfile}")

  # Decode tok/s: total output tokens across elapsed seconds (conservative).
  local tps
  tps=$(awk -v o="${sum_out}" -v t="${sum_total}" 'BEGIN { if (t>0) printf "%.1f", o/t; else print 0 }')
  local err_rate
  err_rate=$(awk -v e="${errs}" -v n="${n}" 'BEGIN { if (n>0) printf "%.0f", 100*e/n; else print 100 }')

  # Verdict.
  local verdict symptom hint
  local tps_fail
  tps_fail=$(awk -v t="${tps}" -v lim="${THRESH_TPS_FAIL}" 'BEGIN{print (t<lim)?1:0}')
  if [ "${err_rate}" -ge "${THRESH_ERR_RATE}" ] || [ "${tps_fail}" = "1" ]; then
    verdict="FAIL"
  elif [ "${p95ttft}" -ge "${THRESH_TTFT_FAIL_S}" ] || [ "${hangs}" -gt "${THRESH_HANGS_FAIL}" ]; then
    verdict="FAIL"
  elif [ "${p95ttft}" -ge "${THRESH_TTFT_WARN_S}" ] || [ "$(awk -v t="${tps}" -v lim="${THRESH_TPS_WARN}" 'BEGIN{print (t<lim)?1:0}')" = "1" ] || [ "${errs}" -gt "${THRESH_ERR_RATE_FAIL}" ]; then
    verdict="DEGRADED"
  else
    verdict="PASS"
  fi

  if [ "${verdict}" = "DEGRADED" ]; then
    if [ "${p95ttft}" -ge "${THRESH_TTFT_WARN_S}" ] || [ "${hangs}" -gt 0 ]; then symptom="ttft"
    elif [ "$(awk -v t="${tps}" -v lim="${THRESH_TPS_WARN}" 'BEGIN{print (t<lim)?1:0}')" = "1" ]; then symptom="tps"
    else symptom="errors"; fi
  elif [ "${verdict}" = "FAIL" ]; then
    symptom="errors"
  else
    symptom="none"
  fi
  hint=$(triage_hint "${name}" "${symptom}")

  # Aggregate JSON for the run artifact.
  jq -cn --arg s "${name}" --arg v "${verdict}" \
    --argjson n "${n}" --argjson errs "${errs}" --argjson hangs "${hangs}" \
    --argjson p95 "${p95ttft}" --argjson tps "${tps}" --argjson cache "${cache_tok}" \
    --arg hint "${hint}" \
    '{scenario:$s, verdict:$v, requests:$n, errors:$errs, hangs:$hangs,
      p95_ttft_s:$p95, decode_tok_per_s:$tps, cached_tokens:$cache, triage:$hint}' \
    > "${RUN_DIR}/${name}.summary.json"

  printf '  %-8s requests=%d errors=%d hangs=%d p95_TTFT=%ss tok/s=%s cached_tokens=%s\n' \
    "${verdict}" "${n}" "${errs}" "${hangs}" "${p95ttft}" "${tps}" "${cache_tok}"

  # Prefix-cache evidence (ticket 3): benchmark prompts are deterministic,
  # so identical prompts within a scenario should report cached prompt
  # tokens from the second request on. Zero cached tokens with 200s means
  # either prompt_tokens_details is being stripped upstream or the cache
  # is off. Note: a single-request scenario (concurrency=1) legitimately
  # reports 0 on its first run; the metric snapshot carries the counters.
  local sum_prompt
  sum_prompt=$(jq -s '[.[] | .usage.prompt_tokens // 0] | add' "${outfile}")
  if [ "${verdict}" != "FAIL" ] && [ "${n}" -gt 1 ]; then
    if [ "$(awk -v c="${cache_tok}" 'BEGIN{print (c>0)?1:0}')" = "1" ]; then
      echo "           prefix cache: ACTIVE (${cache_tok}/${sum_prompt} prompt tokens served from cache)"
    else
      echo "           prefix cache: NOT OBSERVED (0 cached of ${sum_prompt} prompt tokens) - check usage.prompt_tokens_details survives LiteLLM (ticket 3)"
    fi
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
echo "=== DGX Spark LLM Stack benchmark ==="
echo "endpoint: ${BASE_URL}  model: ${MODEL}  run: ${RUN_STAMP}"

# Health gate: don't benchmark a deployment that isn't up.
if ! curl -fsS -o /dev/null -m 5 "${BASE_URL}/health/liveliness" 2>/dev/null; then
  echo "FAIL: LiteLLM health endpoint unreachable at ${BASE_URL}" >&2
  exit 2
fi

for spec in "${SCENARIOS[@]}"; do
  IFS=: read -r sname scon sptok smax <<< "${spec}"
  run_scenario "${sname}" "${scon}" "${sptok}" "${smax}"
done

# Final verdict table.
echo ""
echo "=== VERDICTS ==="
overall="PASS"
jq -s 'map({scenario, verdict, p95_ttft_s, decode_tok_per_s, errors, hangs, triage})' \
  "${RUN_DIR}"/*.summary.json > "${RUN_DIR}/run.json"
while IFS=$'\t' read -r s v p95 tps hint; do
  printf '%-8s %-8s p95_TTFT=%-6s tok/s=%-6s\n' "${s}" "${v}" "${p95}" "${tps}"
  [ "${v}" = "PASS" ] || overall="${v}"
  [ "${v}" != "PASS" ] && printf '         triage: %s\n' "${hint}"
done < <(jq -r '.[] | [.scenario, .verdict, (.p95_ttft_s|tostring), (.decode_tok_per_s|tostring), .triage] | join("\t")' "${RUN_DIR}/run.json")

echo ""
echo "artifacts: ${RUN_DIR}"
[ "${overall}" = "PASS" ] && exit 0 || exit 1
