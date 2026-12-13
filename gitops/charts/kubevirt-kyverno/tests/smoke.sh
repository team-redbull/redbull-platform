#!/usr/bin/env bash
# kubevirt-kyverno smoke test — REAL deletes and edits, for a lab/prep cluster only.
#
# Needs: the chart installed with global.action=Deny, NAD namespaces including $NS,
# cluster-admin (it impersonates the automation identities with --as), oc, jq.
# Creates its own namespace and objects and deletes them all; it touches nothing else
# except a dry-run delete of the OVN default NAD (to prove it is out of scope).
#
#   WORKER_SAS="system:serviceaccount:redbull-workflows:vm-lifecycle-worker" \
#   REDFISH_SA="system:serviceaccount:kubevirt-redfish:kubevirt-redfish" \
#   GITOPS_SA="system:serviceaccount:openshift-gitops:openshift-gitops-argocd-application-controller" \
#   tests/smoke.sh
#
# Bash 3.2 compatible (macOS).
set -u

NS=${NS:-kubevirt-kyverno-test}
WORKER_SAS=${WORKER_SAS:-system:serviceaccount:redbull-workflows:vm-lifecycle-worker}
REDFISH_SA=${REDFISH_SA:-system:serviceaccount:kubevirt-redfish:kubevirt-redfish}
GITOPS_SA=${GITOPS_SA:-}
DEL=${DEL_LABEL:-redbull.io/allow-deletion}
EDIT=${EDIT_LABEL:-redbull.io/allow-edit}
CREATED_BY=${CREATED_BY_LABEL:-redbull.io/created-by}
IMAGE=${IMAGE:-quay.io/kubevirt/cirros-container-disk-demo:latest}
NNCP_NODE=${NNCP_NODE:-}            # a worker node name; empty skips the NNCP rows
TAG='[kubevirt-kyverno]'
EVICT=$(mktemp)

pass=0; fail=0; failed=""
say()  { printf '\n== %s\n' "$*"; }
ok()   { pass=$((pass+1)); printf '  PASS  %s\n' "$1"; }
bad()  { fail=$((fail+1)); failed="$failed\n  - $1"; printf '  FAIL  %s\n%s\n' "$1" "$(printf '%s' "$2" | sed 's/^/        /' | head -5)"; }

# expect_deny "<description>" cmd...   : must fail with our message
expect_deny() {
  local d=$1; shift; local out
  if out=$("$@" 2>&1); then bad "$d (was allowed)" "$out"
  elif printf '%s' "$out" | grep -qF "$TAG"; then ok "$d"
  else bad "$d (failed, but not by kubevirt-kyverno)" "$out"; fi
}
# expect_allow "<description>" cmd...  : must succeed
expect_allow() {
  local d=$1; shift; local out
  if out=$("$@" 2>&1); then ok "$d"; else bad "$d" "$out"; fi
}
# expect_not_ours "<description>" cmd... : may fail for other reasons, but never by us
expect_not_ours() {
  local d=$1; shift; local out
  out=$("$@" 2>&1)
  if printf '%s' "$out" | grep -qF "$TAG"; then bad "$d (blocked by kubevirt-kyverno)" "$out"; else ok "$d"; fi
}
wait_for() { # wait_for <seconds> cmd...
  local t=$1; shift; local i=0
  while ! "$@" >/dev/null 2>&1; do i=$((i+3)); [ $i -ge "$t" ] && return 1; sleep 3; done
}
gone() { ! oc get "$@" >/dev/null 2>&1; }
# nmstate refuses spec changes while an NNCP is still being applied.
nncp_settled() { wait_for 240 sh -c "oc get nncp $1 -o jsonpath='{.status.conditions[?(@.type==\"Progressing\")].status}' | grep -q False"; }

vm() { # vm <name> <runStrategy> <created-by: yes|no> [with-dv]
  local labels="redfish-enabled: \"true\""
  [ "$3" = yes ] && labels="$labels
    $CREATED_BY: smoke-run"
  local dvt="" vols="- name: rootdisk
          containerDisk:
            image: $IMAGE"
  if [ "${4:-}" = with-dv ]; then
    dvt="dataVolumeTemplates:
    - metadata:
        name: $1-root
      spec:
        source:
          blank: {}
        storage:
          resources:
            requests:
              storage: 1Gi"
    vols="- name: rootdisk
          dataVolume:
            name: $1-root"
  fi
  oc apply -n "$NS" -f - <<EOF
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: $1
  labels:
    $labels
spec:
  runStrategy: $2
  $dvt
  template:
    metadata:
      labels:
        kubevirt.io/vm: $1
    spec:
      domain:
        devices:
          disks:
            - name: rootdisk
              disk: {bus: virtio}
        resources:
          requests:
            memory: 128Mi
      volumes:
        $vols
EOF
}

