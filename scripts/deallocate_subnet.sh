#!/bin/bash
# Stop sharing a host subnet with a service project (removes the compute.networkUser grants).
# Refuses if the service project is still using the subnet.
# Dry run by default; pass -x to really remove the grants.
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
for v in HOST_PROJECT SERVICE_PROJECT REGION SUBNET_NAME; do
  [[ -z ${!v} ]] && err "$v is required"
done

# 2. Allowed values and protected subnets (these two are managed by Terraform in ~/host)
[[ $HOST_PROJECT == host-prj-singh-lab ]] || err "HOST_PROJECT '$HOST_PROJECT' is not allowed"
case "$REGION" in us-east4|us-central1) ;; *) err "REGION must be us-east4 or us-central1" ;; esac
case "$SUBNET_NAME" in
  *[!a-z0-9-]*|"") err "SUBNET_NAME has invalid characters" ;;
  gke-subnet|spoke-subnet) err "'$SUBNET_NAME' is managed by Terraform and is protected" ;;
esac
case "$SERVICE_PROJECT" in
  *[!a-z0-9-]*|[!a-z]*) err "'$SERVICE_PROJECT' is not a valid project ID" ;;
esac

[[ $EXEC == echo ]] && echo "Running in what-if mode. Nothing will be changed."

# 3. The subnet must exist
gcloud compute networks subnets describe "$SUBNET_NAME" \
  --region "$REGION" --project "$HOST_PROJECT" --format="value(name)" \
  >/dev/null || err "subnet '$SUBNET_NAME' not found in $HOST_PROJECT/$REGION"

PN=$(gcloud projects describe "$SERVICE_PROJECT" --format="value(projectNumber)" 2>/dev/null)
[[ -n $PN ]] || err "service project '$SERVICE_PROJECT' not found or not readable"

# 4. Is the service project still using the subnet? (fails closed: a failed read is an error)
NEEDLE="projects/$HOST_PROJECT/regions/$REGION/subnetworks/$SUBNET_NAME\""
IN_USE=0
check() {   # $1 = label, rest = gcloud list command
  local label="$1"; shift
  local out
  out=$("$@" --format=json 2>&1) || err "could not check $label in $SERVICE_PROJECT: $out"
  if grep -qF "$NEEDLE" <<< "$out"; then
    echo "IN USE: $label in $SERVICE_PROJECT still use $SUBNET_NAME"
    IN_USE=1
  else
    echo "Not used by $label"
  fi
}
echo "Checking whether $SERVICE_PROJECT still uses $SUBNET_NAME..."
check "VM instances"   gcloud compute instances list --project "$SERVICE_PROJECT"
check "internal IPs"   gcloud compute addresses list --project "$SERVICE_PROJECT"
check "forwarding rules (load balancers)" gcloud compute forwarding-rules list --project "$SERVICE_PROJECT"
if gcloud services list --enabled --project "$SERVICE_PROJECT" \
     --filter="config.name=container.googleapis.com" --format="value(config.name)" | grep -q container; then
  check "GKE clusters" gcloud container clusters list --project "$SERVICE_PROJECT"
else
  echo "GKE API not enabled in $SERVICE_PROJECT, skipping cluster check"
fi
if (( IN_USE )); then
  echo "Delete or move those resources first, then run this again."
  exit 1
fi

# 5. Remove the grants
gcloud compute networks subnets get-iam-policy "$SUBNET_NAME" \
  --region "$REGION" --project "$HOST_PROJECT" --format=json > policy.json \
  || err "could not read the subnet IAM policy"

has_binding() {
  M="$1" python3 -c '
import json, os
pol = json.load(open("policy.json"))
ok = any(b.get("role") == "roles/compute.networkUser" and os.environ["M"] in b.get("members", [])
         for b in pol.get("bindings", []))
raise SystemExit(0 if ok else 1)'
}

RC=0
FOUND=0
for M in "serviceAccount:${PN}@cloudservices.gserviceaccount.com" \
         "serviceAccount:service-${PN}@container-engine-robot.iam.gserviceaccount.com"; do
  if has_binding "$M"; then
    FOUND=1
    echo "Removing roles/compute.networkUser from $M"
    $EXEC gcloud compute networks subnets remove-iam-policy-binding "$SUBNET_NAME" \
      --region "$REGION" --project "$HOST_PROJECT" \
      --member "$M" --role roles/compute.networkUser >/dev/null || RC=1
  else
    echo "No grant for $M (already removed)"
  fi
done
(( FOUND )) || echo "Nothing to remove: $SERVICE_PROJECT already has no access to $SUBNET_NAME."
echo "The project stays attached to $HOST_PROJECT; other subnets are not affected."
rm -f policy.json
exit $RC
