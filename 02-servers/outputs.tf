# ==============================================================================
# OUTPUTS
# ==============================================================================
#
# apply.sh waits on the target groups and instances; validate.sh checks
# the lab with these and signs in from inside the VPC.
# ==============================================================================

output "sites" {
  value = {
    for site, v in local.sites : site => {
      fqdn           = v.fqdn
      login          = v.login
      access_app_aud = cloudflare_zero_trust_access_application.lab[site].aud
      idp_id         = local.access[site].idp
    }
  }
}

output "keycloak_fqdn" {
  value = local.keycloak_fqdn
}

output "issuer" {
  value = local.issuer
}

output "saml_sso_url" {
  value = local.saml_sso_url
}

output "oidc_token_url" {
  value = "${local.oidc_base}/token"
}

output "saml_cert_sha256" {
  value = sha256(replace(replace(trimspace(tls_self_signed_cert.saml.cert_pem),
  "/-----(BEGIN|END) CERTIFICATE-----/", ""), "\n", ""))
}

output "team_domain" {
  value = local.team_domain
}

output "account_id" {
  value = local.account_id
}

output "tunnel_id" {
  value = cloudflare_zero_trust_tunnel_cloudflared.lab.id
}

output "alb_dns_name" {
  value = aws_lb.internal.dns_name
}

output "target_groups" {
  value = {
    keycloak = aws_lb_target_group.keycloak.arn
    web      = aws_lb_target_group.web.arn
  }
}

output "instances" {
  value = {
    keycloak  = aws_instance.keycloak.id
    web       = aws_instance.web.id
    connector = aws_instance.connector.id
    windows   = aws_instance.windows.id
  }
}

output "user_secrets" {
  value = {
    for u in ["jsmith", "rpatel"] : u => data.aws_secretsmanager_secret.ad[u].name
  }
}

output "vpc_id" {
  value = data.aws_vpc.lab.id
}
