#!/bin/bash
# Stop sharing ONE host subnet with ONE service project (removes that subnet's compute.networkUser grants).
# Other subnets shared with the same project are not touched. Safe to run again (idempotent).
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

# 2. Allowed values
[[ $HOST_PROJECT == host-prj-singh-lab ]] || err "HOST_PROJECT '$HOST_PROJECT' is not allowed"
case "$REGION" in us-east4|us-central1) ;; *) err "REGION must be us-east4 or us-central1" ;; esac
case "$SUBNET_NAME" in
  *[!a-z0-9-]*|"") err "SUBNET_NAME has invalid characters" ;;
esac
case "$SERVICE_PROJECT" in
  *[!a-z0-9-]*|[!a-z]*) err "'$SERVICE_PROJECT' is not a valid project ID" ;;
esac
case "$SUBNET_NAME" in
  gke-subnet|spoke-subnet)
    echo "Warning: '$SUBNET_NAME' is managed by Terraform (~/host). The next 'terraform apply' there will grant access again." ;;
esac

[[ $EXEC == echo ]] && echo "Running in what-if mode. Nothing will be changed."

# 3. The subnet and the service project must exist
gcloud compute networks subnets describe "$SUBNET_NAME" \
  --region "$REGION" --project "$HOST_PROJECT" --format="value(name)" \
  >/dev/null || err "subnet '$SUBNET_NAME' not found in $HOST_PROJECT/$REGION"

PN=$(gcloud projects describe "$SERVICE_PROJECT" --format="value(projectNumber)" 2>/dev/null)
[[ -n $PN ]] || err "service project '$SERVICE_PROJECT' not found or not readable"

MEMBER_CS="serviceAccount:${PN}@cloudservices.gserviceaccount.com"
MEMBER_GKE="serviceAccount:service-${PN}@container-engine-robot.iam.gserviceaccount.com"

# 4. Is the service project still using THIS subnet? (fails closed: a failed read is an error)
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
SVC_OUT=$(gcloud services list --enabled --project "$SERVICE_PROJECT" \
  --filter="config.name=container.googleapis.com" --format="value(config.name)" 2>&1) \
  || err "could not check whether the GKE API is enabled in $SERVICE_PROJECT, so the cluster check cannot run: $SVC_OUT"
if grep -q container <<< "$SVC_OUT"; then
  check "GKE clusters" gcloud container clusters list --project "$SERVICE_PROJECT"
else
  echo "GKE API is not enabled in $SERVICE_PROJECT, so there are no clusters to check"
fi
if (( IN_USE )); then
  echo "Delete or move those resources first, then run this again."
  exit 1
fi

# helper: does file $1 hold a networkUser grant for member $2?
has_binding() {
  F="$1" M="$2" python3 -c '
import json, os
pol = json.load(open(os.environ["F"]))
ok = any(b.get("role") == "roles/compute.networkUser" and os.environ["M"] in b.get("members", [])
         for b in pol.get("bindings", []))
raise SystemExit(0 if ok else 1)'
}

# 5. Remove the grants on THIS subnet only
gcloud compute networks subnets get-iam-policy "$SUBNET_NAME" \
  --region "$REGION" --project "$HOST_PROJECT" --format=json > policy.json \
  || err "could not read the subnet IAM policy"

RC=0
FOUND=0
for M in "$MEMBER_CS" "$MEMBER_GKE"; do
  if has_binding policy.json "$M"; then
    FOUND=1
    echo "Removing roles/compute.networkUser from $M on $SUBNET_NAME"
    $EXEC gcloud compute networks subnets remove-iam-policy-binding "$SUBNET_NAME" \
      --region "$REGION" --project "$HOST_PROJECT" \
      --member "$M" --role roles/compute.networkUser >/dev/null || RC=1
  else
    echo "No grant for $M on $SUBNET_NAME (already removed)"
  fi
done
(( FOUND )) || echo "Nothing to remove: $SERVICE_PROJECT already has no access to $SUBNET_NAME. (Re-running is safe.)"

# 6. In real mode, read the policy again to prove the grants are gone
if [[ -z $EXEC ]] && (( FOUND )); then
  gcloud compute networks subnets get-iam-policy "$SUBNET_NAME" \
    --region "$REGION" --project "$HOST_PROJECT" --format=json > after.json \
    || err "could not re-read the subnet IAM policy"
  for M in "$MEMBER_CS" "$MEMBER_GKE"; do
    if has_binding after.json "$M"; then
      echo "Error: grant for $M is still present on $SUBNET_NAME" >&2; RC=1
    fi
  done
  (( RC == 0 )) && echo "Verified: $SERVICE_PROJECT no longer has access to $SUBNET_NAME."
fi

# 7. Warn if access also comes from a project-level grant (removing the subnet grant would not stop that)
if gcloud projects get-iam-policy "$HOST_PROJECT" --format=json > hostpol.json 2>/dev/null; then
  for M in "$MEMBER_CS" "$MEMBER_GKE"; do
    if has_binding hostpol.json "$M"; then
      echo "Warning: $M also has roles/compute.networkUser on the whole host project, so it can still use $SUBNET_NAME."
    fi
  done
else
  echo "Note: could not read the host project IAM policy, so project-wide grants were not checked."
fi

# 8. Show what the service project can still use (proves other subnets are untouched)
echo "----------------------------------------------"
echo "Other subnets $SERVICE_PROJECT can still use in $HOST_PROJECT:"
if gcloud compute networks subnets list --project "$HOST_PROJECT" --format=json > allsubnets.json 2>/dev/null; then
  KEPT=0
  while IFS=' ' read -r NAME REG; do
    [[ -z $NAME || $NAME == "$SUBNET_NAME" ]] && continue
    if gcloud compute networks subnets get-iam-policy "$NAME" --region "$REG" \
         --project "$HOST_PROJECT" --format=json > other.json 2>/dev/null; then
      if has_binding other.json "$MEMBER_CS" || has_binding other.json "$MEMBER_GKE"; then
        echo "  $NAME ($REG)"; KEPT=1
      fi
    fi
  done < <(python3 -c '
import json
for s in json.load(open("allsubnets.json")):
    print(s["name"], s["region"].rsplit("/", 1)[-1])')
  (( KEPT )) || echo "  (none)"
else
  echo "  (could not list subnets)"
fi
echo "The project stays attached to $HOST_PROJECT."
rm -f policy.json after.json hostpol.json allsubnets.json other.json
exit $RC
