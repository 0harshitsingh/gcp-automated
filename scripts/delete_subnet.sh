#!/bin/bash
# Delete a subnet from the host project. Refuses if any service project is still granted access.
# Dry run by default; pass -x to really delete.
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
for v in HOST_PROJECT REGION SUBNET_NAME; do
  [[ -z ${!v} ]] && err "$v is required"
done

# 2. Allowed values and protected subnets (managed by Terraform in ~/host)
[[ $HOST_PROJECT == host-prj-singh-lab ]] || err "HOST_PROJECT '$HOST_PROJECT' is not allowed"
case "$REGION" in us-east4|us-central1) ;; *) err "REGION must be us-east4 or us-central1" ;; esac
case "$SUBNET_NAME" in
  *[!a-z0-9-]*|"") err "SUBNET_NAME has invalid characters" ;;
  gke-subnet|spoke-subnet) err "'$SUBNET_NAME' is managed by Terraform and is protected" ;;
esac

[[ $EXEC == echo ]] && echo "Running in what-if mode. Nothing will be deleted."

# 3. The subnet must exist; show what it is
gcloud compute networks subnets describe "$SUBNET_NAME" \
  --region "$REGION" --project "$HOST_PROJECT" --format=json > subnet.json \
  || err "subnet '$SUBNET_NAME' not found in $HOST_PROJECT/$REGION"
CIDR=$(python3 -c 'import json; print(json.load(open("subnet.json"))["ipCidrRange"])')
echo "Subnet: $SUBNET_NAME  range: $CIDR"
python3 - <<'PY'
import json
for r in json.load(open("subnet.json")).get("secondaryIpRanges", []):
    print(f"  secondary: {r['rangeName']}  {r['ipCidrRange']}")
PY

# 4. Is any service project still allowed to use it?
gcloud compute networks subnets get-iam-policy "$SUBNET_NAME" \
  --region "$REGION" --project "$HOST_PROJECT" --format=json > policy.json \
  || err "could not read the subnet IAM policy"
LEFT=$(python3 - <<'PY'
import json
pol = json.load(open("policy.json"))
for b in pol.get("bindings", []):
    if b.get("role") == "roles/compute.networkUser":
        for m in b.get("members", []):
            if m.startswith("serviceAccount:"):
                print(m)
PY
)
if [[ -n $LEFT ]]; then
  echo "Still shared with:"
  echo "$LEFT" | sed 's/^/  /'
  err "run the Deallocate Subnet workflow for each service project first"
fi
echo "No service project has access any more."

# 5. Information only: firewall rules that mention this range
echo "Firewall rules that mention $CIDR (review after deleting):"
gcloud compute firewall-rules list --project "$HOST_PROJECT" \
  --filter="sourceRanges:$CIDR OR destinationRanges:$CIDR" --format="value(name)" | sed 's/^/  /'

# 6. Delete (GCP itself also refuses if a resource still uses the subnet)
$EXEC gcloud compute networks subnets delete "$SUBNET_NAME" \
  --project "$HOST_PROJECT" --region "$REGION" --quiet
rm -f subnet.json policy.json
