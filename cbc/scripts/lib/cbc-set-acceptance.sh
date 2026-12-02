#!/usr/bin/env bash

# Loaded by cbc-ledger.sh. This module uses the ledger's canonical claim bindings
# and the same OpenSSH verification as individual acceptance.

cbc_set_hash() (
    set -o pipefail
    if command -v sha256sum >/dev/null; then
        sha256sum
    else
        shasum -a 256
    fi | cut -d ' ' -f 1
)

cbc_set_path() {
    local path="$1" part prefix=/
    local -a parts
    [[ -n "$path" && "$path" != /* && "$path" != */ && "$path" != *//* &&
       "$path" != *[[:cntrl:]]* ]] || return 4
    IFS=/ read -r -a parts <<<"$path"
    for part in "${parts[@]}"; do
        case "$part" in .|..|.[gG][iI][tT]) return 4 ;; esac
        prefix="$prefix$part"
        [[ ! -L ".$prefix" ]] || return 4
        prefix="$prefix/"
    done
}

cbc_set_tagged_paths() (
    set -o pipefail
    local path _attribute value
    git ls-files -z --cached --others --exclude-standard |
        git check-attr -z --stdin cbc-acceptance-set |
        while IFS= read -r -d '' path && IFS= read -r -d '' _attribute && IFS= read -r -d '' value; do
            if [[ "$value" == "$1" ]]; then
                [[ "$path" != *[[:cntrl:]]* ]] || return 4
                printf '%s\n' "$path"
            fi
        done | jq -Rnc '[inputs] | unique'
)

