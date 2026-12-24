#!/usr/bin/env bash
# Step 4 helper - restrict the ALB security group to Cloudflare IPv4 ranges.
# Run ONLY after the Cloudflare DNS record is proxied (orange cloud) and working,
# otherwise the ALB DNS name will no longer be reachable directly.
# Usage: ./04-lock-origin.sh [--allow-admin-ip]
set -euo pipefail
source "$(dirname "$0")/common.sh"

[[ -n "${ALB_SG:-}" ]] || { echo "ERROR: ALB_SG missing. Run 02-network-data.sh first." >&2; exit 1; }

CLOUDFLARE_IPS="$(curl -fsS https://www.cloudflare.com/ips-v4)"
[[ -n "${CLOUDFLARE_IPS}" ]] || { echo "ERROR: could not download Cloudflare IP ranges" >&2; exit 1; }

echo "Revoking public HTTP ingress on ${ALB_SG}"
aws ec2 revoke-security-group-ingress --group-id "${ALB_SG}" \
  --ip-permissions 'IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0,Description="Temporary HTTP - lock to Cloudflare in Step 4"}]' >/dev/null 2>&1 || true

count=0
while IFS= read -r cidr; do
  [[ -z "${cidr}" ]] && continue
  aws ec2 authorize-security-group-ingress --group-id "${ALB_SG}" \
    --ip-permissions "IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=${cidr},Description=\"Cloudflare IPv4 edge\"}]" >/dev/null 2>&1 || true
  count=$((count + 1))
done <<< "${CLOUDFLARE_IPS}"

if [[ "${1:-}" == "--allow-admin-ip" && -n "${MY_IP_CIDR:-}" ]]; then
  aws ec2 authorize-security-group-ingress --group-id "${ALB_SG}" \
    --ip-permissions "IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=${MY_IP_CIDR},Description=\"Admin test IP\"}]" >/dev/null 2>&1 || true
  echo "Added admin IP ${MY_IP_CIDR} for direct testing (remove before final evidence)."
fi

echo "Locked ${ALB_SG} to ${count} Cloudflare IPv4 ranges:"
aws ec2 describe-security-groups --group-ids "${ALB_SG}" \
  --query 'SecurityGroups[0].IpPermissions[?FromPort==`80`].IpRanges[].[CidrIp,Description]' --output table
