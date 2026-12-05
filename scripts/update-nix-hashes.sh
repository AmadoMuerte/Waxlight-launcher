#!/usr/bin/env bash

set -euo pipefail

script_directory="$(
    cd "$(dirname "${BASH_SOURCE[0]}")"
    pwd
)"

repository_root="$(
    cd "$script_directory/.."
    pwd
)"

nix_file="$repository_root/nix/waxlight.nix"

if ! command -v nix >/dev/null 2>&1; then
    echo "error: nix is required but not installed or not in PATH" >&2
    exit 1
fi

if [[ ! -f "$nix_file" ]]; then
    echo "error: nix derivation not found: $nix_file" >&2
    exit 1
fi

# build_derivation runs nix build and is only called under `if`, so a failed
# build does not trip `set -e`; the output is captured for hash extraction.
# The explicit experimental features make the flake invocation independent of
# the user's nix configuration (nix-command/flakes).
build_derivation() {
    (cd "$repository_root" && nix build . --no-link --extra-experimental-features 'nix-command flakes' 2>&1)
}

# The derivation has two fixed-output dependencies whose hashes are pinned in
# nix/waxlight.nix: the Go module cache (vendorHash, derivation name ends in
# -go-modules) and the frontend bun dependency cache (outputHash, derivation
# name contains bun-deps). A stale hash fails with a mismatch block:
#   error: hash mismatch in fixed-output derivation '/nix/store/...-<name>.drv':
#     specified: sha256-XXXXXXXXX=
#          got: sha256-XXXXXXXXX=
# extract_mismatches prints "<attribute> <hash>" lines so each stale hash is
# written to its own attribute; without the derivation name the bun hash could
# be mistaken for the vendor hash.
extract_mismatches() {
    printf '%s\n' "$1" |
        awk '
            /error: hash mismatch in fixed-output derivation/ {
                line = $0
                sub(/^.*derivation '"'"'\/nix\/store\//, "", line)
                sub(/\.drv'"'"'.*$/, "", line)
                sub(/^[0-9a-z]{32}-/, "", line)
                if (line ~ /bun-deps/) {
                    attribute = "outputHash"
                } else if (line ~ /-go-modules$/) {
                    attribute = "vendorHash"
                } else {
                    attribute = "unknown:" line
                }
                next
            }
            attribute != "" && /got:[[:space:]]+sha256-/ {
                line = $0
                sub(/^.*got:[[:space:]]*/, "", line)
                sub(/[[:space:]]*$/, "", line)
                print attribute " " line
                attribute = ""
            }
        '
}

# Keep the original file so a failed or interrupted post-update build can
# restore it instead of leaving nix/waxlight.nix modified with an unverified
# hash. The restore is idempotent: it runs on every exit and signal, but only
# acts while the backup exists, i.e. before the update has been verified.
backup_file=""

restore_original() {
    if [[ -n "$backup_file" && -f "$backup_file" ]]; then
        cp "$backup_file" "$nix_file"
        rm -f "$backup_file"
    fi
}
trap restore_original EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

modified=0

# One nix build reports only the fixed-output derivations it attempted in that
# run, so repeat: update every reported hash, rebuild, and continue until the
# build passes or stops reporting mismatches.
for round in 1 2 3 4; do
    if build_output="$(build_derivation)"; then
        if [[ "$modified" -eq 0 ]]; then
            echo "Nix fixed-output hashes are already correct"
        else
            rm -f "$backup_file"
            echo "Nix fixed-output hashes updated successfully"
        fi
        exit 0
    fi

    mismatches="$(extract_mismatches "$build_output")"

    if [[ -z "$mismatches" ]]; then
        echo "error: nix build failed but no hash mismatch ('got: sha256-...') was found in the output:" >&2
        printf '%s\n' "$build_output" >&2
        exit 1
    fi

    if [[ "$modified" -eq 0 ]]; then
        backup_file="$(mktemp)"
        cp "$nix_file" "$backup_file"
    fi

    # A mismatch whose hash was already written would loop forever, so refuse
    # to apply the same attribute twice.
    updated_attributes=" "

    while IFS=' ' read -r attribute new_hash; do
        [[ -n "$attribute" ]] || continue

        if [[ "$attribute" == unknown:* ]]; then
            echo "error: hash mismatch for an unrecognized fixed-output derivation '${attribute#unknown:}';" >&2
            echo "error: extend extract_mismatches in $0 to map it to an attribute of $nix_file" >&2
            exit 1
        fi

        if [[ "$updated_attributes" == *" $attribute "* ]]; then
            echo "error: $attribute mismatch persists after updating it; the new hash does not help:" >&2
            printf '%s\n' "$build_output" >&2
            exit 1
        fi

        if ! grep -q "$attribute = \"sha256-" "$nix_file"; then
            echo "error: no $attribute to update in $nix_file" >&2
            exit 1
        fi

        echo "updating $attribute to $new_hash in $nix_file"
        sed -i "s|$attribute = \"sha256-[A-Za-z0-9+/=]*\"|$attribute = \"$new_hash\"|" "$nix_file"
        modified=1
        updated_attributes+="$attribute "
    done <<<"$mismatches"
done

echo "error: nix build still reports hash mismatches after 4 update rounds:" >&2
printf '%s\n' "$build_output" >&2
exit 1
