#!/usr/bin/env bash
#
# cbc-ledger.sh - read/write the CbC evidence ledger.
#
# One auditable record per artifact under docs/cbc-evidence/ (override with
# CBC_EVIDENCE_DIR): Markdown summary + an embedded machine-readable JSON block.
# Part of the /cbc skill (EPIC-025). See docs/designs/cbc-skill.md.

[[ -n "${_CBC_LEDGER_SH_LOADED:-}" ]] && return 0
_CBC_LEDGER_SH_LOADED=1
_CBC_LEDGER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=cbc-set-acceptance.sh
source "$_CBC_LEDGER_DIR/cbc-set-acceptance.sh"

cbc_acceptance_tool() {
    python3 "$_CBC_LEDGER_DIR/cbc-acceptance.py" "$@"
}

cbc_ledger_dir() {
    python3 "$_CBC_LEDGER_DIR/cbc-attributes.py" evidence-dir "${1:-}"
}

# Derive the stable slug from the normalized repository-relative artifact path.
cbc_ledger_slug() {
    python3 "$_CBC_LEDGER_DIR/cbc-attributes.py" evidence-slug "$1"
}

cbc_ledger_path() {
    python3 "$_CBC_LEDGER_DIR/cbc-attributes.py" evidence-path "$1"
}

# Write a record.
# Args: artifact commit claim adapter status evidence_json [waiver_json]
# Echoes the record path.
cbc_ledger_write() {
    local artifact="$1" commit="$2" claim="$3" adapter="$4" status="$5"
    local evidence="$6" waiver="${7:-null}"
    local dir id path ts record
    path="$(cbc_ledger_path "$artifact")" || return 3
    dir="$(dirname "$path")"; mkdir -p "$dir" || return 3
    id="$(cbc_ledger_slug "$artifact")" || return 3
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    record=$(jq -n \
        --arg path "$artifact" --arg commit "$commit" --arg id "$id" \
        --arg claim "$claim" --arg adapter "$adapter" --arg status "$status" \
        --arg ts "$ts" --argjson evidence "$evidence" --argjson waiver "$waiver" \
        '{artifact: {path: $path, commit: $commit, id: $id}, claim: $claim,
          adapter: $adapter, status: $status, evidence: $evidence,
          waiver: $waiver, verified_at: $ts}')

    [[ -n "$record" ]] || return 3
    printf '%s\n' "$record" | cbc_acceptance_tool record "$artifact" "$path" "${8:-}" "${9:-}" "${10:-}"
}

# Record an explicit waiver against an artifact (used by `cbc waive`, TODO-025-004).
# Args: artifact reason by
cbc_ledger_waive() {
    local artifact="$1" reason="$2" by="${3:-unknown}" claim_id="${4:-}" claim_file="${5:-}"
    local commit waiver
    commit="$(git rev-parse --short HEAD 2>/dev/null || echo uncommitted)"
    waiver=$(jq -n --arg reason "$reason" --arg by "$by" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{reason: $reason, by: $by, at: $at}')
    cbc_ledger_write "$artifact" "$commit" "" "waiver" "waived" \
        '{"kind":"waiver","ref":null,"counterexample":null,"detail":"explicit waiver"}' "$waiver" "$claim_file" "" "$claim_id"
}

# Set the caller's report and share its in-memory set decisions for this run.
_cbc_gate_report() {
    local artifact="$1" ledger="${2:-}" policy="" mandatory="" inventory="" attr value path fallback
    local cbc_set_acceptance_result=""
    while IFS= read -r -d '' path && IFS= read -r -d '' attr && IFS= read -r -d '' value; do
        case "$attr" in
            cbc) mandatory="$value" ;;
            cbc-acceptance) policy="$value" ;;
            cbc-acceptance-set) inventory="$value" ;;
        esac
    done < <(git check-attr -z cbc cbc-acceptance cbc-acceptance-set -- "$artifact" 2>/dev/null)
    if [[ "$policy" != unspecified && ( "$policy" != required || "$mandatory" != mandatory ) ]] ||
       [[ "$inventory" != unspecified && ( -z "$inventory" || "$inventory" == set ||
           "$inventory" == unset || "$policy" != required ) ]]; then
        fallback=policy_error
    elif [[ "$mandatory" != mandatory ]]; then
        fallback=not_required
    elif [[ -z "$ledger" ]] && ! ledger=$(cbc_ledger_path "$artifact"); then
        fallback=policy_error
    else
        if [[ "$inventory" != unspecified ]]; then
            cbc_set_acceptance_result=false
            if path=$(cbc_acceptance_tool artifact-path "$artifact" 2>/dev/null); then
                _cbc_set_gate_acceptance "$inventory" "$path" cbc_set_acceptance_result 2>/dev/null ||
                    cbc_set_acceptance_result=false
            fi
        fi
        if cbc_gate_row=$(cbc_acceptance_tool report "$artifact" "$ledger" "$policy" "$cbc_set_acceptance_result"); then
            return 0
        fi
        fallback=invalid_record
    fi
    cbc_gate_row=$(jq -cn --arg path "$artifact" --arg status "$fallback" '{path:$path,status:$status}')
}

cbc_gate_report() {
    local cbc_gate_row cbc_set_decisions='{}'
    _cbc_gate_report "$1" || return 3
    printf '%s\n' "$cbc_gate_row"
}

cbc_gate_status() {
    local result
    result=$(cbc_gate_report "$1") || { echo policy_error; return 0; }
    printf '%s' "$result" | jq -r '.status'
}

cbc_ledger_status() {
    local path; path="$(cbc_ledger_path "$1")" || return 3
    cbc_acceptance_tool status "$1" "$path"
}
