#!/bin/bash
# Read-only checks before creating a GKE cluster. Reports every problem, then fails if any.
FAIL=0
ok()   { echo "  OK   $*"; }
bad()  { echo "  FAIL $*"; FAIL=1; }
warn() { echo "  WARN $*"; }

for v in GCP_PROJECT_ID CLUSTER_NAME ZONE HOST_PROJECT NODES_SUBNET MASTER_CIDR NODE_COUNT; do
  [[ -z ${!v} ]] && { echo "Error: $v is required" >&2; exit 1; }
done
NETWORK=${NETWORK:-shared-vpc}
REGION="${ZONE%-*}"
NODE_SA="gke-nodes@${GCP_PROJECT_ID}.iam.gserviceaccount.com"

# does JSON policy file $1 grant role $2 to member $3 ?
has_binding() {
  F="$1" R="$2" M="$3" python3 -c '
import json, os
pol = json.load(open(os.environ["F"]))
ok = any(b.get("role") == os.environ["R"] and os.environ["M"] in b.get("members", [])
         for b in pol.get("bindings", []))
raise SystemExit(0 if ok else 1)'
}

echo "1. Inputs"
python3 - <<'PY' && ok "inputs look valid" || bad "inputs are not valid (see above)"
import ipaddress, os, re, sys
errs = []
name = os.environ["CLUSTER_NAME"]
if not re.fullmatch(r"[-a-z0-9]{0,38}[a-z0-9]?", name):
    errs.append(f"CLUSTER_NAME '{name}': lowercase letters, digits and hyphens, start with a letter, max 40 chars")
if name == "lab-gke":
    errs.append("'lab-gke' is managed by Terraform in ~/spoke; pick another name")
try:
    n = ipaddress.ip_network(os.environ["MASTER_CIDR"].strip())
    if n.version != 4 or n.prefixlen != 28:
        errs.append("MASTER_CIDR must be an IPv4 /28")
except ValueError as e:
    errs.append(f"MASTER_CIDR is invalid: {e}")
if os.environ["NODE_COUNT"] not in ("1", "2", "3"):
    errs.append("NODE_COUNT must be 1, 2 or 3")
if os.environ["GCP_PROJECT_ID"] != "service-prj-singh-lab" or os.environ["HOST_PROJECT"] != "host-prj-singh-lab":
    errs.append("only service-prj-singh-lab with host-prj-singh-lab is allowed in this lab")
for e in errs:
    print("       " + e)
sys.exit(1 if errs else 0)
PY

echo "2. Subnet $NODES_SUBNET in $HOST_PROJECT / $REGION"
if OUT=$(gcloud compute networks subnets describe "$NODES_SUBNET" --region "$REGION" \
        --project "$HOST_PROJECT" --format=json 2>&1); then
  echo "$OUT" > subnet.json
  python3 - <<'PY' && ok "subnet exists with secondary ranges 'pods' and 'services'" || bad "subnet is missing secondary ranges"
import json, sys
have = {r["rangeName"] for r in json.load(open("subnet.json")).get("secondaryIpRanges", [])}
missing = {"pods", "services"} - have
if missing:
    print("       missing secondary ranges named: " + ", ".join(sorted(missing)))
    print("       found: " + (", ".join(sorted(have)) or "none"))
    sys.exit(1)
PY
else
  bad "subnet not found or not readable: $OUT"
fi

echo "3. Service project attached to the host"
if OUT=$(gcloud compute shared-vpc associated-projects list "$HOST_PROJECT" --project "$HOST_PROJECT" --format=json 2>&1); then
  if grep -q "\"$GCP_PROJECT_ID\"" <<< "$OUT"; then ok "$GCP_PROJECT_ID is attached to $HOST_PROJECT"
  else bad "$GCP_PROJECT_ID is not attached to $HOST_PROJECT"; fi
else
  bad "could not list attached projects: $OUT"
fi

echo "4. GKE API in $GCP_PROJECT_ID"
API_OK=0
PN=$(gcloud projects describe "$GCP_PROJECT_ID" --format="value(projectNumber)" 2>/dev/null)
if OUT=$(gcloud services list --enabled --project "$GCP_PROJECT_ID" \
        --filter="config.name=container.googleapis.com" --format="value(config.name)" 2>&1); then
  if grep -q container <<< "$OUT"; then ok "container.googleapis.com is enabled"; API_OK=1
  else bad "container.googleapis.com is not enabled"; fi
else
  bad "could not check the GKE API: $OUT"
