# Keeps exactly one Warpgate key in authorized_keys: the one whose trailing comment
# is the tag. Inlined by Terraform as a shell function.
authorized_keys() {
    set -eu

    action=$1
    tag=$2
    keys=$HOME/.ssh/authorized_keys

    if [ "$action" = add ]; then
        shift 2
        umask 077
        mkdir -p "$HOME/.ssh"
        touch "$keys"
    elif [ ! -f "$keys" ]; then
        return 0
    fi

    tmp=$(mktemp "$HOME/.ssh/authorized_keys.XXXXXX")
    if ! awk -v tag="$tag" '$NF != tag' "$keys" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if [ "$action" = add ]; then
        if ! printf '%s\n' "$*" >> "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
    fi
    if ! mv -f "$tmp" "$keys"; then
        rm -f "$tmp"
        return 1
    fi
}
