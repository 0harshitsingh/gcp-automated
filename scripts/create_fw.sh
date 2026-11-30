#!/bin/bash
# Create a firewall rule. Dry run by default; pass -x to really create it.
# Inputs come from environment variables set by the workflow.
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
for v in HOST_PROJECT NETWORK FW_RULE_NAME DIRECTION; do
  [[ -z ${!v} ]] && err "$v is required"
done

# 2. Allowed host + network pair
case "$HOST_PROJECT/$NETWORK" in
  host-prj-singh-lab/shared-vpc) ;;
  *) err "NETWORK '$NETWORK' is not allowed for '$HOST_PROJECT'" ;;
esac

# 3. Clean up values
DIRECTION=$(echo "$DIRECTION" | tr '[:upper:]' '[:lower:]')
PROTOCOL=$(echo "${PROTOCOL:-tcp}" | tr '[:upper:]' '[:lower:]')
PRIORITY=${PRIORITY:-1000}

case "$DIRECTION" in ingress|egress) ;; *) err "DIRECTION must be ingress or egress" ;; esac
case "$PROTOCOL" in tcp|udp|icmp|all) ;; *) err "PROTOCOL must be tcp, udp, icmp or all" ;; esac
[[ $PRIORITY =~ ^[0-9]+$ ]] && (( PRIORITY <= 65535 )) || err "PRIORITY must be 0-65535"

# Trim spaces and turn a bare IP into /32
normalize() {
  local out="" part
  IFS=',' read -ra parts <<< "$1"
  for part in "${parts[@]}"; do
    part="${part// /}"
    [[ -z $part ]] && continue
    [[ $part == */* ]] || part="$part/32"
    out="${out:+$out,}$part"
  done
  echo "$out"
}

# 4. Build the --rules value, e.g. tcp:443,tcp:8000-8006
RULES="$PROTOCOL"
if [[ $PROTOCOL == tcp || $PROTOCOL == udp ]] && [[ -n ${PORTS// /} ]]; then
  RULES=""
  IFS=',' read -ra ports <<< "$PORTS"
  for p in "${ports[@]}"; do
    p="${p// /}"
    [[ -z $p ]] && continue
    RULES="${RULES:+$RULES,}$PROTOCOL:$p"
  done
fi

# 5. Source or destination ranges
if [[ $DIRECTION == ingress ]]; then
  [[ -z ${SOURCE_RANGES// /} ]] && err "SOURCE_RANGES is required for ingress"
  RANGE_FLAG="--source-ranges=$(normalize "$SOURCE_RANGES")"
else
  [[ -z ${DESTINATION_RANGES// /} ]] && err "DESTINATION_RANGES is required for egress"
  RANGE_FLAG="--destination-ranges=$(normalize "$DESTINATION_RANGES")"
fi

# 6. Optional target tags (blank = all instances)
TAG_FLAG=()
[[ -n ${TARGET_TAGS// /} ]] && TAG_FLAG=(--target-tags="${TARGET_TAGS// /}")

# 7. Read-only check, runs in dry run too: does the network exist?
echo "Checking that network $NETWORK exists in $HOST_PROJECT..."
gcloud compute networks describe "$NETWORK" --project "$HOST_PROJECT" \
  --format="value(name)" || err "network not found"

# 8. Create (or just print)
[[ $EXEC == echo ]] && echo "Running in what-if mode. Nothing will be created."
$EXEC gcloud compute firewall-rules create "$FW_RULE_NAME" \
  --project "$HOST_PROJECT" \
  --network "$NETWORK" \
  --direction "$DIRECTION" \
  --action allow \
  --rules "$RULES" \
  --priority "$PRIORITY" \
  "$RANGE_FLAG" \
  "${TAG_FLAG[@]}" \
  --enable-logging