# ─── setup ──────────────────────────────────────────────────────────────────────
say "setup ($NS)"
oc get ns "$NS" >/dev/null 2>&1 || oc create ns "$NS" >/dev/null
vm vm-wf     Halted yes with-dv >/dev/null
vm vm-noid   Halted no          >/dev/null
vm vm-edit   Halted yes         >/dev/null
vm vm-run    Always yes         >/dev/null
USABLE_SAS=""
for sa in $WORKER_SAS; do
  if [ "$(oc auth can-i delete virtualmachines.kubevirt.io -n "$NS" --as="$sa" 2>/dev/null)" = yes ]; then
    USABLE_SAS="$USABLE_SAS $sa"; vm "vm-del-${sa##*:}" Halted yes >/dev/null
  else
    echo "  SKIP  $sa: RBAC does not let it delete VMs here, so it cannot be tested"
  fi
done
USABLE_SAS=${USABLE_SAS# }
[ -n "$USABLE_SAS" ] || { echo "no workflow SA in WORKER_SAS may delete VMs in $NS"; exit 2; }
for p in pvc-unused pvc-iso; do
  oc apply -n "$NS" -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $p}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 1Gi}}
EOF
done
oc apply -n "$NS" -f - >/dev/null <<'EOF'
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata: {name: kvk-test-net}
spec:
  config: '{"cniVersion":"0.3.1","name":"kvk-test-net","type":"bridge","bridge":"kvk-test-br","ipam":{}}'
EOF
if [ -n "$NNCP_NODE" ]; then
  oc apply -f - >/dev/null <<EOF
apiVersion: nmstate.io/v1
kind: NodeNetworkConfigurationPolicy
metadata: {name: kvk-test-br}
spec:
  nodeSelector: {kubernetes.io/hostname: $NNCP_NODE}
  desiredState:
    interfaces:
      - name: kvk-test-br
        description: kubevirt-kyverno smoke test, portless
        type: linux-bridge
        state: up
        ipv4: {enabled: false}
        ipv6: {enabled: false}
        bridge: {options: {stp: {enabled: false}}, port: []}
EOF
fi
wait_for 240 sh -c "oc get vmi -n $NS vm-run -o jsonpath='{.status.phase}' | grep -q Running" || echo "  (vm-run did not reach Running; VMI rows may fail)"
LAUNCHER=$(oc get pod -n "$NS" -l kubevirt.io=virt-launcher,vm.kubevirt.io/name=vm-run -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

# ─── VirtualMachine delete ─────────────────────────────────────────────────────
say "VirtualMachine delete"
expect_deny  "human deletes a VM"                       oc delete vm -n "$NS" vm-wf --wait=false
first_sa=${USABLE_SAS%% *}
expect_deny  "workflow SA deletes a VM without $CREATED_BY" oc delete vm -n "$NS" vm-noid --wait=false --as="$first_sa"
for sa in $USABLE_SAS; do
  expect_allow "workflow SA ${sa##*:} deletes a VM it created" oc delete vm -n "$NS" "vm-del-${sa##*:}" --wait=false --as="$sa"
done
oc label vm -n "$NS" vm-noid "$DEL=true" >/dev/null
expect_allow "human deletes a VM labelled $DEL"         oc delete vm -n "$NS" vm-noid --wait=false

# ─── VirtualMachine edit ───────────────────────────────────────────────────────
say "VirtualMachine edit"
expect_allow "redfish SA changes runStrategy"           oc patch vm -n "$NS" vm-edit --type=merge -p '{"spec":{"runStrategy":"Manual"}}' --as="$REDFISH_SA"
# kubevirt-redfish ForceOff, the exact JSON patch from its client.go. It leaves runStrategy
# Halted, so the human rows below set Manual: a patch that changes nothing is not a spec change.
expect_allow "redfish SA ForceOff (runStrategy, running, force-stop annotation)" oc patch vm -n "$NS" vm-edit --type=json --as="$REDFISH_SA" -p '[
  {"op":"replace","path":"/spec/runStrategy","value":"Halted"},
  {"op":"add","path":"/spec/running","value":null},
  {"op":"add","path":"/metadata/annotations/kubevirt.io~1force-stop","value":"true"}]'
