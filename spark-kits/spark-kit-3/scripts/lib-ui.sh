#!/usr/bin/env bash
# lib-ui.sh - Shared terminal UX layer for spark-kit-3 scripts.
#
# One visual language across deploy.sh, verify.sh, benchmark.sh,
# issue-key.sh and rollback.sh. Two rendering modes, selected automatically:
#
#   TTY   installer-style: section banner, step checklist with ok/fail/skip
#         marks, indented detail lines under the current step, and a
#         persistent bottom status line with spinner + elapsed time.
#   PLAIN quiet log polish: no ANSI, timestamps kept, fixed-width step
#         prefix "[03/09]", so piped output, CI logs and benchmark
#         artifacts stay machine-readable.
#
# Plain mode is forced when: stdout is not a TTY, UI_PLAIN=1, --plain is
# passed to ui_init, NO_COLOR is set, or TERM is "dumb".
#
# Dependency-free: ANSI escapes only. Long waits should call ui_status in
# their existing poll loops (the library keeps no background process).
#
# Usage in a script:
#   source "$(dirname "$0")/lib-ui.sh"
#   ui_init "Deploy" "hub+worker"
#   ui_begin_steps 6
#   ui_step "Checking prerequisites"
#   ui_detail "docker, yq, GPU"
#   ui_mark ok
#   ui_status_begin "waiting for vLLM healthy"   # then ui_status() per tick
#   ui_clear_status
#   ui_summary "URL" "http://..."
#   ui_next "./scripts/issue-key.sh alice"
#
# Demo of the full visual language:  ./scripts/lib-ui.sh --demo

# --- Mode detection ---------------------------------------------------------

UI_PLAIN=0
UI_COLOR=0
UI_HEADER="${UI_HEADER:-DGX Spark Lab}"
UI_STEPS_TOTAL=0
UI_STEPS_DONE=0
UI_STATUS_ACTIVE=""
UI_STATUS_START=0
UI_STEP_NAME=""
UI_STEP_START=0

# _ui_plain_check -- return 0 (use plain) when fancy rendering is unsafe.
# UI_PLAIN_FORCE=1 forces plain; UI_PLAIN_FORCE=0 forces fancy (for demos
# and screenshot tests); unset -> auto-detect.
_ui_plain_check() {
    case "${UI_PLAIN_FORCE:-}" in
        1) return 0 ;;
        0) return 1 ;;
    esac
    if [ -n "${NO_COLOR:-}" ] || [ "${TERM:-}" = "dumb" ]; then
        return 0
    fi
    # Not a TTY (piped, redirected, CI) -> plain.
    [ -t 1 ] || return 0
    return 1
}

# --- Low-level escape helpers ----------------------------------------------

# _ui_c SGR-CODE TEXT -- colorize TEXT when color is on, pass through else.
_ui_c() {
    if [ "${UI_COLOR}" = "1" ]; then
        printf '\033[%sm%s\033[0m' "$1" "$2"
    else
        printf '%s' "$2"
    fi
}

# _ui_fmt_secs SECS -> m:ss
_ui_fmt_secs() {
    printf '%d:%02d' "$(( $1 / 60 ))" "$(( $1 % 60 ))"
}

# --- Init / banner ----------------------------------------------------------