cbc_set_declaration() (
    set -o pipefail
    local inventory="$1" root declaration tagged
    root=$(git rev-parse --show-toplevel) && cd "$root" || return 4
    cbc_set_path "$inventory" && [[ -f "$inventory" ]] || return 4
    declaration=$(cbc_acceptance_tool read-json "$inventory" | jq -ceS '
        if type == "object" and keys == ["artifacts", "schema"] and
           .schema == "cbc-acceptance-inventory/v1" and
           (.artifacts | type == "object" and length > 0) and
           all(.artifacts | to_entries[];
               (.key | length > 0 and (test("[[:cntrl:]]") | not)) and
               (.value | type == "array" and length > 0 and length == (unique | length)
                and all(.[]; type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"))))
        then .artifacts |= map_values(sort) else error("invalid acceptance inventory") end
    ') || return 4
    tagged=$(cbc_set_tagged_paths "$inventory") || return 4
    jq -e --argjson tagged "$tagged" '(.artifacts | keys) == $tagged' <<<"$declaration" >/dev/null || return 4
    printf '%s\n' "$declaration"
)

# Rebuild the complete signed binding from repository policy and current evidence.
cbc_set_binding() (
    set -o pipefail
    local inventory="$1" declaration="${2:-}" root path policy ledger bindings ids hash manifest
    root=$(git rev-parse --show-toplevel) && cd "$root" || return 4
    if [[ -z "$declaration" ]]; then
        declaration=$(cbc_set_declaration "$inventory") || return 4
    fi
    manifest=$(
        while IFS= read -r path; do
            cbc_set_path "$path" && [[ -f "$path" ]] || exit 4
            policy=$(git check-attr cbc cbc-acceptance -- "$path") || exit 4
            [[ "$policy" == "$path: cbc: mandatory"$'\n'"$path: cbc-acceptance: required" ]] || exit 4
            ledger=$(cbc_ledger_path "$path") || exit 4
            ids=$(jq -c --arg path "$path" '.artifacts[$path]' <<<"$declaration") || exit 4
            bindings=$(cbc_acceptance_tool named-bindings "$path" "$ledger" "$ids") || exit 4
            jq -ce --argjson ids "$ids" '
                if map(.claim_id) == $ids and
                   (map(.source_sha256) | unique | length) == 1 and
                   (map(.claim_set_sha256) | unique | length) == 1 then
                    {artifact: .[0].artifact, source_sha256: .[0].source_sha256,
                     claim_ids: $ids, claim_inventory_sha256: .[0].claim_set_sha256,
                     records: map({claim_id, evidence_sha256})}
                else error("acceptance selections differ from ledger") end
            ' <<<"$bindings" || exit 4
        done < <(jq -r '.artifacts | keys[]' <<<"$declaration") | jq -cs .
    ) || return 4
    hash=$(printf '%s' "$declaration" | cbc_set_hash) || return 4
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 4
    jq -cnS --arg inventory "$inventory" --arg hash "$hash" --argjson manifest "$manifest" '
        {schema: "cbc-acceptance-set/v1", inventory: $inventory,
         inventory_sha256: $hash, manifest: $manifest}
    '
)

cbc_set_verify_envelope() {
    local binding="$1" envelope="$2"
    jq -e --argjson binding "$binding" '
        type == "object" and keys == ["approval", "signature"] and
        (.signature | type == "string") and
        ((.approval | fromjson | del(.accepted_by, .approved_at, .approval_ref)) == $binding)
    ' <<<"$envelope" >/dev/null &&
        cbc_acceptance_tool verify-signature - <<<"$envelope"
}

cbc_set_has_approval() (
    local inventory="$1" binding="$2" root hash file envelope directory checksum
    root=$(git rev-parse --show-toplevel) && cd "$root" || return 4
    hash=$(printf '%s' "$binding" | cbc_set_hash) || return 4
    directory="$inventory.approvals"
    cbc_set_path "$directory" || return 4
    for file in "$directory/$hash"-*.acceptance.json; do
        [[ -f "$file" && ! -L "$file" ]] || continue
        checksum=$(cbc_set_hash <"$file") || continue
        [[ "$file" == "$directory/$hash-$checksum.acceptance.json" ]] || continue
        envelope=$(cat -- "$file") || continue
        if cbc_set_verify_envelope "$binding" "$envelope" 2>/dev/null; then
            return 0
        fi
    done
    return 4
)

cbc_set_decision() {
    local inventory="$1" declaration binding accepted=false
    declaration=$(cbc_set_declaration "$inventory") || return 4
    if binding=$(cbc_set_binding "$inventory" "$declaration") &&
        cbc_set_has_approval "$inventory" "$binding"; then
        accepted=true
    fi
    jq -c --argjson accepted "$accepted" '{artifacts, accepted: $accepted}' <<<"$declaration"
}

cbc_set_payload() {
    [[ $# -eq 1 ]] || return 3
    local binding
    binding=$(cbc_set_binding "$1") || { echo "cbc: cannot bind acceptance inventory $1" >&2; return 4; }
    jq '. + {accepted_by: "", approved_at: "", approval_ref: ""}' <<<"$binding"
}

cbc_set_accept() (
    set -o pipefail
    local inventory="${1:-}" approval="" signature="" root binding envelope hash envelope_hash directory target tmp
    [[ -n "$inventory" ]] || return 3
    shift
    while [[ $# -gt 0 ]]; do
        [[ $# -ge 2 && -n "$2" ]] || return 3
        case "$1" in
            --approval) [[ -z "$approval" ]] || return 3; approval="$2" ;;
            --signature) [[ -z "$signature" ]] || return 3; signature="$2" ;;
            *) return 3 ;;
        esac
        shift 2
    done
    [[ -n "$approval" && -n "$signature" ]] || return 3
    envelope=$(jq -cn --rawfile approval "$approval" --rawfile signature "$signature" '{approval: $approval, signature: $signature}') || return 4
    root=$(git rev-parse --show-toplevel) && cd "$root" || return 4
    binding=$(cbc_set_binding "$inventory") || return 4
    cbc_set_verify_envelope "$binding" "$envelope" || { echo "cbc: set approval does not match current evidence or signer trust" >&2; return 4; }

    hash=$(printf '%s' "$binding" | cbc_set_hash) || return 4
    envelope_hash=$(printf '%s\n' "$envelope" | cbc_set_hash) || return 4
    directory="$inventory.approvals"
    target="$directory/$hash-$envelope_hash.acceptance.json"
    cbc_set_path "$target" && mkdir -p "$directory" || return 4
    if [[ -e "$target" ]]; then
        [[ -f "$target" ]] && cmp -s "$target" <(printf '%s\n' "$envelope") || return 4
        return 0
    fi
    tmp=$(mktemp "$directory/.acceptance.XXXXXX") || return 4
    trap 'rm -f -- "$tmp"' EXIT
    printf '%s\n' "$envelope" >"$tmp" || return 4
    if ! ln -- "$tmp" "$target"; then
        [[ -f "$target" ]] && cmp -s "$target" "$tmp" || return 4
    fi
    printf 'cbc: set approval stored in %s\n' "$target"
)

# The gate caller keeps the decisions and the selected result in local variables.
_cbc_set_gate_acceptance() {
    local inventory="$1" artifact="$2" output="$3" decision acceptance
    decision=$(printf '%s' "$cbc_set_decisions" | jq -c --arg inventory "$inventory" '.[$inventory]') || return 3
    if [[ "$decision" == null ]]; then
        decision=$(cbc_set_decision "$inventory" 2>/dev/null) || decision=false
        cbc_set_decisions=$(printf '%s' "$cbc_set_decisions" |
            jq -c --arg inventory "$inventory" --argjson decision "$decision" '.[$inventory] = $decision') || return 3
    fi
    [[ "$decision" != false ]] || return 4
    acceptance=$(printf '%s' "$decision" | jq -ce --arg path "$artifact" '
        .accepted as $accepted | .artifacts[$path] |
        map({key: ., value: $accepted}) | from_entries
    ') || return 4
    printf -v "$output" '%s' "$acceptance"
}
