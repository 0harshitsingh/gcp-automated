#!/bin/bash
# Create a subnet in the shared VPC. Dry run by default; -x really creates it.
EXEC=echo
while getopts :hx SWITCH; do
  case $SWITCH in
    x) unset EXEC ;;
    h) echo "Usage: $0 [-x]   (without -x it is a dry run)"; exit 0 ;;
    *) echo "Invalid switch"; exit 1 ;;
  esac
done

err() { echo "Error: $*" >&2; exit 1; }

# 1. Required inputs
for v in HOST_PROJECT NETWORK SUBNET_NAME REGION IP_RANGE; do
  [[ -z ${!v} ]] && err "$v is required"
done

# 2. Allowed host, network and region
case "$HOST_PROJECT/$NETWORK" in
  host-prj-singh-lab/shared-vpc) ;;
  *) err "NETWORK '$NETWORK' is not allowed for '$HOST_PROJECT'" ;;
esac
case "$REGION" in us-east4|us-central1) ;; *) err "REGION must be us-east4 or us-central1" ;; esac

# 3. Format checks
CIDR_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'
NAME_RE='^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$'
[[ $SUBNET_NAME =~ $NAME_RE ]] || err "bad subnet name '$SUBNET_NAME'"
[[ $IP_RANGE =~ $CIDR_RE ]] || err "IP_RANGE must look like 10.30.0.0/24"

# 4. Optional secondary ranges, e.g. pods:10.31.0.0/16,services:10.32.0.0/20
SEC_FLAG=()
SEC_CIDRS=""
SECONDARY_RANGES="${SECONDARY_RANGES// /}"
if [[ -n $SECONDARY_RANGES ]]; then
  IFS=',' read -ra items <<< "$SECONDARY_RANGES"
  for item in "${items[@]}"; do
    name="${item%%:*}"; cidr="${item#*:}"
    [[ $name =~ $NAME_RE ]] || err "bad secondary range name '$name'"
    [[ $cidr =~ $CIDR_RE ]] || err "bad secondary CIDR '$cidr' (use name:cidr)"
    SEC_CIDRS="${SEC_CIDRS:+$SEC_CIDRS,}$cidr"
  done
  SEC_FLAG=(--secondary-range="${SECONDARY_RANGES//:/=}")
fi

# 5. Overlap check against everything already in the network (read-only, runs in dry run too)
echo "Checking for overlaps in $NETWORK..."
gcloud compute networks subnets list --network "$NETWORK" \
  --project "$HOST_PROJECT" --format=json > existing.json || err "could not list subnets"

export NEW_RANGES="$IP_RANGE${SEC_CIDRS:+,$SEC_CIDRS}"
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

try:
    new = [ipaddress.ip_network(c) for c in os.environ["NEW_RANGES"].split(",")]
except ValueError as e:
    print(f"Error: {e}"); sys.exit(1)

bad = False
for i, n in enumerate(new):
    for name, u in used:
        if n.overlaps(u):
            print(f"Error: {n} overlaps {u} ({name})"); bad = True
    for m in new[i + 1:]:
        if n.overlaps(m):
            print(f"Error: new ranges {n} and {m} overlap each other"); bad = True
if bad:
    sys.exit(1)
print("No overlaps.")
PY

# 6. Private Google Access
PGA_FLAG=--enable-private-ip-google-access
[[ ${PRIVATE_GOOGLE_ACCESS:-yes} == no ]] && PGA_FLAG=--no-enable-private-ip-google-access

# 7. Create (or just print)
[[ $EXEC == echo ]] && echo "Running in what-if mode. Nothing will be created."
$EXEC gcloud compute networks subnets create "$SUBNET_NAME" \
  --project "$HOST_PROJECT" \
  --network "$NETWORK" \
  --region "$REGION" \
  --range "$IP_RANGE" \
  "${SEC_FLAG[@]}" \
  "$PGA_FLAG"