# ui_init SUBTITLE [--plain] -- banner. UI_HEADER customizes the prefix.
ui_init() {
    local subtitle="${1:-}" arg2="${2:-}"
    [ "${subtitle:-}" = "--plain" ] && { UI_PLAIN=1; subtitle="${arg2}"; }
    if _ui_plain_check; then
        UI_PLAIN=1
        UI_COLOR=0
    else
        UI_PLAIN=0
        UI_COLOR=1
    fi
    if [ "${UI_PLAIN}" = "1" ]; then
        echo "== ${UI_HEADER}: ${subtitle} =="
    else
        printf '\n'
        _ui_c "1;36" "── ${UI_HEADER} · ${subtitle} "
        local used=${#UI_HEADER}
        used=$((used + ${#subtitle} + 8))
        local _pad
        for _pad in $(seq 1 $(( 64 - used ))); do printf '─'; done
        printf '\n'
    fi
}

# ui_begin_steps N -- declare how many checklist steps to expect.
ui_begin_steps() {
    UI_STEPS_TOTAL="$1"
    UI_STEPS_DONE=0
}

# --- Steps ------------------------------------------------------------------

# ui_step NAME -- start checklist step N of TOTAL.
ui_step() {
    UI_STEPS_DONE=$((UI_STEPS_DONE + 1))
    UI_STEP_NAME="$1"
    UI_STEP_START=${SECONDS}
    if [ "${UI_PLAIN}" = "1" ]; then
        printf '[%02d/%02d] %s...\n' "${UI_STEPS_DONE}" "${UI_STEPS_TOTAL}" "$1"
    else
        printf '%s ▸ %s\n' \
            "$(_ui_c "2" "$(printf '%02d/%02d' \
                "${UI_STEPS_DONE}" "${UI_STEPS_TOTAL}")")" \
            "$(_ui_c "1" "$1")"
    fi
}

# ui_detail LINE -- indented sub-detail under the current step.
ui_detail() {
    if [ "${UI_PLAIN}" = "1" ]; then
        printf '    %s\n' "$1"
    else
        printf '     %s %s\n' "$(_ui_c "2" "│")" "$1"
    fi
}

# ui_mark KIND -- finish the current step. KIND: ok | fail | warn | skip.
ui_mark() {
    local kind="$1"
    local elapsed=$(( SECONDS - UI_STEP_START ))
    if [ "${UI_PLAIN}" = "1" ]; then
        case "${kind}" in
            ok)   printf '[%02d/%02d] %s: done (%s)\n' "${UI_STEPS_DONE}" \
                      "${UI_STEPS_TOTAL}" "${UI_STEP_NAME}" \
                      "$(_ui_fmt_secs "${elapsed}")" ;;
            fail) printf '[%02d/%02d] %s: FAILED\n' "${UI_STEPS_DONE}" \
                      "${UI_STEPS_TOTAL}" "${UI_STEP_NAME}" ;;
            warn) printf '[%02d/%02d] %s: completed with warnings (%s)\n' \
                      "${UI_STEPS_DONE}" "${UI_STEPS_TOTAL}" "${UI_STEP_NAME}" \
                      "$(_ui_fmt_secs "${elapsed}")" ;;
            skip) printf '[%02d/%02d] %s: skipped\n' "${UI_STEPS_DONE}" \
                      "${UI_STEPS_TOTAL}" "${UI_STEP_NAME}" ;;
        esac
        return 0
    fi
    # TTY: rewrite the current step line in place with its mark.
    local mark label=""
    case "${kind}" in
        ok)   mark=$(_ui_c "32" "✓") ;;
        fail) mark=$(_ui_c "31" "✗")
              label=" $(_ui_c "31" "failed")" ;;
        warn) mark=$(_ui_c "33" "!") ;;
        skip) mark=$(_ui_c "2" "○")
              label=" $(_ui_c "2" "(skipped)")" ;;
    esac
    # Move cursor up over the step line, erase, reprint with mark.
    printf '\033[1A\033[2K'
    printf '%s %s %s%s %s\n' \
        "$(_ui_c "2" "$(printf '%02d/%02d' "${UI_STEPS_DONE}" "${UI_STEPS_TOTAL}")")" \
        "${mark}" \
        "$(_ui_c "1" "${UI_STEP_NAME}")" \
        "${label}" \
        "$(_ui_c "2" "$(_ui_fmt_secs "${elapsed}")")"
}

# --- Messages ---------------------------------------------------------------

# ui_msg TEXT -- ordinary progress line (replaces log()).
ui_msg() {
    if [ "${UI_PLAIN}" = "1" ]; then
        echo "[$(date '+%H:%M:%S')] [+] $1"
    else
        printf '  %s\n' "$1"
    fi
}

# ui_info TEXT -- low-priority context (replaces log_info()).
ui_info() {
    if [ "${UI_PLAIN}" = "1" ]; then
        echo "[$(date '+%H:%M:%S')] [i] $1"
    else
        printf '  %s\n' "$(_ui_c "2" "$1")"
    fi
}

# ui_warn REASON [ACTION] -- one line why + one line what to do.
ui_warn() {
    if [ "${UI_PLAIN}" = "1" ]; then
        echo "[$(date '+%H:%M:%S')] [!] WARNING: $1" >&2
        [ -n "${2:-}" ] && echo "[$(date '+%H:%M:%S')] [!]           $2" >&2
        return 0
    fi
    printf '  %s %s\n' "$(_ui_c "33" "⚠")" "$1" >&2
    [ -n "${2:-}" ] && printf '    %s\n' "$(_ui_c "33" "$2")" >&2
    return 0
}

# ui_error REASON [ACTION] -- one line why + one line what to do.
ui_error() {
    if [ "${UI_PLAIN}" = "1" ]; then
        echo "[$(date '+%H:%M:%S')] [!] ERROR: $1" >&2
        [ -n "${2:-}" ] && echo "[$(date '+%H:%M:%S')] [!]         $2" >&2
        return 0
    fi
    printf '  %s %s\n' "$(_ui_c "31" "✗")" "$(_ui_c "31" "$1")" >&2
    [ -n "${2:-}" ] && printf '    %s\n' "$(_ui_c "31" "$2")" >&2
    return 0
}

