# Copyright (c) 2026 Oracle Corporation and/or its affiliates.
# Licensed under the Universal Permissive License v 1.0 as shown at https://oss.oracle.com/licenses/upl

locals {
  warpgate_host                = var.deploy_warpgate ? "${var.warpgate_hostname_prefix}.${module.oke.bastion_public_ip}.${var.wildcard_dns_domain}" : null
  warpgate_domain              = one(data.oci_identity_domain.selected[*].url)
  warpgate_public_signing_keys = try(one(data.oci_identity_domains_settings.warpgate[0].settings).signing_cert_public_access, null)
  warpgate_admin_groups        = var.deploy_warpgate ? [for group in data.oci_identity_domains_groups.warpgate_administrators[0].groups : group.id] : []
  warpgate_service_ports       = var.deploy_warpgate ? toset(var.enable_warpgate_ssh_access ? ["80", "443", "2222"] : ["80", "443"]) : toset([])
  warpgate_download_ports      = var.deploy_warpgate ? toset(["80", "443"]) : toset([])
  # Shell inlined into the commands below so the copies cannot drift apart.
  oci_domain_sh      = file("${path.module}/files/warpgate/oci.sh")
  authorized_keys_sh = file("${path.module}/files/warpgate/authorized-keys.sh")
}

resource "oci_core_network_security_group_security_rule" "warpgate_ingress" {
  for_each                  = local.warpgate_service_ports
  network_security_group_id = module.oke.bastion_nsg_id
  direction                 = "INGRESS"
  protocol                  = local.tcp_protocol
  source                    = local.anywhere
  source_type               = local.rule_type_cidr
  stateless                 = false
  description               = "Warpgate ingress TCP ${each.value}"

  tcp_options {
    destination_port_range {
      min = tonumber(each.value)
      max = tonumber(each.value)
    }
  }
}

resource "oci_core_network_security_group_security_rule" "warpgate_download" {
  for_each                  = local.warpgate_download_ports
  network_security_group_id = module.oke.bastion_nsg_id
  direction                 = "EGRESS"
  protocol                  = local.tcp_protocol
  destination               = local.anywhere
  destination_type          = local.rule_type_cidr
  stateless                 = false
  description               = "Warpgate installation and ACME TCP ${each.value}"

  tcp_options {
    destination_port_range {
      min = tonumber(each.value)
      max = tonumber(each.value)
    }
  }
}

resource "terraform_data" "warpgate_requirements" {
  count = var.deploy_warpgate ? 1 : 0

  lifecycle {
    precondition {
      condition     = var.create_bastion && var.create_operator && var.create_public_subnets && var.bastion_is_public && local.create_nsgs_effective && lower(local.bastion_image_operating_system) == "canonical ubuntu"
      error_message = "Warpgate requires a public Ubuntu bastion, a private operator, and stack-managed NSGs."
    }
    precondition {
      condition     = var.use_default_identity_domain || var.identity_domain_id != null
      error_message = "Select identity_domain_id when use_default_identity_domain is false."
    }
  }
}

data "oci_identity_domains_settings" "warpgate" {
  count         = var.deploy_warpgate ? 1 : 0
  idcs_endpoint = local.warpgate_domain
  attributes    = "signingCertPublicAccess"
}

resource "terraform_data" "warpgate_signing_keys" {
  count = local.warpgate_public_signing_keys == false ? 1 : 0

  # Retry when a later plan still sees disabled public signing keys.
  triggers_replace = timestamp()

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = join("\n", [local.oci_domain_sh, file("${path.module}/files/warpgate/ensure-signing-keys.sh")])
    environment = {
      DOMAIN_ENDPOINT    = data.oci_identity_domains_settings.warpgate[0].idcs_endpoint
      DOMAIN_OCI_PROFILE = var.oci_profile == null ? "" : var.oci_profile
      DOMAIN_OCI_AUTH    = var.oci_auth == null ? "" : var.oci_auth
    }
  }

  depends_on = [terraform_data.warpgate_requirements]
}

