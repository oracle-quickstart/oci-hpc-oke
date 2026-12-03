#!/usr/bin/env bash
set -euo pipefail
umask 077
stage=$1
ssh_access=$2

# Wait for package setup. The OKE module also runs a dnf command on Ubuntu.
cloud-init status --wait || true
if ! dpkg -s caddy python3-yaml >/dev/null 2>&1; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates curl gnupg
    repo=https://dl.cloudsmith.io/public/caddy/stable
    keyring=/usr/share/keyrings/caddy-stable-archive-keyring.gpg
    sources=/etc/apt/sources.list.d/caddy-stable.list
    curl -fsSL --retry 3 "$repo/gpg.key" | gpg --batch --yes --dearmor -o "$keyring"
    curl -fsSL --retry 3 "$repo/debian.deb.txt" -o "$sources"
    chmod 644 "$keyring" "$sources"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq caddy python3-yaml
fi

version=v0.31.1
case $(uname -m) in
    x86_64) asset=x86_64; digest=ac0782021124588a96e817b77539b56df23630bf81ee20ebae4e99152a0f4032 ;;
    aarch64) asset=arm64; digest=de527d54091a9e6795c01bdf8101a37f5c0b6474d9de24742eb2ae2f54a30938 ;;
    *) echo 'Unsupported Warpgate architecture' >&2; exit 1 ;;
esac
binary=/usr/local/bin/warpgate
if [ -x "$binary" ]; then
    printf '%s  %s\n' "$digest" "$binary" | sha256sum --check --status || {
        echo 'Existing Warpgate binary differs from the pinned release' >&2
        exit 1
    }
else
    download=$(mktemp)
    trap 'rm -f -- "$download"' EXIT
    curl -fsSL --retry 3 "https://github.com/warp-tech/warpgate/releases/download/$version/warpgate-$version-$asset-linux" -o "$download"
    printf '%s  %s\n' "$digest" "$download" | sha256sum --check
    install -m 755 "$download" "$binary"
fi

id warpgate >/dev/null 2>&1 || useradd --system --user-group --home-dir /var/lib/warpgate --shell /usr/sbin/nologin warpgate
install -d -o warpgate -g warpgate -m 700 /var/lib/warpgate
if [ ! -f /etc/warpgate.yaml ]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc -days 7300 \
        -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 \
        -keyout /var/lib/warpgate/upstream.key -out /var/lib/warpgate/upstream.crt
    WARPGATE_ADMIN_PASSWORD=$(openssl rand -hex 32) "$binary" unattended-setup \
        --data-path /var/lib/warpgate --http-port 8888 --listen-address 127.0.0.1 \
        --tls-certificate /var/lib/warpgate/upstream.crt --tls-key /var/lib/warpgate/upstream.key \
        --host-key-verification auto-reject --record-sessions
    chown -R warpgate:warpgate /var/lib/warpgate
fi

admin_token=/etc/warpgate-admin-token
if [ ! -s "$admin_token" ]; then
    printf 'WARPGATE_ADMIN_TOKEN=%s\n' "$(openssl rand -hex 32)" > "$admin_token"
fi
chmod 600 "$admin_token"

cat > /etc/systemd/system/warpgate.service <<'UNIT'
[Unit]
Description=Warpgate access gateway
After=network-online.target
Wants=network-online.target

[Service]
User=warpgate
Group=warpgate
EnvironmentFile=/etc/warpgate-admin-token
ExecStart=/usr/local/bin/warpgate --skip-securing-files run --enable-admin-token
Restart=on-failure
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/warpgate
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/warpgate.service
systemctl daemon-reload
python3 "$stage/configure.py" "$stage/inputs.json"

# OCI Ubuntu images reject unsolicited input after the explicitly allowed ports.
if ! iptables -C INPUT -p tcp -m multiport --dports 80,443 -j ACCEPT; then
    iptables -I INPUT -p tcp -m multiport --dports 80,443 -j ACCEPT
fi
if [ "$ssh_access" = true ]; then
    if ! iptables -C INPUT -p tcp --dport 2222 -j ACCEPT; then
        iptables -I INPUT -p tcp --dport 2222 -j ACCEPT
    fi
elif iptables -C INPUT -p tcp --dport 2222 -j ACCEPT; then
    iptables -D INPUT -p tcp --dport 2222 -j ACCEPT
fi
if [ -f /etc/iptables/rules.v4 ]; then
    iptables-save > /etc/iptables/rules.v4
fi
caddy validate --config /etc/caddy/Caddyfile
systemctl enable --now caddy
systemctl reload caddy
