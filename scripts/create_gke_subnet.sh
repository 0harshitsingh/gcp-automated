#!/bin/bash
# Create a GKE subnet (nodes + pods + services ranges) in the shared VPC.
# Dry run by default; pass -x to really create it.
EXEC=echo
while getopts :hx SWITCH; do
  case $SWITCH in
    x) unset EXEC ;;
    h) echo "Usage: $0 [-x]   (without -x it is a dry run)"; exit 0 ;;
    *) echo "Invalid switch"; exit 1 ;;
  esac
done

err() { echo "Error: $*" >&2; exit 1; }

# 1. Required inputs (pods and services are mandatory for GKE)
for v in HOST_PROJECT NETWORK SUBNET_NAME REGION NODE_RANGE POD_RANGE SERVICE_RANGE; do
  [[ -z ${!v} ]] && err "$v is required"
done

# 2. Allowed host, network and region
case "$HOST_PROJECT/$NETWORK" in
  host-prj-singh-lab/shared-vpc) ;;
  *) err "NETWORK '$NETWORK' is not allowed for '$HOST_PROJECT'" ;;
esac
case "$REGION" in us-east4|us-central1) ;; *) err "REGION must be us-east4 or us-central1" ;; esac

# 3. Name check (lowercase letters, digits, hyphens; starts with a letter; no trailing hyphen)
case "$SUBNET_NAME" in
  [a-z]*) ;;
  *) err "SUBNET_NAME must start with a lowercase letter" ;;
esac
case "$SUBNET_NAME" in
  *[!a-z0-9-]*) err "SUBNET_NAME may only use a-z, 0-9 and hyphens" ;;
  *-) err "SUBNET_NAME must not end with a hyphen" ;;
esac
(( ${#SUBNET_NAME} <= 63 )) || err "SUBNET_NAME is longer than 63 characters"

# 4. CIDR format check (done in python so the checks are exact)
export NODE_RANGE POD_RANGE SERVICE_RANGE
python3 - <<'PY' || exit 1
import ipaddress, os, sys
for label, key in (("NODE_RANGE", "NODE_RANGE"), ("POD_RANGE", "POD_RANGE"), ("SERVICE_RANGE", "SERVICE_RANGE")):
    v = os.environ[key].strip()
    try:
        ipaddress.ip_network(v)          # strict: host bits must be zero
    except ValueError as e:
        print(f"Error: {label} '{v}' is not a valid CIDR ({e})")
        sys.exit(1)
    if ipaddress.ip_network(v).version != 4:
        print(f"Error: {label} must be IPv4"); sys.exit(1)
print("CIDR format OK.")
PY

# 5. Overlap check against everything already in the network (read-only)
echo "Checking for overlaps in $NETWORK..."
gcloud compute networks subnets list --network "$NETWORK" \
  --project "$HOST_PROJECT" --format=json > existing.json || err "could not list subnets"

python3 - <<'PY' || exit 1
import ipaddress, json, os, sys

used = [("gke-master-range", ipaddress.ip_network("172.16.0.0/28"))]
for s in json.load(open("existing.json")):
    used.append((s["name"], ipaddress.ip_network(s["ipCidrRange"])))
    for r in s.get("secondaryIpRanges", []):
        used.append((s["name"] + ":" + r["rangeName"], ipaddress.ip_network(r["ipCidrRange"])))

print("Ranges already in use:")
for name, net in used:
    print(f"  {net}  ({name})")

new = [("nodes", ipaddress.ip_network(os.environ["NODE_RANGE"].strip())),
       ("pods", ipaddress.ip_network(os.environ["POD_RANGE"].strip())),
       ("services", ipaddress.ip_network(os.environ["SERVICE_RANGE"].strip()))]

bad = False
for i, (label, n) in enumerate(new):
    for name, u in used:
        if n.overlaps(u):
            print(f"Error: {label} range {n} overlaps {u} ({name})"); bad = True
    for label2, m in new[i + 1:]:
        if n.overlaps(m):
            print(f"Error: {label} range {n} overlaps {label2} range {m}"); bad = True
if bad:
    sys.exit(1)
print("No overlaps.")
PY

# 6. Private Google Access (needed for private GKE nodes)
PGA_FLAG=--enable-private-ip-google-access
[[ ${PRIVATE_GOOGLE_ACCESS:-yes} == no ]] && PGA_FLAG=--no-enable-private-ip-google-access

# 7. Create (or just print). Secondary range names are fixed: pods, services
[[ $EXEC == echo ]] && echo "Running in what-if mode. Nothing will be created."
$EXEC gcloud compute networks subnets create "$SUBNET_NAME" \
  --project "$HOST_PROJECT" \
  --network "$NETWORK" \
  --region "$REGION" \
  --range "$NODE_RANGE" \
  --secondary-range "pods=$POD_RANGE,services=$SERVICE_RANGE" \
  "$PGA_FLAG"
