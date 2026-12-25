#!/bin/bash
# ==============================================================================
# apply.sh - build the private-Keycloak + Cloudflare Access lab, end to end
#
#   1  01-directory  VPC (private subnets, NAT), the mini-AD domain
#                    controller, the AD users and their passwords
#   2  02-servers    Keycloak federated to AD, the internal ALB and its
#                    certificates, Apache, the Windows client, the
#                    cloudflared connector, ONE tunnel, and two Access
#                    logins to the same Keycloak: SAML and OIDC
#
# Then it waits for everything that finishes after Terraform returns
# (Keycloak's bootstrap, the backends, the tunnel, the Windows domain
# join) and runs validate.sh, which signs in to both sites from inside
# the VPC: SAML succeeds, OIDC fails at Cloudflare's callback.
#
# Needs AWS credentials and CLOUDFLARE_API_TOKEN (see check_env.sh).
# Idempotent: a rerun changes nothing.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

export AWS_DEFAULT_REGION="us-east-1"
# AWS_REGION, if set in the caller's shell, overrides AWS_DEFAULT_REGION.
export AWS_REGION="us-east-1"

source ./lab.env
source ./ssm.sh

./check_env.sh

# ==============================================================================
# PHASE 1: NETWORK AND DIRECTORY
# ==============================================================================
#
# The mini-AD module waits for the domain controller's own "ready" report,
# so when this returns, LDAPS and the demo users are there.
# ==============================================================================

echo "NOTE: Building the network and the AD domain controller."
terraform -chdir=01-directory init -input=false
terraform -chdir=01-directory apply -auto-approve -input=false

# ==============================================================================
# PHASE 2: KEYCLOAK, THE SITES, THE TUNNEL AND ACCESS
# ==============================================================================

echo "NOTE: Building Keycloak, the sites, the Windows client and the tunnel."
terraform -chdir=02-servers init -input=false
terraform -chdir=02-servers apply -auto-approve -input=false

outputs=$(terraform -chdir=02-servers output -json)
out() { jq -r "$1" <<<"${outputs}"; }

# ==============================================================================
# WAIT FOR THE BACKENDS
# ==============================================================================
#
# Healthy targets mean Keycloak answers /health/ready and Apache serves
# /health. aws elbv2 wait polls for up to 10 minutes per target group.
# ==============================================================================

for tg in keycloak web; do
  echo "NOTE: Waiting for the ${tg} target to pass its health check."
  if ! aws elbv2 wait target-in-service \
      --target-group-arn "$(out ".target_groups.value.${tg}")"; then
    echo "ERROR: The ${tg} target group has no healthy target."
    exit 1
  fi
done

# ==============================================================================
# WAIT FOR KEYCLOAK'S BOOTSTRAP
# ==============================================================================
#
# Keycloak reports ready before its user data has installed the SAML
# signing key; until then it signs with a key Cloudflare does not know.
# ==============================================================================

echo "NOTE: Waiting for Keycloak to install the SAML signing key."
kc_id=$(out .instances.value.keycloak)
done_kc=no
for _ in $(seq 1 60); do
  if ssm_online "${kc_id}" && ssm_run "${kc_id}" AWS-RunShellScript \
      "grep -q 'user-data complete' /root/userdata.log" >/dev/null 2>&1; then
    done_kc=yes
    break
  fi
  sleep 10
done
if [[ "${done_kc}" != yes ]]; then
  echo "ERROR: Keycloak's bootstrap did not finish. Over SSM:"
  echo "       sudo tail -50 /root/userdata.log"
  exit 1
fi
echo "NOTE: Keycloak is configured."

# ==============================================================================
# WAIT FOR THE TUNNEL
# ==============================================================================
#
# Until cloudflared has connected, Cloudflare answers the sites with
# error 1033. Polls for up to 10 minutes.
# ==============================================================================

echo "NOTE: Waiting for the cloudflared connector to bring the tunnel up."
account_id=$(out .account_id.value)
tunnel_id=$(out .tunnel_id.value)
status=unknown
for _ in $(seq 1 60); do
  status=$(curl -sS --max-time 20 \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/cfd_tunnel/${tunnel_id}" \
    | jq -r '.result.status // "unknown"')
  [[ "${status}" == "healthy" ]] && break
  sleep 10
done
if [[ "${status}" != "healthy" ]]; then
  echo "ERROR: The tunnel is ${status}. Check the connector over SSM:"
  echo "       /var/log/cf-kc-connector.log, docker ps"
  exit 1
fi
echo "NOTE: Tunnel is healthy."

# ==============================================================================
# WAIT FOR THE WINDOWS CLIENT
# ==============================================================================
#
# Windows boots, joins the domain and reboots; the SSM agent reports in
# again after the reboot. Up to 20 minutes.
# ==============================================================================

echo "NOTE: Waiting for the Windows client to join the domain."
win_id=$(out .instances.value.windows)
joined=no
# "failed" as soon as the bootstrap's transcript shows it stopped, so a
# broken bootstrap fails the build now rather than after 20 minutes.
# "joined" only once Windows has rebooted after the bootstrap finished:
# PartOfDomain turns true before the reboot that completes the join.
win_state='$log = Get-Item C:\ProgramData\userdata.log
$boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
if ((Get-CimInstance Win32_ComputerSystem).PartOfDomain -and $boot -gt $log.LastWriteTime) { "joined" }
elseif (Select-String -Quiet -Path C:\ProgramData\userdata.log -Pattern TerminatingError) { "failed" }
else { "waiting" }'
for _ in $(seq 1 80); do
  state=waiting
  if ssm_online "${win_id}"; then
    state=$(ssm_run "${win_id}" AWS-RunPowerShellScript "${win_state}" \
      2>/dev/null | tr -d '\r\n' || true)
  fi
  [[ "${state}" == "joined" ]] && { joined=yes; break; }
  [[ "${state}" == "failed" ]] && break
  sleep 15
done
if [[ "${joined}" != yes ]]; then
  echo "ERROR: The Windows client did not join the domain. Over SSM:"
  echo "       Get-Content C:\\ProgramData\\userdata.log"
  exit 1
fi
echo "NOTE: The Windows client is in the domain."

./validate.sh