data "oci_identity_domains_groups" "warpgate_administrators" {
  count         = var.deploy_warpgate ? 1 : 0
  idcs_endpoint = local.warpgate_domain
  group_filter = one(data.oci_identity_domain.selected[*].type) == "DEFAULT" ? (
    "displayName eq \"Administrators\" or displayName eq \"IDCS_Administrators\""
  ) : "displayName eq \"Domain_Administrators\""
}

data "oci_identity_domains_groups" "warpgate_operator" {
  count         = var.deploy_warpgate && var.warpgate_operator_group_name != null && try(length(var.warpgate_operator_group_name), 0) > 0 ? 1 : 0
  idcs_endpoint = local.warpgate_domain
  group_filter  = "displayName eq ${jsonencode(var.warpgate_operator_group_name)}"
  attributes    = "id,displayName"

  lifecycle {
    postcondition {
      condition     = length(self.groups) == 1
      error_message = "warpgate_operator_group_name must match exactly one group in the selected identity domain."
    }
  }
}

resource "oci_identity_domains_app" "warpgate" {
  count                = var.deploy_warpgate ? 1 : 0
  idcs_endpoint        = local.warpgate_domain
  schemas              = ["urn:ietf:params:scim:schemas:oracle:idcs:App"]
  display_name         = "Warpgate (${local.state_id})"
  active               = true
  is_oauth_client      = true
  client_type          = "confidential"
  allowed_grants       = ["authorization_code"]
  redirect_uris        = ["https://${local.warpgate_host}/@warpgate/api/sso/return"]
  allow_access_control = false
  # Keep the OAuth credential out of the provider's app response and state.
  attributes = "id,name,meta,schemas,displayName,active,isOAuthClient,clientType,allowedGrants,redirectUris,allowAccessControl,basedOnTemplate"

  based_on_template {
    value         = "CustomWebAppTemplateId"
    well_known_id = "CustomWebAppTemplateId"
  }

  lifecycle {
    precondition {
      condition     = local.warpgate_public_signing_keys != null
      error_message = "Could not read signing_cert_public_access from the selected identity domain Settings."
    }
    precondition {
      condition     = length(local.warpgate_admin_groups) > 0
      error_message = "The selected identity domain does not list a built-in administrators group."
    }
    postcondition {
      condition     = self.client_secret == null && self.hashed_client_secret == null
      error_message = "The Warpgate app state contains a credential. Clear the stored secret and refresh with the filtered app attributes before continuing."
    }
  }

  depends_on = [terraform_data.warpgate_requirements, terraform_data.warpgate_signing_keys]
}

data "oci_core_instance" "warpgate_bastion" {
  count       = var.deploy_warpgate ? 1 : 0
  instance_id = module.oke.bastion_id
}

resource "tls_private_key" "warpgate_operator" {
  count     = var.deploy_warpgate ? 1 : 0
  algorithm = "ED25519"
}

resource "terraform_data" "warpgate_operator_access" {
  count = var.deploy_warpgate ? 1 : 0

  # No trigger on the key itself: the tag carries the key, so a new key rewrites the line.
  triggers_replace = {
    cleanup       = terraform_data.warpgate_cleanup[0].id
    operator_id   = module.oke.operator_id
    operator_user = local.operator_user
    bastion_ip    = data.oci_core_instance.warpgate_bastion[0].private_ip
    public_key    = tls_private_key.warpgate_operator[0].public_key_openssh
    key_script    = filesha256("${path.module}/files/warpgate/authorized-keys.sh")
  }

  connection {
    type                = "ssh"
    host                = module.oke.operator_private_ip
    user                = local.operator_user
    private_key         = tls_private_key.stack_key.private_key_openssh
    bastion_host        = module.oke.bastion_public_ip
    bastion_user        = local.bastion_user
    bastion_private_key = tls_private_key.stack_key.private_key_openssh
    timeout             = "10m"
  }

  provisioner "remote-exec" {
    inline = [
      "set -eu",
      local.authorized_keys_sh,
      "authorized_keys add 'warpgate-${local.state_id}' 'from=\"${self.triggers_replace.bastion_ip}\",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ${trimspace(self.triggers_replace.public_key)} warpgate-${local.state_id}'",
    ]
  }

  depends_on = [terraform_data.warpgate_requirements, terraform_data.warpgate_cleanup]
}

