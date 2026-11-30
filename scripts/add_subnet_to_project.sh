#!/bin/bash
# Share a host-project subnet with one or more service projects.
# Dry run by default; pass -x to really make the changes.
EXEC=echo
while getopts :hx SWITCH; do
  case $SWITCH in
    x) unset EXEC ;;
    h) echo "Usage: $0 [-x]   (without -x it is a dry run)"; exit 0 ;;
    *) echo "Invalid switch"; exit 1 ;;
  esac
done

err() { echo "Error: $*" >&2; exit 1; }
GKE_ACCESS=${GKE_ACCESS:-yes}
ATTACH_IF_MISSING=${ATTACH_IF_MISSING:-no}

# 1. Required inputs
for v in HOST_PROJECT SERVICE_PROJECTS REGION SUBNET_NAME; do
  [[ -z ${!v} ]] && err "$v is required"
done

# 2. Allowed values
[[ $HOST_PROJECT == host-prj-singh-lab ]] || err "HOST_PROJECT '$HOST_PROJECT' is not allowed"
case "$REGION" in us-east4|us-central1) ;; *) err "REGION must be us-east4 or us-central1" ;; esac
case "$SUBNET_NAME" in
  *[!a-z0-9-]*|"") err "SUBNET_NAME has invalid characters" ;;
esac

echo "Note: this needs the service project ATTACHED to the host (Shared VPC). VPC peering is not involved."
[[ $EXEC == echo ]] && echo "Running in what-if mode. Nothing will be changed."

# 3. The subnet must exist in the host project (read-only)
gcloud compute networks subnets describe "$SUBNET_NAME" \
  --region "$REGION" --project "$HOST_PROJECT" --format="value(name)" \
  >/dev/null || err "subnet '$SUBNET_NAME' not found in $HOST_PROJECT/$REGION"
echo "Subnet OK: projects/$HOST_PROJECT/regions/$REGION/subnetworks/$SUBNET_NAME"

# 4. Which projects are already attached to the host?
gcloud compute shared-vpc associated-projects list "$HOST_PROJECT" \
  --project "$HOST_PROJECT" --format=json > attached.json \
  || err "could not list attached projects (is $HOST_PROJECT a Shared VPC host?)"

# 5. Current IAM policy on the subnet
gcloud compute networks subnets get-iam-policy "$SUBNET_NAME" \
  --region "$REGION" --project "$HOST_PROJECT" --format=json > policy.json \
  || err "could not read the subnet IAM policy"

is_attached() {
  P="$1" python3 -c '
import json, os
data = json.load(open("attached.json"))
raise SystemExit(0 if any(r.get("id") == os.environ["P"] for r in data) else 1)'
}
has_binding() {
  M="$1" python3 -c '
import json, os
pol = json.load(open("policy.json"))
ok = any(b.get("role") == "roles/compute.networkUser" and os.environ["M"] in b.get("members", [])
         for b in pol.get("bindings", []))
raise SystemExit(0 if ok else 1)'
}

RC=0
IFS=',' read -ra PROJECTS <<< "$SERVICE_PROJECTS"
for RAW in "${PROJECTS[@]}"; do
  P="${RAW// /}"
  [[ -z $P ]] && continue
  echo "=============================================="
  echo "Service project: $P"
  echo "=============================================="

  case "$P" in
    *[!a-z0-9-]*|[!a-z]*) echo "Error: '$P' is not a valid project ID"; RC=1; continue ;;
  esac

  PN=$(gcloud projects describe "$P" --format="value(projectNumber)" 2>/dev/null)
  if [[ -z $PN ]]; then echo "Error: project '$P' not found or not readable"; RC=1; continue; fi

  # 6. Attached to the host?
  if is_attached "$P"; then
    echo "Attached to $HOST_PROJECT: yes"
  elif [[ $ATTACH_IF_MISSING == yes ]]; then
    echo "Attached to $HOST_PROJECT: NO -> will attach"
    $EXEC gcloud compute shared-vpc associated-projects add "$P" --host-project "$HOST_PROJECT" || RC=1
  else
    echo "Error: $P is NOT attached to $HOST_PROJECT. Re-run with ATTACH_IF_MISSING=yes, or attach it first."
    RC=1; continue
  fi

  # 7. Who needs access to the subnet
  MEMBERS=("serviceAccount:${PN}@cloudservices.gserviceaccount.com")
  if [[ $GKE_ACCESS == yes ]]; then
    SVC_OUT=$(gcloud services list --enabled --project "$P" \
      --filter="config.name=container.googleapis.com" --format="value(config.name)" 2>&1) \
      || { echo "Error: could not check whether the GKE API is enabled in $P: $SVC_OUT"; RC=1; continue; }
    if grep -q container <<< "$SVC_OUT"; then
      MEMBERS+=("serviceAccount:service-${PN}@container-engine-robot.iam.gserviceaccount.com")
    else
      echo "Warning: GKE API is not enabled in $P, so the GKE service account does not exist yet. Enable it and run this again."
    fi
  fi

  for M in "${MEMBERS[@]}"; do
    if has_binding "$M"; then
      echo "Already allowed: $M"
    else
      echo "Granting roles/compute.networkUser to $M"
      $EXEC gcloud compute networks subnets add-iam-policy-binding "$SUBNET_NAME" \
        --region "$REGION" --project "$HOST_PROJECT" \
        --member "$M" --role roles/compute.networkUser >/dev/null || RC=1
    fi
  done
done
rm -f attached.json policy.json
exit $RC
