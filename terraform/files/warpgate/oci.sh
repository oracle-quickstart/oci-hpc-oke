#!/usr/bin/env bash
# Defines oci_domain(): the oci CLI pointed at the identity domain with the stack
# credentials. The local-exec commands inline this file, so it must stay a function.

oci_domain() {
    local args=(--endpoint "$DOMAIN_ENDPOINT")
    if [[ -n ${DOMAIN_OCI_PROFILE:-} ]]; then
        args+=(--profile "$DOMAIN_OCI_PROFILE")
    fi
    if [[ -n ${DOMAIN_OCI_AUTH:-} ]]; then
        args+=(--auth "$DOMAIN_OCI_AUTH")
    fi
    oci "${args[@]}" "$@"
}