resource "terraform_data" "warpgate_cleanup" {
  count = var.deploy_warpgate ? 1 : 0

  input = {
    app_id        = oci_identity_domains_app.warpgate[0].id
    domain        = local.warpgate_domain
    oci_profile   = var.oci_profile == null ? "" : var.oci_profile
    oci_auth      = var.oci_auth == null ? "" : var.oci_auth
    bastion_host  = module.oke.bastion_public_ip
    bastion_user  = local.bastion_user
    operator_host = module.oke.operator_private_ip
    operator_user = local.operator_user
    private_key   = tls_private_key.stack_key.private_key_openssh
    key_tag       = "warpgate-${local.state_id}"
    # Destroy-time provisioners may only read `self`, so the shared shell travels in state.
    oci_domain_sh      = local.oci_domain_sh
    authorized_keys_sh = local.authorized_keys_sh
  }

  # Identity Domains requires deactivation before the app can be deleted.
  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    environment = {
      DOMAIN_ENDPOINT    = self.input.domain
      DOMAIN_OCI_PROFILE = self.input.oci_profile
      DOMAIN_OCI_AUTH    = self.input.oci_auth
      WARPGATE_APP_ID    = self.input.app_id
    }
    command = <<-EOT
      set -euo pipefail
      ${self.input.oci_domain_sh}
      oci_domain identity-domains app-status-changer put \
        --app-status-changer-id "$WARPGATE_APP_ID" \
        --active false \
        --schemas '["urn:ietf:params:scim:schemas:oracle:idcs:AppStatusChanger"]' \
        --force >/dev/null
    EOT
  }

  provisioner "remote-exec" {
    when = destroy

    connection {
      type        = "ssh"
      host        = self.input.bastion_host
      user        = self.input.bastion_user
      private_key = self.input.private_key
    }

    inline = [
      "set -e",
      "if systemctl cat warpgate.service >/dev/null 2>&1; then sudo -n systemctl disable --now warpgate.service; fi",
      "if systemctl cat caddy.service >/dev/null 2>&1; then sudo -n systemctl disable --now caddy.service; fi",
    ]
  }

  provisioner "remote-exec" {
    when = destroy

    connection {
      type                = "ssh"
      host                = self.input.operator_host
      user                = self.input.operator_user
      private_key         = self.input.private_key
      bastion_host        = self.input.bastion_host
      bastion_user        = self.input.bastion_user
      bastion_private_key = self.input.private_key
    }

    inline = [
      "set -eu",
      self.input.authorized_keys_sh,
      "authorized_keys remove '${self.input.key_tag}'",
    ]
  }
  lifecycle {
    replace_triggered_by = [oci_identity_domains_app.warpgate[0].id]
  }

  depends_on = [module.oke]
}