expect_allow "redfish SA inserts a cdrom disk + volume" oc patch vm -n "$NS" vm-edit --type=json --as="$REDFISH_SA" -p '[
  {"op":"add","path":"/spec/template/spec/domain/devices/disks/-","value":{"name":"cdrom0","cdrom":{"bus":"sata"}}},
  {"op":"add","path":"/spec/template/spec/volumes/-","value":{"name":"cdrom0","persistentVolumeClaim":{"claimName":"pvc-iso"}}}]'
expect_deny  "human changes runStrategy"                oc patch vm -n "$NS" vm-edit --type=merge -p '{"spec":{"runStrategy":"Manual"}}'
expect_allow "human changes labels only"                oc label vm -n "$NS" vm-edit smoke-note=hello --overwrite
expect_allow "human changes annotations only"           oc annotate vm -n "$NS" vm-edit smoke-note=hello --overwrite
oc label vm -n "$NS" vm-edit "$EDIT=true" >/dev/null
expect_allow "human changes spec of a VM labelled $EDIT" oc patch vm -n "$NS" vm-edit --type=merge -p '{"spec":{"runStrategy":"Manual"}}'
oc label vm -n "$NS" vm-edit "$EDIT-" >/dev/null
expect_not_ours "status subresource is not matched"     oc patch vm -n "$NS" vm-edit --subresource=status --type=merge -p '{"status":{"printableStatus":"Stopped"}}'

# ─── VMI / virt-launcher delete ────────────────────────────────────────────────
say "VirtualMachineInstance / virt-launcher pod delete"
expect_deny  "human deletes a running VMI"              oc delete vmi -n "$NS" vm-run --wait=false
if [ -n "$LAUNCHER" ]; then
  expect_deny "human deletes the virt-launcher pod"     oc delete pod -n "$NS" "$LAUNCHER" --wait=false
  printf '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"%s","namespace":"%s"}}' "$LAUNCHER" "$NS" > "$EVICT"
  expect_not_ours "eviction of the launcher pod (node drain path) is not ours" \
    oc create --raw "/api/v1/namespaces/$NS/pods/$LAUNCHER/eviction" -f "$EVICT"
else
  bad "virt-launcher rows" "no launcher pod for vm-run"
fi
expect_not_ours "other pods are not matched (dry run)"  oc delete pod -n openshift-cnv -l kubevirt.io=virt-api --dry-run=server
oc label vm -n "$NS" vm-run "$DEL=true" >/dev/null
expect_allow "human deletes the VMI of a VM labelled $DEL" oc delete vmi -n "$NS" vm-run --wait=false
oc label vm -n "$NS" vm-run "$DEL-" >/dev/null

# ─── disk delete ───────────────────────────────────────────────────────────────
say "disk (PVC / DataVolume) delete"
wait_for 120 oc get dv -n "$NS" vm-wf-root || true
expect_deny  "human deletes the root DataVolume of a VM" oc delete dv -n "$NS" vm-wf-root --wait=false
expect_deny  "human deletes the root PVC of a VM"        oc delete pvc -n "$NS" vm-wf-root --wait=false
expect_deny  "human deletes a boot-ISO PVC a VM uses"    oc delete pvc -n "$NS" pvc-iso --wait=false
expect_allow "human deletes an unused PVC"               oc delete pvc -n "$NS" pvc-unused --wait=false
expect_allow "redfish SA deletes a boot-ISO PVC"         oc delete pvc -n "$NS" pvc-iso --wait=false --as="$REDFISH_SA"
oc label dv -n "$NS" vm-wf-root "$DEL=true" >/dev/null 2>&1
expect_allow "human deletes a root DataVolume labelled $DEL" oc delete dv -n "$NS" vm-wf-root --wait=false

# ─── garbage collection ────────────────────────────────────────────────────────
say "garbage collection after a workflow delete"
vm vm-gc Halted yes with-dv >/dev/null
wait_for 120 oc get pvc -n "$NS" vm-gc-root || true
expect_allow "workflow SA deletes a VM with a disk"      oc delete vm -n "$NS" vm-gc --wait=false --as="$first_sa"
if wait_for 180 gone dv -n "$NS" vm-gc-root && wait_for 180 gone pvc -n "$NS" vm-gc-root; then ok "garbage collector removed its DataVolume and PVC"
else bad "garbage collector removed its DataVolume and PVC" "$(oc get dv,pvc -n "$NS" 2>&1)"; fi