# --- Status line ------------------------------------------------------------

# ui_status TEXT -- render/update the persistent bottom status line.
# Call once per poll-loop tick; cheap. Plain mode prints a timestamped line
# only when the text changes, so piped logs stay readable.
ui_status() {
    local text="$1"
    if [ "${UI_PLAIN}" = "1" ]; then
        if [ "${text}" != "${UI_STATUS_ACTIVE}" ]; then
            echo "[$(date '+%H:%M:%S')] [.] ${text}"
            UI_STATUS_ACTIVE="${text}"
        fi
        return 0
    fi
    local frames="⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
    local frame="${frames:$(( SECONDS % ${#frames} )):1}"
    local elapsed=$(( SECONDS - UI_STATUS_START ))
    # Save cursor, clear below, draw status, restore cursor.
    printf '\0337\033[J'
    printf '\r %s %s  %s %s' \
        "$(_ui_c "36" "${frame}")" \
        "${text}" \
        "$(_ui_c "2" "$(_ui_fmt_secs "${elapsed}")")" \
        "$(_ui_c "2" "(Ctrl-C safe)")"
    printf '\0338'
}

# ui_status_begin TEXT -- reset the elapsed clock and show the status line.
ui_status_begin() {
    UI_STATUS_START=${SECONDS}
    UI_STATUS_ACTIVE=""
    ui_status "$1"
}

# ui_clear_status -- remove the status line before writing other output.
ui_clear_status() {
    UI_STATUS_ACTIVE=""
    [ "${UI_PLAIN}" = "1" ] && return 0
    # Restore cursor to pre-status position and clear everything below.
    printf '\0338\033[J'
    return 0
}

# --- Closing blocks ---------------------------------------------------------

# ui_summary KEY VALUE -- key/value lines in the final summary.
ui_summary() {
    if [ "${UI_PLAIN}" = "1" ]; then
        printf '%-16s %s\n' "${1}:" "$2"
    else
        printf '  %s %s\n' \
            "$(_ui_c "1" "$(printf '%-15s' "${1}:")")" "$2"
    fi
}

# ui_next COMMAND -- the exact next command the user should run.
ui_next() {
    if [ "${UI_PLAIN}" = "1" ]; then
        echo ""
        echo "Next: $1"
    else
        printf '\n'
        printf '  %s %s\n' "$(_ui_c "1" "Next →")" "$(_ui_c "36" "$1")"
    fi
}

# ui_done MESSAGE -- closing line.
ui_done() {
    if [ "${UI_PLAIN}" = "1" ]; then
        echo "== done: $1 =="
    else
        printf '\n'
        _ui_c "32" "  ✓ ${1}"
        printf '\n'
    fi
}

# --- Demo -------------------------------------------------------------------

# Self-demo of the whole visual language. Force TTY rendering while piping
# with UI_PLAIN_FORCE=0 (useful for screenshots).
ui_demo() {
    UI_HEADER="DGX Spark Lab"
    ui_init "Deploy" "hub+worker"
    ui_begin_steps 4

    ui_step "Checking prerequisites"
    ui_detail "docker 28.x, yq, GB10 GPU detected"
    sleep 0.3
    ui_mark ok

    ui_step "Configuring firewall"
    ui_detail "allowing 192.168.1.0/24 → port 8000"
    sleep 0.3
    ui_mark ok

    ui_step "Waiting for vLLM healthy"
    ui_detail "model: qwen3.6-35b-a3b-nvfp4 (~19 GB)"
    ui_status_begin "vllm: waiting for healthy (pull can take a while)"
    local _tick
    for _tick in 1 2 3 4 5 6; do
        sleep 0.4
        ui_status "vllm: waiting for healthy (pull can take a while)"
    done
    ui_clear_status
    ui_mark ok

    ui_step "Verifying deployment"
    ui_warn "Non-sudo mode: firewall was NOT configured" \
        "vLLM may be reachable from the whole LAN"
    ui_mark warn

    echo ""
    _ui_c "1;36" "── summary"
    printf '\n'
    ui_summary "Hub URL" "http://192.168.1.10:4000"
    ui_summary "Model" "qwen3.6-35b-a3b-nvfp4"
    ui_summary "API key" "sk-...7f3a  (issue-key.sh alice)"
    ui_next "./scripts/issue-key.sh alice"
    ui_done "lab is ready — no babysitting required"
}

case "${1:-}" in
    --demo) ui_demo ;;
esac