resource "terraform_data" "warpgate" {
  count = var.deploy_warpgate ? 1 : 0

  triggers_replace = {
    ssh_access        = var.enable_warpgate_ssh_access
    bastion_id        = module.oke.bastion_id
    operator          = terraform_data.warpgate_operator_access[0].id
    operator_id       = module.oke.operator_id
    host              = local.warpgate_host
    app_id            = oci_identity_domains_app.warpgate[0].id
    domain            = local.warpgate_domain
    admins            = sort(local.warpgate_admin_groups)
    operators         = sort(distinct(concat(local.warpgate_admin_groups, flatten(data.oci_identity_domains_groups.warpgate_operator[*].groups[*].id))))
    installer         = filesha256("${path.module}/files/warpgate/install.sh")
    configure         = filesha256("${path.module}/files/warpgate/configure.py")
    lets_encrypt_prod = var.use_lets_encrypt_prod_endpoint
  }

  lifecycle {
    replace_triggered_by = [oci_identity_domains_app.warpgate[0]]
  }

  connection {
    type        = "ssh"
    host        = module.oke.bastion_public_ip
    user        = local.bastion_user
    private_key = tls_private_key.stack_key.private_key_openssh
    timeout     = "10m"
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 \"$HOME/.warpgate-bootstrap\""]
  }

  provisioner "file" {
    source      = "${path.module}/files/warpgate/"
    destination = "/home/${local.bastion_user}/.warpgate-bootstrap"
  }

  provisioner "file" {
    content = jsonencode({
      enable_ssh        = self.triggers_replace.ssh_access
      lets_encrypt_prod = self.triggers_replace.lets_encrypt_prod
      host              = local.warpgate_host
      domain            = self.triggers_replace.domain
      admin_groups      = self.triggers_replace.admins
      operator_groups   = self.triggers_replace.operators
      client_id         = oci_identity_domains_app.warpgate[0].name
      operator_id       = self.triggers_replace.operator_id
      operator_ip       = module.oke.operator_private_ip
      operator_user     = local.operator_user
      operator_key      = tls_private_key.warpgate_operator[0].private_key_openssh
    })
    destination = "/home/${local.bastion_user}/.warpgate-bootstrap/inputs.json"
  }

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    environment = {
      DOMAIN_ENDPOINT    = local.warpgate_domain
      DOMAIN_OCI_PROFILE = var.oci_profile == null ? "" : var.oci_profile
      DOMAIN_OCI_AUTH    = var.oci_auth == null ? "" : var.oci_auth
      WARPGATE_APP_ID    = self.triggers_replace.app_id
      BASTION_HOST       = module.oke.bastion_public_ip
      BASTION_USER       = local.bastion_user
      BASTION_KEY        = tls_private_key.stack_key.private_key_openssh
    }
    command = <<-EOT
      set -euo pipefail
      umask 077
      ${local.oci_domain_sh}
      secret=$(oci_domain identity-domains app get \
        --app-id "$WARPGATE_APP_ID" --attributes clientSecret --query 'data."client-secret"' --raw-output)
      if [[ -z $secret || $secret == null ]]; then
        echo 'The selected identity domain did not return the Warpgate OAuth secret.' >&2
        exit 1
      fi
      work=$(mktemp -d)
      trap 'rm -rf -- "$work"' EXIT
      printf '%s\n' "$BASTION_KEY" > "$work/bastion.key"
      printf '%s' "$secret" | ssh -F /dev/null -i "$work/bastion.key" \
        -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
        -o ConnectTimeout=10 "$BASTION_USER@$BASTION_HOST" '
        set -eu
        umask 077
        stage="$HOME/.warpgate-bootstrap"
        trap '\''rm -rf -- "$stage"'\'' EXIT
        cat > "$stage/client-secret"
        sudo -n bash "$stage/install.sh" "$stage" ${self.triggers_replace.ssh_access ? "true" : "false"}
      '
    EOT
  }

  depends_on = [
    terraform_data.warpgate_cleanup,
    module.oke,
    oci_core_network_security_group_security_rule.warpgate_ingress,
    oci_core_network_security_group_security_rule.warpgate_download,
  ]
}

output "warpgate_url" {
  description = "Warpgate web login for the private OKE operator."
  value       = var.deploy_warpgate ? "https://${local.warpgate_host}/@warpgate/" : null
  depends_on  = [terraform_data.warpgate]
}
