#!/bin/bash
# ==============================================================================
# validate.sh - prove the hook: a private Keycloak works with Cloudflare
#               Access over SAML and fails over OIDC
#
#   Tunnel            healthy; its routes are the two sites and a 404,
#                     and it has no private-network (WARP) routes
#   aws-saml gate     without a session, each site redirects to Access
#   aws-oidc gate
#   Keycloak DNS      its record in the Cloudflare zone is DNS-only, and
#                     public DNS answers only 10.x addresses
#   Keycloak outside  from this machine, on the internet, it cannot be
#                     reached at all
#   Nothing public    the ALB is internal and no instance in the VPC has
#                     a public IP
#   SAML login        Cloudflare's SAML login points at the private SSO URL
#                     and holds the certificate Keycloak signs with
#   OIDC login        Cloudflare's OIDC login points at the private token
#                     URL
#   Keycloak inside   the Windows client resolves Keycloak to 10.x and
#                     reads its realm's discovery document
#   Windows domain    the Windows client is joined to the AD domain and
#                     online in Session Manager
#   SAML jsmith       signed in end to end, from inside the VPC: Keycloak
#                     accepts the AD password, the browser posts a signed
#                     assertion to Access, the site's page comes back
#   SAML identity     what Access recorded: a saml login, jsmith's email
#                     and the AD group apache-users
#   SAML rpatel       signs in to Keycloak, and Access refuses him (not
#                     in apache-users)
#   OIDC jsmith       signs in to Keycloak (Access's callback gets the
#                     code), then Access's callback fails: Cloudflare
#                     cannot reach the token URL
#
# The sign-ins run on the Keycloak host through SSM Run Command, because
# Keycloak is reachable only from inside the VPC (signin.py).
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

source ./lab.env
source ./ssm.sh

export AWS_DEFAULT_REGION="us-east-1"
export AWS_REGION="us-east-1"

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  echo "ERROR: CLOUDFLARE_API_TOKEN is not set; several checks read the"
  echo "       tunnel and Access from the Cloudflare API."
  exit 1
fi

# ------------------------------------------------------------------------------
# Lab values
# ------------------------------------------------------------------------------

outputs=$(terraform -chdir=02-servers output -json 2>/dev/null || echo '{}')
out() { jq -r "$1 // empty" <<<"${outputs}"; }

tunnel_id=$(out .tunnel_id.value)
if [[ -z "${tunnel_id}" ]]; then
  echo "ERROR: The lab is not deployed. Run ./apply.sh first."
  exit 1
fi

account_id=$(out .account_id.value)
team=$(out .team_domain.value)
kc_fqdn=$(out .keycloak_fqdn.value)
issuer=$(out .issuer.value)
saml_fqdn=$(out '.sites.value["aws-saml"].fqdn')
oidc_fqdn=$(out '.sites.value["aws-oidc"].fqdn')
kc_id=$(out .instances.value.keycloak)
win_id=$(out .instances.value.windows)
vpc_id=$(out .vpc_id.value)

cf_api() {
  curl -sS --max-time 20 -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/$1"
}

echo ""
echo "============================================================"
echo "Private Keycloak + Cloudflare Access - Validation Output"
echo "============================================================"
echo ""
printf "NOTE: %-13s %s\n" "aws-saml:" "https://${saml_fqdn}/  (SAML)"
printf "NOTE: %-13s %s\n" "aws-oidc:" "https://${oidc_fqdn}/  (OIDC)"
printf "NOTE: %-13s %s\n" "Keycloak:" "${issuer}"
printf "NOTE: %-13s %s\n" "Team domain:" "${team}"
echo ""

failed=0
n=0

result() {
  local name=$1 detail=$2 ok=$3 status=PASS
  n=$((n + 1))
  if [[ "${ok}" != "yes" ]]; then
    status=FAIL
    failed=$((failed + 1))
  fi
  printf "%-2s %-17s %-52s %s\n" "${n}" "${name}" "${detail:0:52}" "${status}"
}

printf "%-2s %-17s %-52s %s\n" "#" "Check" "Result" "Status"
printf "%-2s %-17s %-52s %s\n" "--" "----------------" \
  "---------------------------------------------------" "------"

# ==============================================================================
# CLOUDFLARE'S SIDE
# ==============================================================================

# ------------------------------------------------------------------------------
# Tunnel: healthy, two routes, no private-network routes
# ------------------------------------------------------------------------------

