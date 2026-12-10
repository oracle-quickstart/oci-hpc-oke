#!/usr/bin/env bash
set -euo pipefail

# oci_domain() comes from oci.sh, which warpgate.tf inlines above this file.

public_signing_keys() {
    oci_domain identity-domains setting get --setting-id Settings \
        --attributes signingCertPublicAccess --query 'data."signing-cert-public-access"' --output json
}

current=$(public_signing_keys)
case "$current" in
    true) exit 0 ;;
    false) ;;
    *) echo 'Could not determine whether identity domain signing keys are public.' >&2; exit 1 ;;
esac

oci_domain identity-domains setting patch --setting-id Settings \
    --schemas '["urn:ietf:params:scim:api:messages:2.0:PatchOp"]' \
    --operations '[{"op":"replace","value":{"signingCertPublicAccess":true}}]' \
    >/dev/null || echo 'Update reported an error. Rechecking identity domain signing key access.' >&2

if [[ $(public_signing_keys) != true ]]; then
    echo 'identity domain signing keys are still disabled or could not be verified.' >&2
    exit 1
fi
