"""Reconcile the bastion's SSO and private operator target."""
import http.client
import json
import shutil
import socket
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

import yaml

inputs_file = Path(sys.argv[1])
inputs = json.loads(inputs_file.read_text())
inputs_file.unlink()
client_secret = inputs_file.with_name("client-secret")
inputs["client_secret"] = client_secret.read_text()
client_secret.unlink()
host = inputs["host"]
operator_ip = inputs["operator_ip"]
operator_user = inputs["operator_user"]
data_path = Path("/var/lib/warpgate")
api = "/@warpgate/api"
admin_api = "/@warpgate/admin/api"

host_key = inputs_file.with_name("operator-host-key")
pin_state = Path("/root/warpgate-operator-pin.json")
prior_pin = json.loads(pin_state.read_text()) if pin_state.exists() else None
if prior_pin and prior_pin["instance_id"] == inputs["operator_id"]:
    pinned = prior_pin["key"]
    if pinned["host"] != operator_ip:
        raise RuntimeError("The SSH address changed on the same operator instance")
    host_key.write_text(f"{operator_ip} {pinned['key_type']} {pinned['key_base64']}\n")
else:
    host_key.unlink(missing_ok=True)

operator_key = inputs_file.with_name("operator.key")
operator_key.write_text(inputs["operator_key"])
try:
    key_label = "oke-operator-" + subprocess.check_output(
        ["ssh-keygen", "-lf", str(operator_key)], text=True,
    ).split()[1]
    subprocess.run(
        ["ssh", "-F", "/dev/null", "-i", str(operator_key), "-o", "IdentitiesOnly=yes",
         "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new",
         "-o", "HostKeyAlgorithms=ssh-ed25519", "-o", "HashKnownHosts=no", "-o", "GlobalKnownHostsFile=/dev/null",
         "-o", f"UserKnownHostsFile={host_key}",
         f"{operator_user}@{operator_ip}", "true"],
        check=True,
    )
finally:
    operator_key.unlink()
_, key_type, key_base64, *_ = host_key.read_text().split()
known = {"host": operator_ip, "port": 22, "key_type": key_type, "key_base64": key_base64}
pending_pin = pin_state.with_suffix(".next")
pending_pin.write_text(json.dumps({"instance_id": inputs["operator_id"], "key": known}))
pending_pin.replace(pin_state)

# IDCS serves discovery at the domain even if it advertises a different issuer.
discovery = inputs["domain"].rstrip("/") + "/.well-known/openid-configuration"
with urllib.request.urlopen(discovery, timeout=30) as response:
    metadata = json.load(response)
with urllib.request.urlopen(metadata["jwks_uri"], timeout=30) as response:
    if not json.load(response)["keys"]:
        raise RuntimeError("The selected identity domain did not publish signing keys")
issuer = metadata["issuer"]
config_path = Path("/etc/warpgate.yaml")
config = yaml.safe_load(config_path.read_text())
config["external_host"] = host
config["http"].update(external_port=443, trust_x_forwarded_headers=True)
config["ssh"].update(enable=inputs["enable_ssh"], listen="0.0.0.0:2222", external_port=2222)
config.setdefault("log", {})["retention"] = "6months"
operator_role = "oke-operator"
config["sso_providers"] = [{
    "name": "oci-default",
    "label": "Oracle Cloud",
    "auto_create_users": True,
    "default_credential_policy": {"http": ["sso"], "ssh": ["web"]},
    "provider": {
        "type": "custom",
        "client_id": inputs["client_id"],
        "client_secret": inputs["client_secret"],
        "issuer_url": issuer,
        "discovery_url": discovery,
        "scopes": ["email", "profile", "get_groups"],  # Warpgate includes openid.
        "roles_claim": "groups",
        "role_mappings": dict.fromkeys(inputs["operator_groups"], operator_role),
        "admin_roles_claim": "groups",
        "admin_role_mappings": dict.fromkeys(inputs["admin_groups"], "warpgate:admin"),
        "additional_trusted_audiences": [issuer],  # Verified as IDCS's extra web-token audience.
        "trust_unknown_audiences": False,
    },
}]
next_config = config_path.with_suffix(".next")
next_config.write_text(yaml.safe_dump(config, sort_keys=False))
shutil.chown(next_config, user="root", group="warpgate")
next_config.chmod(0o640)
subprocess.run(
    ["runuser", "-u", "warpgate", "--", "/usr/local/bin/warpgate", "--skip-securing-files",
     "--config", str(next_config), "check"],
    check=True,
)
next_config.replace(config_path)
subprocess.run(["systemctl", "enable", "warpgate"], check=True)
subprocess.run(["systemctl", "restart", "warpgate"], check=True)

cert = data_path / "tls.certificate.pem"
context = ssl.create_default_context(cafile=str(cert))

# Dial only loopback and verify the upstream certificate against its IP SAN.
class LoopbackConnection(http.client.HTTPSConnection):
    def connect(self):
        sock = socket.create_connection(("127.0.0.1", 8888), self.timeout)
        self.sock = self._context.wrap_socket(sock, server_hostname="127.0.0.1")


class LoopbackHandler(urllib.request.HTTPSHandler):
    def https_open(self, request):
        return self.do_open(LoopbackConnection, request, context=context)


