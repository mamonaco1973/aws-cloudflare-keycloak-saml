#!/bin/bash
# ==============================================================================
# get_password.sh - print a lab password from Secrets Manager
# ------------------------------------------------------------------------------
# Usage:
#   ./get_password.sh <user>     print that user's password
#   ./get_password.sh            print every lab user and password
#
# Users:
#   jsmith, edavis, rpatel, akumar   AD users: Windows sign-in (MCLOUD\<user>)
#                                    and Keycloak's login page
#                                    (cf-kc-<user>-ad-credentials)
#   svc-keycloak                     Keycloak's LDAP bind account
#   keycloak-admin                   Keycloak admin console, user "admin"
#                                    (cf-kc-keycloak-admin)
#   ad-admin                         AD "Admin" domain admin
#                                    (cf-kc-admin-ad-credentials)
# ==============================================================================

set -euo pipefail

export AWS_DEFAULT_REGION="us-east-1"
export AWS_REGION="us-east-1"

USERS=(jsmith edavis rpatel akumar svc-keycloak keycloak-admin ad-admin)

secret_for() {
  case "$1" in
    keycloak-admin) echo "cf-kc-keycloak-admin" ;;
    ad-admin)       echo "cf-kc-admin-ad-credentials" ;;
    *)              echo "cf-kc-$1-ad-credentials" ;;
  esac
}

password_for() {
  aws secretsmanager get-secret-value --secret-id "$(secret_for "$1")" \
    --query SecretString --output text | jq -r .password
}

if [[ $# -eq 0 ]]; then
  for user in "${USERS[@]}"; do
    printf "%-15s %s\n" "${user}" \
      "$(password_for "${user}" 2>/dev/null || echo '(not found)')"
  done
  exit 0
fi

user="$1"
if [[ " ${USERS[*]} " != *" ${user} "* ]]; then
  echo "ERROR: Unknown user '${user}'. Known users: ${USERS[*]}" >&2
  exit 1
fi

password_for "${user}"