fi
[[ -n $PN ]] || bad "could not read the project number of $GCP_PROJECT_ID"

echo "5. Node service account"
if gcloud iam service-accounts describe "$NODE_SA" --project "$GCP_PROJECT_ID" --format="value(email)" >/dev/null 2>&1; then
  ok "$NODE_SA exists"
else
  bad "$NODE_SA not found (or not readable)"
fi

echo "6. Existing clusters in $GCP_PROJECT_ID"
if (( API_OK )); then
  if OUT=$(gcloud container clusters list --project "$GCP_PROJECT_ID" --format=json 2>&1); then
    echo "$OUT" > clusters.json
    python3 - <<'PY' && ok "name is free and no other cluster uses this subnet" || bad "cluster conflict"
import json, os, sys
errs = []
for c in json.load(open("clusters.json")):
    if c.get("name") == os.environ["CLUSTER_NAME"]:
        errs.append(f"a cluster named '{c['name']}' already exists in this project")
    sub = c.get("subnetwork") or c.get("networkConfig", {}).get("subnetwork") or ""
    if sub.rsplit("/", 1)[-1] == os.environ["NODES_SUBNET"]:
        errs.append(f"cluster '{c.get('name')}' already uses subnet {os.environ['NODES_SUBNET']}; "
                    "a Services range cannot be shared, so create another GKE subnet for this cluster")
for e in errs:
    print("       " + e)
sys.exit(1 if errs else 0)
PY
  else
    bad "could not list clusters: $OUT"
  fi
else
  warn "skipped (GKE API is not available)"
fi

echo "7. Subnet access for the service project"
if [[ -n $PN ]]; then
  if OUT=$(gcloud compute networks subnets get-iam-policy "$NODES_SUBNET" --region "$REGION" \
          --project "$HOST_PROJECT" --format=json 2>&1); then
    echo "$OUT" > subpolicy.json
    for M in "serviceAccount:service-${PN}@container-engine-robot.iam.gserviceaccount.com" \
             "serviceAccount:${PN}@cloudservices.gserviceaccount.com"; do
      if has_binding subpolicy.json roles/compute.networkUser "$M"; then ok "networkUser: $M"
      else bad "no networkUser on $NODES_SUBNET for $M (run the 'Add Subnet to Service Project' workflow)"; fi
    done
  else
    bad "could not read the subnet IAM policy: $OUT"
  fi
fi

echo "8. GKE service agent on the host project"
if [[ -n $PN ]]; then
  if OUT=$(gcloud projects get-iam-policy "$HOST_PROJECT" --format=json 2>&1); then
    echo "$OUT" > hostpolicy.json
    if has_binding hostpolicy.json roles/container.hostServiceAgentUser \
         "serviceAccount:service-${PN}@container-engine-robot.iam.gserviceaccount.com"; then
      ok "container.hostServiceAgentUser is granted"
    else
      bad "missing roles/container.hostServiceAgentUser on $HOST_PROJECT for the GKE service agent"
    fi
  else
    warn "could not read the host project IAM policy, so this check was skipped"
  fi
fi

echo "9. Control-plane range $MASTER_CIDR does not overlap any host subnet"
if OUT=$(gcloud compute networks subnets list --project "$HOST_PROJECT" --format=json 2>&1); then
  echo "$OUT" > allsubnets.json
  python3 - <<'PY' && ok "no overlap" || bad "control-plane range overlaps"
import ipaddress, json, os, sys
try:
    m = ipaddress.ip_network(os.environ["MASTER_CIDR"].strip())
except ValueError:
    sys.exit(0)   # already reported in check 1
bad = False
for s in json.load(open("allsubnets.json")):
    rngs = [(s["name"], s["ipCidrRange"])] + \
           [(s["name"] + ":" + r["rangeName"], r["ipCidrRange"]) for r in s.get("secondaryIpRanges", [])]
    for label, cidr in rngs:
        if m.overlaps(ipaddress.ip_network(cidr)):
            print(f"       {m} overlaps {cidr} ({label})")
            bad = True
sys.exit(1 if bad else 0)
PY
else
  bad "could not list host subnets: $OUT"
fi

rm -f subnet.json clusters.json subpolicy.json hostpolicy.json allsubnets.json
echo "----------------------------------------------"
if (( FAIL )); then echo "Preflight FAILED. Fix the lines marked FAIL, then run again."; exit 1; fi
echo "Preflight passed: $CLUSTER_NAME can be created in $GCP_PROJECT_ID on $NODES_SUBNET."