opener = urllib.request.build_opener(
    urllib.request.ProxyHandler({}), LoopbackHandler(),
)
admin_token = Path("/etc/warpgate-admin-token").read_text().strip().split("=", 1)[1]


def request(path, data=None, method=None):
    req = urllib.request.Request(
        f"https://{host}{path}",
        data=None if data is None else json.dumps(data).encode(),
        headers={"Content-Type": "application/json", "Host": host, "Origin": f"https://{host}",
                 "X-Warpgate-Token": admin_token},
        method=method,
    )
    try:
        with opener.open(req, timeout=15) as response:
            body = response.read()
            return json.loads(body) if body else None
    except urllib.error.HTTPError as error:
        raise RuntimeError(f"Warpgate API {req.get_method()} {path}: HTTP {error.code}") from None


for attempt in range(30):
    try:
        request(api + "/info")
        break
    except urllib.error.URLError:
        if attempt == 29:
            raise
        time.sleep(1)


def ensure(collection, field, body):
    path = admin_api + collection
    existing = next((item for item in request(path) if item[field] == body[field]), None)
    if not existing:
        return request(path, body)
    return existing


try:
    roles = request(admin_api + "/roles")
    for existing in roles:
        if existing["name"] in {"oke-view", operator_role} and existing["is_default"]:
            request(f"{admin_api}/role/{existing['id']}", {
                "name": existing["name"], "description": existing["description"], "is_default": False,
            }, "PUT")
    role = ensure("/roles", "name", {"name": operator_role, "is_default": False})
    group = ensure("/target-groups", "name", {"name": "OKE"})
    # The imported key is dedicated to this operator target.
    key = ensure("/ssh/own-keys", "label", {
        "label": key_label, "secret_key": inputs["operator_key"], "is_default": False,
    })
    pins_path = admin_api + "/ssh/known-hosts"
    current_pin = False
    for item in request(pins_path):
        if all(item.get(k) == v for k, v in known.items()):
            current_pin = True
        elif (
            item["host"] == operator_ip and item["port"] == 22 and item["key_type"] == key_type
            or prior_pin and all(item.get(k) == v for k, v in prior_pin["key"].items())
        ):
            request(f"{pins_path}/{item['id']}", method="DELETE")
    if not current_pin:
        request(pins_path, known)
    targets = request(admin_api + "/targets")
    legacy_targets = [item for item in targets
                      if item["group_id"] == group["id"] and item["name"].endswith("@operator")]
    target = next((item for item in targets if item["group_id"] == group["id"] and item["name"] == "operator"),
                  next(iter(legacy_targets), None))
    target_config = {
        "name": "operator", "group_id": group["id"],
        "description": "Private OKE operator shell with access to the operator instance principal",
        "ticket_requests_disabled": True, "ticket_require_approval": True, "require_approval": False,
        "options": {"kind": "Ssh", "host": operator_ip, "port": 22, "username": operator_user,
                    "allow_insecure_algos": False, "auth": {"kind": "PublicKey", "key_id": key["id"]}},
    }
    if target:
        target = request(f"{admin_api}/targets/{target['id']}", target_config, "PUT")
    else:
        target = request(admin_api + "/targets", target_config)
    route = f"{admin_api}/targets/{target['id']}/roles"
    assigned = {item["id"] for item in request(route)}
    for role_id in assigned - {role["id"]}:
        request(f"{route}/{role_id}", method="DELETE")
    if role["id"] not in assigned:
        request(f"{route}/{role['id']}", {}, "POST")
    received = request(admin_api + "/ssh/check-host-key", {"target_id": target["id"]})
    if (received["remote_key_type"], received["remote_key_base64"]) != (known["key_type"], known["key_base64"]):
        raise RuntimeError("Warpgate received a different operator host key")
    for legacy in legacy_targets:
        if legacy["id"] != target["id"]:
            request(f"{admin_api}/targets/{legacy['id']}", method="DELETE")
    shutil.copyfile(host_key, "/root/warpgate-operator-known-hosts")
    request(api + "/dismiss-tutorial", {}, "POST")
finally:
    configuration_failed = sys.exc_info()[0] is not None
    try:
        try:
            request(admin_api + "/parameters", {"password_login_mode": "Disabled"}, "PUT")
        finally:
            Path("/root/warpgate-admin-password").unlink(missing_ok=True)
    except Exception as error:
        if not configuration_failed:
            raise
        print(f"Warpgate cleanup failed: {error}", file=sys.stderr)

shutil.copyfile(cert, "/etc/caddy/warpgate-upstream.pem")
Path("/etc/caddy/warpgate-upstream.pem").chmod(0o644)
caddyfile = Path("/etc/caddy/Caddyfile")
acme_directory = (
    "https://acme-v02.api.letsencrypt.org/directory"
    if inputs["lets_encrypt_prod"]
    else "https://acme-staging-v02.api.letsencrypt.org/directory"
)
caddyfile.write_text(f"""{host} {{
    tls {{
        issuer acme {{
            dir {acme_directory}
        }}
    }}
    reverse_proxy https://127.0.0.1:8888 {{
        header_up Host {{host}}
        transport http {{
            tls_server_name 127.0.0.1
            tls_trust_pool file /etc/caddy/warpgate-upstream.pem
        }}
    }}
}}
""")
caddyfile.chmod(0o644)
print("Warpgate operator target configured and SSH host key verified")
