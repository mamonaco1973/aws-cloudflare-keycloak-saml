# ==============================================================================
# CERTIFICATES AND KEYCLOAK'S NAME
# ==============================================================================
#
#   keycloak-private.<aws zone>   ACM, validated in Route 53
#   aws-saml / aws-oidc.<cf zone> ACM (one certificate, two names),
#                                 validated at Cloudflare
#
# Public certificates on a private ALB: ACM only checks that the names'
# owner approved them, not where they are used. That is what lets the
# Windows client's browser trust Keycloak with no private CA.
# ==============================================================================

# ------------------------------------------------------------------------------
# Keycloak
# ------------------------------------------------------------------------------

resource "aws_acm_certificate" "keycloak" {
  domain_name       = local.keycloak_fqdn
  validation_method = "DNS"

  tags = { Name = "cf-kc-keycloak-cert" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "keycloak_validation" {
  for_each = {
    for dvo in aws_acm_certificate.keycloak.domain_validation_options :
    dvo.domain_name => dvo
  }

  zone_id         = data.aws_route53_zone.aws.zone_id
  name            = each.value.resource_record_name
  type            = each.value.resource_record_type
  ttl             = 60
  records         = [each.value.resource_record_value]
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "keycloak" {
  certificate_arn         = aws_acm_certificate.keycloak.arn
  validation_record_fqdns = [for r in aws_route53_record.keycloak_validation : r.fqdn]
}

# A public record with a private answer: the alias resolves to the
# internal ALB's 10.x addresses. Cloudflare's servers can look the name
# up; they cannot connect to what it returns.
resource "aws_route53_record" "keycloak" {
  zone_id = data.aws_route53_zone.aws.zone_id
  name    = local.keycloak_fqdn
  type    = "A"

  alias {
    name                   = aws_lb.internal.dns_name
    zone_id                = aws_lb.internal.zone_id
    evaluate_target_health = false
  }
}

# ------------------------------------------------------------------------------
# The two sites
# ------------------------------------------------------------------------------
# The validation CNAMEs go in the Cloudflare zone, DNS-only: a proxied
# record is answered with Cloudflare addresses and ACM would wait forever.
# ACM gives absolute names with a trailing dot; Cloudflare stores them
# without, so the dot is trimmed or every plan would show a change.
# ------------------------------------------------------------------------------

resource "aws_acm_certificate" "sites" {
  domain_name               = local.sites["aws-saml"].fqdn
  subject_alternative_names = [local.sites["aws-oidc"].fqdn]
  validation_method         = "DNS"

  tags = { Name = "cf-kc-sites-cert" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "cloudflare_dns_record" "sites_validation" {
  for_each = {
    for dvo in aws_acm_certificate.sites.domain_validation_options :
    dvo.domain_name => dvo
  }

  zone_id = data.cloudflare_zone.cf.zone_id
  name    = trimsuffix(each.value.resource_record_name, ".")
  type    = each.value.resource_record_type
  content = trimsuffix(each.value.resource_record_value, ".")
  ttl     = 300
  proxied = false
  comment = "ACM validation for ${each.key} (${local.lab})"
}

resource "aws_acm_certificate_validation" "sites" {
  certificate_arn         = aws_acm_certificate.sites.arn
  validation_record_fqdns = [for r in cloudflare_dns_record.sites_validation : r.name]

  timeouts {
    create = "30m"
  }
}
