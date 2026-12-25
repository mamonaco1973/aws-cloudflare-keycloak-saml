# ==============================================================================
# ONE INTERNAL ALB: KEYCLOAK AND BOTH SITES
# ==============================================================================
#
#   host                          target
#   ----------------------------  ----------------------------------------
#   keycloak-private.<aws zone>   Keycloak :8080   (Windows client's browser,
#                                                   validate.sh's sign-ins)
#   aws-saml.<cf zone>            Apache :80       (only via the tunnel)
#   aws-oidc.<cf zone>            Apache :80       (only via the tunnel)
#   anything else                 404
#
# internal = true: private addresses only, so every name above resolves to
# 10.x, wherever it is looked up. HTTPS on :443 with three ACM
# certificates; the ALB picks one by the name the client asks for (SNI).
#
# Sharing one ALB does not open a path from Cloudflare to Keycloak.
# Cloudflare reaches this VPC only down the tunnel, and the tunnel's
# routes (tunnel.tf) name the two sites and nothing else; cloudflared sends
# each request with its own site's Host header, so the ALB can only route
# it to Apache.
# ==============================================================================

resource "aws_security_group" "alb" {
  name        = "cf-kc-alb-sg"
  description = "Internal ALB: HTTPS from inside the VPC only"
  vpc_id      = data.aws_vpc.lab.id

  # The connector, the Windows client and Keycloak's own host (where
  # validate.sh signs in from) are all in the VPC.
  ingress {
    description = "HTTPS from the VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [data.aws_vpc.lab.cidr_block]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [data.aws_vpc.lab.cidr_block]
  }

  tags = { Name = "cf-kc-alb-sg" }
}

resource "aws_lb" "internal" {
  name               = "cf-kc-internal"
  load_balancer_type = "application"
  internal           = true
  security_groups    = [aws_security_group.alb.id]
  subnets            = [local.subnet_a, local.subnet_b]

  tags = { Name = "cf-kc-internal" }
}

# ------------------------------------------------------------------------------
# Target groups
# ------------------------------------------------------------------------------

resource "aws_lb_target_group" "keycloak" {
  name     = "cf-kc-keycloak"
  port     = 8080
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.lab.id

  # Keycloak reports readiness on its management port.
  health_check {
    port                = "9000"
    path                = "/health/ready"
    matcher             = "200"
    interval            = 15
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_target_group_attachment" "keycloak" {
  target_group_arn = aws_lb_target_group.keycloak.arn
  target_id        = aws_instance.keycloak.id
  port             = 8080
}

resource "aws_lb_target_group" "web" {
  name     = "cf-kc-web"
  port     = 80
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.lab.id

  health_check {
    path                = "/health"
    matcher             = "200"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_target_group_attachment" "web" {
  target_group_arn = aws_lb_target_group.web.arn
  target_id        = aws_instance.web.id
  port             = 80
}

# ------------------------------------------------------------------------------
# HTTPS listener
# ------------------------------------------------------------------------------
# Keycloak's certificate is the default; the sites' certificate is added
# below and served to clients that ask for a site's name (cloudflared does,
# through origin_server_name, and checks it).
# ------------------------------------------------------------------------------

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.internal.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"
  certificate_arn   = aws_acm_certificate_validation.keycloak.certificate_arn

  default_action {
    type = "fixed-response"

    fixed_response {
      content_type = "text/plain"
      message_body = "Not found"
      status_code  = "404"
    }
  }
}

resource "aws_lb_listener_certificate" "sites" {
  listener_arn    = aws_lb_listener.https.arn
  certificate_arn = aws_acm_certificate_validation.sites.certificate_arn
}

resource "aws_lb_listener_rule" "keycloak" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 10

  condition {
    host_header {
      values = [local.keycloak_fqdn]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.keycloak.arn
  }
}

resource "aws_lb_listener_rule" "sites" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 20

  condition {
    host_header {
      values = [for s in local.sites : s.fqdn]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}
