# Shared code signing helpers, sourced by the build, packaging, notarization, and verification scripts.
# Not meant to be executed directly.

# Prints the configured signing identity: the SIGNING_IDENTITY environment variable first, then the last
# uncommented CODE_SIGN_IDENTITY in Config/Signing.xcconfig, else "-" (ad-hoc).
resolve_signing_identity() {
    local root_dir="$1"
    if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
        printf '%s\n' "${SIGNING_IDENTITY}"
        return
    fi

    local config="${root_dir}/Config/Signing.xcconfig"
    local configured=""
    if [[ -f "${config}" ]]; then
        configured="$(grep -E '^[[:space:]]*CODE_SIGN_IDENTITY[[:space:]]*=' "${config}" \
            | tail -n 1 | cut -d'=' -f2- | sed 's#//.*##' | xargs || true)"
    fi
    printf '%s\n' "${configured:--}"
}

is_adhoc_identity() {
    [[ "$1" == "-" ]]
}

is_developer_id_identity() {
    [[ "$1" == "Developer ID Application"* ]]
}

# Prints "<SHA-1>\t<certificate name>" for the single valid keychain identity matching $1: either its full
# SHA-1 hash, or a substring of its name (such as "Developer ID Application").
# Fails when no identity or more than one distinct identity matches.
lookup_signing_identity() {
    local query="$1"
    local matches
    matches="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -v q="${query}" '
            /^[[:space:]]*[0-9]+[)][[:space:]]+[0-9A-Fa-f]+[[:space:]]+"/ {
                line = $0
                sub(/^[[:space:]]*[0-9]+[)][[:space:]]+/, "", line)
                hash = line
                sub(/[[:space:]].*$/, "", hash)
                name = line
                sub(/^[0-9A-Fa-f]+[[:space:]]+"/, "", name)
                sub(/"$/, "", name)
                if (toupper(hash) == toupper(q) || index(name, q) > 0) {
                    print toupper(hash) "\t" name
                }
            }' \
        | sort -u || true)"

    if [[ -z "${matches}" ]]; then
        echo "Error: no valid code signing identity matching '${query}' found in the keychain." >&2
        echo "       Available identities:" >&2
        security find-identity -v -p codesigning >&2 || true
        return 1
    fi

    local count
    count="$(printf '%s\n' "${matches}" | wc -l | xargs)"
    if [[ "${count}" != "1" ]]; then
        echo "Error: '${query}' matches ${count} signing identities; set CODE_SIGN_IDENTITY to the full name or SHA-1 hash:" >&2
        printf '%s\n' "${matches}" | sed 's/^/       /' >&2
        return 1
    fi

    printf '%s\n' "${matches}"
}

# Resolves the configured identity and sets two variables:
#   SIGNING_IDENTITY_NAME  full certificate name, used to classify the identity ("-" for ad-hoc)
#   SIGNING_IDENTITY_REF   value passed to codesign --sign: the certificate's SHA-1 hash ("-" for ad-hoc),
#                          so renewed certificates sharing one name never make codesign ambiguous
resolve_signing_identity_vars() {
    local root_dir="$1"
    local identity match
    identity="$(resolve_signing_identity "${root_dir}")"
    if is_adhoc_identity "${identity}"; then
        SIGNING_IDENTITY_NAME="-"
        SIGNING_IDENTITY_REF="-"
        return
    fi
    match="$(lookup_signing_identity "${identity}")" || return 1
    SIGNING_IDENTITY_REF="${match%%$'\t'*}"
    SIGNING_IDENTITY_NAME="${match#*$'\t'}"
}

# Developer ID signatures need a secure timestamp for notarization; other identities skip the timestamp server.
timestamp_flag_for_identity() {
    if is_developer_id_identity "$1"; then
        printf '%s\n' "--timestamp"
    else
        printf '%s\n' "--timestamp=none"
    fi
}

# Prints the TeamIdentifier of signed code, or "not set" for ad-hoc signatures.
code_team_identifier() {
    codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'
}

# Fails unless the app bundle and helper are both signed by the same Apple Developer team,
# which the helper's XPC code signing requirement depends on.
verify_matching_team_ids() {
    local app_bundle="$1"
    local helper="$2"
    local app_team helper_team
    app_team="$(code_team_identifier "${app_bundle}")"
    helper_team="$(code_team_identifier "${helper}")"

    if [[ -z "${app_team}" || "${app_team}" == "not set" ]]; then
        echo "Error: ${app_bundle} has no Team ID in its signature." >&2
        return 1
    fi
    if [[ "${app_team}" != "${helper_team}" ]]; then
        echo "Error: Team ID mismatch: app '${app_team}', helper '${helper_team:-none}'." >&2
        return 1
    fi
    echo "==> App and helper share Team ID ${app_team}."
}

# Fails when signed code carries com.apple.security.get-task-allow, which notarization rejects.
verify_no_get_task_allow() {
    local path
    for path in "$@"; do
        if codesign -d --entitlements - --xml "${path}" 2>/dev/null | grep -q 'com.apple.security.get-task-allow'; then
            echo "Error: ${path} is signed with com.apple.security.get-task-allow, which notarization rejects." >&2
            return 1
        fi
    done
}
