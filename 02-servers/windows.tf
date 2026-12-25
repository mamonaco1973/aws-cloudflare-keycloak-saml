# ==============================================================================
# THE WINDOWS CLIENT
# ==============================================================================
#
# A Windows Server 2025 desktop joined to the mini-AD domain: the "user's
# machine" inside the private network. An AD user (MCLOUD\jsmith) signs in
# to Windows, opens Edge, and signs in to Keycloak with the same account.
# Its browser can reach Keycloak; Cloudflare's servers cannot.
#
# No public IP and no inbound rule. Reach the desktop with Session
# Manager: Fleet Manager's Remote Desktop in the console, or a port
# forward to 3389 (README).
#
# At first boot (scripts/userdata.ps1) it joins the domain with the AD
# admin password from Secrets Manager, lets the AD group mcloud-users use
# Remote Desktop, quiets Edge's and Windows' first-run prompts, adds the
# lab's sites to Edge's favorites bar, and reboots.
# ==============================================================================

data "aws_ami" "windows_2025" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["Windows_Server-2025-English-Full-Base-*"]
  }
}

resource "aws_security_group" "windows" {
  name        = "cf-kc-windows-sg"
  description = "Windows client: no inbound, Session Manager only"
  vpc_id      = data.aws_vpc.lab.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "cf-kc-windows-sg" }
}

resource "aws_instance" "windows" {
  ami                    = data.aws_ami.windows_2025.id
  instance_type          = "t3.medium"
  subnet_id              = local.subnet_a
  vpc_security_group_ids = [aws_security_group.windows.id]
  iam_instance_profile   = aws_iam_instance_profile.instance["windows"].name

  root_block_device {
    volume_type = "gp3"
    volume_size = 40
  }

  metadata_options {
    http_tokens = "required"
  }

  user_data = templatefile("${path.module}/scripts/userdata.ps1", {
    admin_secret = data.aws_secretsmanager_secret.ad["admin"].name
    domain_fqdn  = var.dns_zone
    region       = data.aws_region.current.region
    saml_url     = "https://${local.sites["aws-saml"].fqdn}/"
    oidc_url     = "https://${local.sites["aws-oidc"].fqdn}/"
    keycloak_url = "${local.keycloak_url}/realms/${var.realm_name}/account/"
  })

  user_data_replace_on_change = true

  depends_on = [aws_iam_role_policy.secrets]

  lifecycle {
    ignore_changes = [ami]
  }

  tags = { Name = "cf-kc-windows" }
}
