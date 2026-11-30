#!/bin/bash
# Remove ONE host subnet's access from ONE service project. Dry run by default; -x to apply.
EXEC=echo
while getopts :x SWITCH; do [[ $SWITCH == x ]] && unset EXEC; done
err() { echo "Error: $*" >&2; exit 1; }

for v in HOST_PROJECT SERVICE_PROJECT REGION SUBNET_NAME; do
  [[ -z ${!v} ]] && err "$v is required"
done
[[ $HOST_PROJECT == host-prj-singh-lab ]] || err "HOST_PROJECT not allowed"
[[ $SUBNET_NAME =~ ^[a-z][-a-z0-9]*$ ]] || err "bad SUBNET_NAME"
[[ $EXEC == echo ]] && echo "Running in what-if mode. Nothing will be changed."

gcloud compute networks subnets describe "$SUBNET_NAME" --region "$REGION" \
  --project "$HOST_PROJECT" --format="value(name)" >/dev/null || err "subnet not found"
PN=$(gcloud projects describe "$SERVICE_PROJECT" --format="value(projectNumber)") || err "project not found"

# Is the subnet still in use? A failed check stops the run.
NEEDLE="projects/$HOST_PROJECT/regions/$REGION/subnetworks/$SUBNET_NAME\""
IN_USE=0
check() {
  local label="$1"; shift
  local out; out=$("$@" --format=json 2>&1) || err "could not check $label: $out"
  if grep -qF "$NEEDLE" <<< "$out"; then echo "IN USE: $label"; IN_USE=1; else echo "Not used by $label"; fi
}
check "VM instances" gcloud compute instances list --project "$SERVICE_PROJECT"
check "internal IPs" gcloud compute addresses list --project "$SERVICE_PROJECT"
check "load balancers" gcloud compute forwarding-rules list --project "$SERVICE_PROJECT"
API=$(gcloud services list --enabled --project "$SERVICE_PROJECT" \
  --filter="config.name=container.googleapis.com" --format="value(config.name)" 2>&1) \
  || err "could not check the GKE API: $API"
grep -q container <<< "$API" && check "GKE clusters" gcloud container clusters list --project "$SERVICE_PROJECT"
(( IN_USE )) && err "subnet still in use, remove those first"

# Remove the grants on this subnet only
for M in "serviceAccount:${PN}@cloudservices.gserviceaccount.com" \
         "serviceAccount:service-${PN}@container-engine-robot.iam.gserviceaccount.com"; do
  echo "Removing networkUser for $M on $SUBNET_NAME"
  $EXEC gcloud compute networks subnets remove-iam-policy-binding "$SUBNET_NAME" \
    --region "$REGION" --project "$HOST_PROJECT" --member "$M" --role roles/compute.networkUser >/dev/null 2>&1 || true
done
[[ -z $EXEC ]] && gcloud compute networks subnets get-iam-policy "$SUBNET_NAME" \
  --region "$REGION" --project "$HOST_PROJECT" | grep -q "$PN" \
  && err "grant for $PN is still on $SUBNET_NAME"
echo "Done."