ok=no
status=$(cf_api "cfd_tunnel/${tunnel_id}" | jq -r '.result.status // "unknown"')
# Hostnames sorted, the catch-all ("*") last.
hosts=$(cf_api "cfd_tunnel/${tunnel_id}/configurations" \
  | jq -r '[.result.config.ingress[]? | .hostname // "~"] | sort | join(" ")
           | sub("~"; "*")')
want=$(printf '%s\n' "${saml_fqdn}" "${oidc_fqdn}" | sort | tr '\n' ' ')
private=$(cf_api "teamnet/routes?tunnel_id=${tunnel_id}&is_deleted=false" \
  | jq -r '.result | length')
if [[ "${status}" != "healthy" ]]; then
  detail="tunnel is ${status}"
elif [[ "${hosts}" != "${want}*" ]]; then
  detail="routes: ${hosts}"
elif [[ "${private}" != "0" ]]; then
  detail="${private} private-network route(s)"
else
  detail="healthy; routes: 2 sites + 404; private routes: 0"
  ok=yes
fi
result "Tunnel" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# Access gate: no session -> redirect to the team domain
# ------------------------------------------------------------------------------

for site in aws-saml aws-oidc; do
  fqdn=$(out ".sites.value[\"${site}\"].fqdn")
  ok=no
  read -r code location < <(curl -s -o /dev/null --max-time 20 \
    -w '%{http_code} %{redirect_url}\n' "https://${fqdn}/" || echo "000 -")
  if [[ "${code}" == "302" && "${location}" == "https://${team}/"* ]]; then
    detail="302 to ${team}"
    ok=yes
  else
    detail="${code} ${location}"
  fi
  result "${site} gate" "${detail}" "${ok}"
done

# ==============================================================================
# KEYCLOAK IS PRIVATE
# ==============================================================================

# ------------------------------------------------------------------------------
# DNS: public name, private answers
# ------------------------------------------------------------------------------
# The record is in the Cloudflare zone and must be DNS-only: proxied, the
# answer would be Cloudflare's edge, not the ALB.
# ------------------------------------------------------------------------------

ok=no
kc_proxied=$(curl -sS --max-time 20 \
  -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  "https://api.cloudflare.com/client/v4/zones?name=${CF_ZONE}" \
  | jq -r '.result[0].id' \
  | xargs -I{} curl -sS --max-time 20 \
      -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
      "https://api.cloudflare.com/client/v4/zones/{}/dns_records?name=${kc_fqdn}" \
  | jq -r '.result[0].proxied | if . == null then "missing" else tostring end')
answers=$(dig +short A "${kc_fqdn}" @1.1.1.1 | grep -E '^[0-9.]+$' | sort \
  | tr '\n' ' ' | sed 's/ $//' || true)
if [[ "${kc_proxied}" != "false" ]]; then
  detail="Cloudflare record proxied=${kc_proxied}"
elif [[ -z "${answers}" ]]; then
  detail="no answer from public DNS"
elif grep -qvE '^10\.' <<<"$(tr ' ' '\n' <<<"${answers}")"; then
  detail="public address in ${answers}"
else
  detail="DNS-only; ${answers} (1.1.1.1)"
  ok=yes
fi
result "Keycloak DNS" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# From the internet: no connection at all
# ------------------------------------------------------------------------------

ok=no
rc=0
curl -s -o /dev/null --connect-timeout 8 --max-time 10 \
  "https://${kc_fqdn}/realms/${issuer##*/}/.well-known/openid-configuration" \
  || rc=$?
if [[ "${rc}" -eq 0 ]]; then
  detail="REACHABLE from this machine"
else
  detail="unreachable from here (curl exit ${rc}: no route)"
  ok=yes
fi
result "Keycloak outside" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# Nothing public: internal ALB, no public IPs
# ------------------------------------------------------------------------------

ok=no
scheme=$(aws elbv2 describe-load-balancers --names cf-kc-internal \
  --query "LoadBalancers[0].Scheme" --output text)
public_ips=$(aws ec2 describe-instances \
  --filters "Name=vpc-id,Values=${vpc_id}" \
            "Name=instance-state-name,Values=pending,running" \
  --query "Reservations[].Instances[].PublicIpAddress" --output text)
instances=$(aws ec2 describe-instances \
  --filters "Name=vpc-id,Values=${vpc_id}" \
            "Name=instance-state-name,Values=pending,running" \
  --query "length(Reservations[].Instances[])" --output text)
if [[ "${scheme}" != "internal" ]]; then
  detail="ALB is ${scheme}"
elif [[ -n "${public_ips// /}" && "${public_ips}" != "None" ]]; then
  detail="public IP(s): ${public_ips}"
else
  detail="ALB internal; ${instances} instances, 0 public IPs"
  ok=yes
fi
result "Nothing public" "${detail}" "${ok}"

# ==============================================================================
# THE TWO ACCESS LOGINS
# ==============================================================================

idp() {
  cf_api "access/identity_providers/$(out ".sites.value[\"$1\"].idp_id")" \
    | jq '.result // {}'
}

ok=no
saml=$(idp aws-saml)
cert=$(jq -r '.config.idp_public_certs[0] // empty' <<<"${saml}" | tr -d '\n ')
cert_sha=$(printf '%s' "${cert}" | sha256sum | cut -d' ' -f1)
if [[ "$(jq -r .type <<<"${saml}")" != "saml" ]]; then
  detail="type is $(jq -r .type <<<"${saml}")"
elif [[ "$(jq -r .config.sso_target_url <<<"${saml}")" != "$(out .saml_sso_url.value)" ]]; then
  detail="SSO URL is $(jq -r .config.sso_target_url <<<"${saml}")"
elif [[ "${cert_sha}" != "$(out .saml_cert_sha256.value)" ]]; then
  detail="signing certificate does not match Keycloak's"
else
  detail="saml; SSO URL on ${kc_fqdn}; cert pinned"
  ok=yes
fi
result "SAML login" "${detail}" "${ok}"

ok=no
oidc=$(idp aws-oidc)
token_url=$(jq -r '.config.token_url // empty' <<<"${oidc}")
if [[ "$(jq -r .type <<<"${oidc}")" != "oidc" ]]; then
  detail="type is $(jq -r .type <<<"${oidc}")"
elif [[ "${token_url}" != "$(out .oidc_token_url.value)" ]]; then
  detail="token URL is ${token_url}"
else
  detail="oidc; token URL on ${kc_fqdn}"
  ok=yes
fi
result "OIDC login" "${detail}" "${ok}"

# ==============================================================================
# INSIDE THE VPC: THE WINDOWS CLIENT
# ==============================================================================

ok=no
win_out=$(ssm_run "${win_id}" AWS-RunPowerShellScript \
  "\$ip = (Resolve-DnsName '${kc_fqdn}' -Type A | Where-Object IPAddress | Select-Object -First 1).IPAddress" \
  "\$d = Invoke-RestMethod -UseBasicParsing '${issuer}/.well-known/openid-configuration'" \
  "\$cs = Get-CimInstance Win32_ComputerSystem" \
  "Write-Output \"\$ip|\$(\$d.issuer)|\$(\$cs.PartOfDomain)|\$(\$cs.Domain)\"" \
  2>/dev/null | tr -d '\r' | grep '|' | tail -n 1 || true)
IFS='|' read -r win_ip win_issuer win_joined win_domain <<<"${win_out}"
if [[ "${win_issuer}" == "${issuer}" && "${win_ip}" == 10.* ]]; then
  detail="${kc_fqdn%%.*} -> ${win_ip}; discovery read"
  ok=yes
else
  detail="from Windows: ${win_out:-no answer}"
fi
result "Keycloak inside" "${detail}" "${ok}"

ok=no
if [[ "${win_joined}" == "True" ]] && ssm_online "${win_id}"; then
  detail="joined ${win_domain}; SSM online"
  ok=yes
else
  detail="joined=${win_joined:-?} domain=${win_domain:-?}"
fi
result "Windows domain" "${detail}" "${ok}"

# ==============================================================================
# THE SIGN-INS, FROM INSIDE THE VPC
# ==============================================================================
#
# One SSM command: copy signin.py to the Keycloak host and sign in three
# times, each with a fresh cookie jar. One JSON line per sign-in.
#
# One attempt per test, never a retry, and a pause between them: Access
# answers bursts of sign-ins from one address (the NAT gateway's) with a
# 429 challenge page that only a JavaScript browser can pass.
# ==============================================================================

script_b64=$(base64 -w0 signin.py)
jsmith=$(out .user_secrets.value.jsmith)
rpatel=$(out .user_secrets.value.rpatel)
runs=$(ssm_run "${kc_id}" AWS-RunShellScript \
  "echo '${script_b64}' | base64 -d > /root/cf-kc-signin.py" \
  "python3 -I /root/cf-kc-signin.py 'https://${saml_fqdn}/' '${jsmith}' || echo '{}'" \
  "sleep 15" \
  "python3 -I /root/cf-kc-signin.py 'https://${saml_fqdn}/' '${rpatel}' || echo '{}'" \
  "sleep 15" \
  "python3 -I /root/cf-kc-signin.py 'https://${oidc_fqdn}/' '${jsmith}' || echo '{}'" \
  2>/dev/null || true)
saml_ok=$(sed -n 1p <<<"${runs}")
saml_no=$(sed -n 2p <<<"${runs}")
oidc_run=$(sed -n 3p <<<"${runs}")
for v in saml_ok saml_no oidc_run; do
  jq -e . >/dev/null 2>&1 <<<"${!v}" || printf -v "${v}" '%s' '{}'
done

# ------------------------------------------------------------------------------
# SAML, jsmith: the page
# ------------------------------------------------------------------------------

ok=no
res=$(jq -r '.result // "none"' <<<"${saml_ok}")
sigs=$(jq -r '.assertion.signatures // 0' <<<"${saml_ok}")
if [[ "${res}" == "page" && "${sigs}" -ge 1 ]]; then
  detail="Keycloak -> signed assertion (${sigs} sig) -> page"
  ok=yes
else
  detail="${res}: $(jq -r '.detail // .callback.text // ""' <<<"${saml_ok}")"
fi
result "SAML jsmith" "${detail}" "${ok}"

ok=no
id_type=$(jq -r '.identity.idp.type // empty' <<<"${saml_ok}")
id_email=$(jq -r '.identity.email // empty' <<<"${saml_ok}")
id_groups=$(jq -r '[.identity.groups // [] | .[]] | join(",")' <<<"${saml_ok}")
if [[ "${id_type}" == "saml" && "${id_email}" == jsmith@* \
      && ",${id_groups}," == *",apache-users,"* ]]; then
  detail="saml, ${id_email}, apache-users"
  ok=yes
else
  detail="type=${id_type:-?} email=${id_email:-?} groups=${id_groups:-?}"
fi
result "SAML identity" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# SAML, rpatel: Keycloak says yes, Access says no
# ------------------------------------------------------------------------------

ok=no
res=$(jq -r '.result // "none"' <<<"${saml_no}")
if [[ "${res}" == "denied" && "$(jq -r .keycloak_login <<<"${saml_no}")" == "true" ]]; then
  detail="Keycloak signed him in; Access refused him"
  ok=yes
else
  detail="${res}: $(jq -r '.detail // ""' <<<"${saml_no}")"
fi
result "SAML rpatel" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# OIDC, jsmith: Keycloak says yes, Cloudflare cannot finish
# ------------------------------------------------------------------------------

ok=no
res=$(jq -r '.result // "none"' <<<"${oidc_run}")
cb_status=$(jq -r '.callback.status // empty' <<<"${oidc_run}")
if [[ "${res}" == "callback_error" && "$(jq -r .keycloak_login <<<"${oidc_run}")" == "true" ]]; then
  detail="Keycloak signed in; callback failed (${cb_status})"
  ok=yes
elif [[ "${res}" == "page" ]]; then
  detail="OIDC WORKED: Cloudflare reached Keycloak"
else
  detail="${res}: $(jq -r '.detail // ""' <<<"${oidc_run}")"
fi
result "OIDC jsmith" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# What Cloudflare said
# ------------------------------------------------------------------------------

echo ""
echo "NOTE: The OIDC sign-in's last hops (from inside the VPC):"
jq -r '.hops[-3:][]? | "NOTE:   " + .' <<<"${oidc_run}"
echo "NOTE: Cloudflare's page at the callback:"
jq -r '(.callback.title // "") + ": " + (.callback.text // "")' <<<"${oidc_run}" \
  | fold -s -w 70 | sed 's/^/NOTE:   /'
echo ""
echo "NOTE: Sign in yourself from the Windows client (Fleet Manager RDP):"
echo "NOTE:   ./get_password.sh jsmith  (MCLOUD\\jsmith, in apache-users)"
echo "NOTE:   ./get_password.sh rpatel  (MCLOUD\\rpatel, not in it)"
echo ""

if [[ ${failed} -gt 0 ]]; then
  echo "ERROR: ${failed} of ${n} checks failed."
  exit 1
fi
echo "NOTE: All ${n} checks passed."
