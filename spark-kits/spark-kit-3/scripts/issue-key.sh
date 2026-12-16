#!/usr/bin/env bash
# issue-key.sh - Issue a LiteLLM virtual key for an end user (verified path)
#
# Creates a virtual key scoped to a model alias with optional RPM/TPM budgets
# and max spend — free LiteLLM core, POST /key/generate. Student keys stay
# restricted to the model alias(es) you name; the teacher/admin keeps the
# master key (secrets/litellm_master_key.txt) for the admin UI.
#
# Usage:
#   ./scripts/issue-key.sh --user "student-01" \
#       [--models "qwen3.6-35b-a3b-nvfp4"] \
#       [--rpm 30] [--tpm 200000] [--max-budget 10.0] \
#       [--duration 30d] [--base-url http://10.0.0.30:4000] [--json]
#   ./scripts/issue-key.sh --info "student-01"   # show a key's spend/usage
#
# Defaults for --models come from the inventory (the hub's recipe's
# served_model_name). Defaults for --base-url: http://<hub ip from
# inventory>:4000.
#
# Usage visibility: every completion response carries a usage object with
# prompt/completion tokens and prompt_tokens_details.cached_tokens (prefix
# cache), so students can see their own per-request consumption. The
# teacher sees totals per key via --info or the admin UI.
#
# Requires: bash, curl, jq, yq (scripts/ensure-yq.sh can install it).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
INVENTORY_FILE="${KIT_DIR}/inventory.yaml"

usage() { sed -n '2,25p' "${BASH_SOURCE[0]}"; exit 0; }

USER_NAME="" MODELS="" RPM="" TPM="" MAX_BUDGET="" DURATION="" BASE_URL="" JSON_OUT=0 INFO_MODE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --user) USER_NAME="$2"; shift 2 ;;
        --models) MODELS="$2"; shift 2 ;;
        --rpm) RPM="$2"; shift 2 ;;
        --tpm) TPM="$2"; shift 2 ;;
        --max-budget) MAX_BUDGET="$2"; shift 2 ;;
        --duration) DURATION="$2"; shift 2 ;;
        --base-url) BASE_URL="$2"; shift 2 ;;
        --json) JSON_OUT=1; shift ;;
        --info) INFO_MODE=1; USER_NAME="$2"; shift 2 ;;
        --help|-h) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

[ -n "${USER_NAME}" ] || { echo "ERROR: --user is required (e.g. --user student-01)" >&2; exit 1; }

[ -n "${BASE_URL}" ] || BASE_URL="http://$(yq eval '.nodes[] | select(.role == "hub+" or .role == "hub+worker") | .lan_ip' "${INVENTORY_FILE}" 2>/dev/null | head -1):4000"
[ "${BASE_URL}" != "http://:4000" ] || { echo "ERROR: no hub IP in ${INVENTORY_FILE}; pass --base-url" >&2; exit 1; }

KEY_FILE="${KIT_DIR}/secrets/litellm_master_key.txt"
[ -s "${KEY_FILE}" ] || { echo "ERROR: ${KEY_FILE} missing/empty — deploy the hub first." >&2; exit 1; }
MASTER_KEY="$(cat "${KEY_FILE}")"

# --info: admin-side usage/spend lookup for one key alias.
if [ "${INFO_MODE}" = "1" ]; then
    # key/info responds with the key's metadata, spend, and budget state.
    INFO="$(curl -fsS -m 15 "${BASE_URL}/key/info?key=${USER_NAME}" \
        -H "Authorization: Bearer ${MASTER_KEY}" 2>/dev/null)"
    if [ -z "${INFO}" ]; then
        echo "ERROR: /key/info returned nothing for '${USER_NAME}'. The endpoint's" >&2
        echo "shape varies between LiteLLM versions; the admin UI is the authoritative" >&2
        echo "view of per-key spend and usage." >&2
        exit 1
    fi
    echo "${INFO}" | jq '{key_alias: (.info.key_alias // .key_alias // empty),
        spend: (.info.spend // .spend // empty),
        max_budget: (.info.max_budget // .max_budget // empty),
        tpm: (.info.tpm_limit // .tpm // empty),
        rpm: (.info.rpm_limit // .rpm // empty),
        models: (.info.models // .models // empty),
        expires: (.info.expires // .expires // empty),
        raw: .}'
    exit 0
fi

# Default model alias: the hub node's recipe's served_model_name.
if [ -z "${MODELS}" ]; then
    RECIPE="$(yq eval '.nodes[] | select(.role == "hub+worker" or .role == "hub") | .model_recipe' "${INVENTORY_FILE}" 2>/dev/null | head -1)"
    MODELS="$(yq eval ".recipes.\"${RECIPE}\".served_model_name // \"${RECIPE}\"" "${INVENTORY_FILE}" 2>/dev/null)"
    [ -n "${MODELS}" ] && [ "${MODELS}" != "null" ] || MODELS="${RECIPE}"
fi

# Build the JSON payload. models scopes the key: requests for any other
# alias are rejected AND the alias is hidden from the key's model list.
PAYLOAD="$(jq -cn --arg key "${USER_NAME}" --arg models "${MODELS}" '
    {key_alias: $key, models: ($models | split(",") | map(gsub("^ +| +$";"")))}')"
[ -n "${RPM}" ] && PAYLOAD="$(echo "${PAYLOAD}" | jq --argjson v "${RPM}" '. + {rpm: $v}')"
[ -n "${TPM}" ] && PAYLOAD="$(echo "${PAYLOAD}" | jq --argjson v "${TPM}" '. + {tpm: $v}')"
[ -n "${MAX_BUDGET}" ] && PAYLOAD="$(echo "${PAYLOAD}" | jq --argjson v "${MAX_BUDGET}" '. + {max_budget: $v}')"
[ -n "${DURATION}" ] && PAYLOAD="$(echo "${PAYLOAD}" | jq --arg v "${DURATION}" '. + {duration: $v}')"

RESPONSE="$(curl -fsS -X POST "${BASE_URL}/key/generate" \
    -H "Authorization: Bearer ${MASTER_KEY}" \
    -H "Content-Type: application/json" \
    -d "${PAYLOAD}")"

if [ "${JSON_OUT}" = "1" ]; then
    echo "${RESPONSE}"
    exit 0
fi

NEW_KEY="$(echo "${RESPONSE}" | jq -r '.key')"
EXPIRES="$(echo "${RESPONSE}" | jq -r '.expires // "never"')"
echo "Issued key for '${USER_NAME}':"
echo "  key:      ${NEW_KEY}"
echo "  models:   ${MODELS}"
[ -n "${RPM}" ] && echo "  rpm:      ${RPM}"
[ -n "${TPM}" ] && echo "  tpm:      ${TPM}"
[ -n "${MAX_BUDGET}" ] && echo "  budget:   \$${MAX_BUDGET} max"
echo "  expires:  ${EXPIRES}"
echo ""
echo "Hand the key to the user; they set it as their agent's API key with"
echo "base URL ${BASE_URL}/v1. Store nothing on paper — revoke/reissue via"
echo "the admin UI or: curl -X POST ${BASE_URL}/key/delete -H 'Authorization: Bearer ${MASTER_KEY}' -d '{\"keys\": [\"<key>\"]}'"