# ─── NAD ───────────────────────────────────────────────────────────────────────
say "NetworkAttachmentDefinition"
NEWCFG='{"spec":{"config":"{\"cniVersion\":\"0.3.1\",\"name\":\"kvk-test-net\",\"type\":\"bridge\",\"bridge\":\"kvk-test-br\",\"mtu\":1400,\"ipam\":{}}"}}'
expect_deny  "human deletes a guarded NAD"              oc delete net-attach-def -n "$NS" kvk-test-net --wait=false
[ -n "$GITOPS_SA" ] && expect_deny "GitOps SA deletes a guarded NAD" oc delete net-attach-def -n "$NS" kvk-test-net --wait=false --as="$GITOPS_SA"
expect_deny  "human changes a guarded NAD's config"     oc patch net-attach-def -n "$NS" kvk-test-net --type=merge -p "$NEWCFG"
expect_allow "human labels a guarded NAD"               oc label net-attach-def -n "$NS" kvk-test-net smoke-note=hello --overwrite
[ -n "$GITOPS_SA" ] && expect_allow "GitOps SA changes a guarded NAD's config" oc patch net-attach-def -n "$NS" kvk-test-net --type=merge -p "$NEWCFG" --as="$GITOPS_SA"
expect_not_ours "OVN default NAD is out of scope (dry run)" oc delete net-attach-def -n openshift-ovn-kubernetes default --dry-run=server
oc label net-attach-def -n "$NS" kvk-test-net "$DEL=true" >/dev/null
expect_allow "human deletes a NAD labelled $DEL"        oc delete net-attach-def -n "$NS" kvk-test-net --wait=false

# ─── NNCP ──────────────────────────────────────────────────────────────────────
if [ -n "$NNCP_NODE" ]; then
  say "NodeNetworkConfigurationPolicy"
  STP='{"spec":{"desiredState":{"interfaces":[{"name":"kvk-test-br","type":"linux-bridge","state":"up","description":"kubevirt-kyverno smoke test, portless","ipv4":{"enabled":false},"ipv6":{"enabled":false},"bridge":{"options":{"stp":{"enabled":false},"mac-ageing-time":301},"port":[]}}]}}}'
  expect_deny  "human deletes an NNCP"                  oc delete nncp kvk-test-br --wait=false
  [ -n "$GITOPS_SA" ] && expect_deny "GitOps SA deletes an NNCP" oc delete nncp kvk-test-br --wait=false --as="$GITOPS_SA"
  nncp_settled kvk-test-br || echo "  (kvk-test-br still progressing)"
  expect_deny  "human changes an NNCP's spec"           oc patch nncp kvk-test-br --type=merge -p "$STP"
  expect_allow "human labels an NNCP"                   oc label nncp kvk-test-br smoke-note=hello --overwrite
  nncp_settled kvk-test-br || true
  [ -n "$GITOPS_SA" ] && expect_allow "GitOps SA changes an NNCP's spec" oc patch nncp kvk-test-br --type=merge -p "$STP" --as="$GITOPS_SA"
  # Remove the bridge from the node the right way, then delete the object.
  oc label nncp kvk-test-br "$EDIT=true" >/dev/null
  nncp_settled kvk-test-br || true
  expect_allow "human sets the NNCP interface absent (labelled $EDIT)" oc patch nncp kvk-test-br --type=merge \
    -p '{"spec":{"desiredState":{"interfaces":[{"name":"kvk-test-br","type":"linux-bridge","state":"absent"}]}}}'
  nncp_settled kvk-test-br || true
  oc label nncp kvk-test-br "$DEL=true" >/dev/null
  expect_allow "human deletes an NNCP labelled $DEL"    oc delete nncp kvk-test-br --wait=false
fi

# ─── bypass report ─────────────────────────────────────────────────────────────
say "forgotten bypass labels are reported"
oc label vm -n "$NS" vm-wf "$DEL=true" >/dev/null
# Kyverno 1.2x keeps the resource in .scope; older versions list it per result.
REPORTED='[.items[] | .scope.name as $s | .results[]? | select(.policy=="kubevirt-kyverno-bypass-labels" and .result=="fail")
  | select($s=="vm-wf" or ((.resources // []) | map(.name) | index("vm-wf") != null))] | length > 0'
if wait_for 300 sh -c "oc get policyreports -n $NS -o json | jq -e '$REPORTED'"; then
  ok "vm-wf with $DEL shows up in a PolicyReport"
else bad "vm-wf with $DEL shows up in a PolicyReport" "$(oc get policyreports -n "$NS" 2>&1)"; fi

# ─── cleanup ───────────────────────────────────────────────────────────────────
say "cleanup"
if [ "${KEEP:-}" != 1 ]; then
  oc delete ns "$NS" --wait=false >/dev/null 2>&1 && echo "  namespace $NS deleted (the namespace controller is exempt by design)"
fi

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || { printf 'Failed:%b\n' "$failed"; exit 1; }
