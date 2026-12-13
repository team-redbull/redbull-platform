# kubevirt-kyverno

Kyverno guards for a KubeVirt cluster whose VMs are OpenShift worker nodes of hosted
clusters. It blocks the deletes and edits that take those nodes down, lets the automation
that owns them through, and gives humans a deliberate two-step bypass.

- Requires Kyverno serving `policies.kyverno.io/v1` ValidatingPolicy.
- **Tested with:** Kyverno v1.20.0 (upstream chart 3.10.0), OpenShift 4.22.23, KubeVirt
  v1.9.1 (kubevirt-stack), kubernetes-nmstate operator 4.22, in a lab cluster,
  2026-12-13: `tests/smoke.sh` 41/41 in Deny + Fail, the vm-lifecycle worker's own create/delete
  code, the outage modes and the off switches below.
- Cluster-scoped objects only: seven `ValidatingPolicy`s and one `ClusterRole`. Install it
  in any namespace (for example `kyverno`).

## What it protects

| Policy | Blocks | Allowed for | Human bypass |
|---|---|---|---|
| `kubevirt-kyverno-vm-delete` | deleting a VirtualMachine | `identities.vmDeleters`, **only** for VMs carrying `redbull.io/created-by` | `redbull.io/allow-deletion=true` on the VM |
| `kubevirt-kyverno-vm-edit` | changing a VM's `spec` (labels, annotations and status are not matched) | `identities.vmEditors` (kubevirt-redfish) | `redbull.io/allow-edit=true` on the VM |
| `kubevirt-kyverno-vmi-delete` | deleting a VirtualMachineInstance or its virt-launcher pod | KubeVirt itself (stop, migration) | `redbull.io/allow-deletion=true` on the VM (or the VMI/pod) |
| `kubevirt-kyverno-disk-delete` | deleting a PVC or DataVolume in `diskDelete.namespaces` that a VM still references (root disk, boot ISO), also while the VM is stopped | `vmDeleters` and `vmEditors` | `redbull.io/allow-deletion=true` on the disk, or on every VM using it |
| `kubevirt-kyverno-nad` | deleting a NAD in `nad.namespaces`, or changing its `spec.config` | config change: `identities.gitops`. Delete: nobody, Argo CD included | `allow-deletion` / `allow-edit` on the NAD |
| `kubevirt-kyverno-nncp` | deleting an NNCP, or changing its `spec` | spec change: `identities.gitops`. Delete: nobody, Argo CD included | `allow-deletion` / `allow-edit` on the NNCP |
| `kubevirt-kyverno-bypass-labels` | nothing: background scan, Audit only | — | lists every object still carrying a bypass label in PolicyReports |

Cluster components in `global.system` (KubeVirt and CDI in `openshift-cnv`, the garbage
collector and namespace controller, nmstate, Kyverno, kubelets) are never blocked.

### Why each guard exists

- **VMs.** Every VM is a worker node. `add-server-to-mce` creates it (create-vm, as the
  vm-lifecycle-worker SA), kubevirt-redfish powers it and inserts boot media by patching its
  spec, and `remove-server-from-mce` deletes it (delete-vm, same SA) only after the
  BareMetalHost is gone. Anything else deleting or editing it is an accident.
- **Why identity, not a label for everyone** (unlike day1's NodePool `allowDeletion`). VMs
  are not in git, and the worker sets no label before deleting and has no `patch` verb.
  Requiring a label would mean an RBAC change and code changes in delete-vm,
  delete-stray-vm and the create-vm rollback, for no real safety. Instead, the worker may
  only delete VMs carrying `redbull.io/created-by`, which limits it to VMs a workflow made.
- **VMIs and launcher pods.** Deleting either hard-kills a running node. Node drains use
  the eviction API, which this chart does not match, so drains still live-migrate.
- **Disks.** Kubernetes only protects a PVC while a pod mounts it. A stopped node whose
  root disk is deleted never boots again.
- **NAD.** Multus reads the NAD only when a pod starts. Deleting it does not hurt running
  VMs, but every restart, live migration and node drain fails afterwards, so the next
  cluster upgrade hangs.
- **NNCP.** A spec change is applied to every matching node; a wrong port, MTU or
  `state: absent` on the VM bridge cuts every VM off. Deleting an NNCP leaves the existing
  node config in place (nmstate does not revert), but new or replaced nodes never get it.

## The bypass

Label first, then act. The label must already be on the object when the operation arrives.

```sh
oc label vm <name> -n <ns> redbull.io/allow-deletion=true    # then: oc delete vm <name> -n <ns>
oc label vm <name> -n <ns> redbull.io/allow-edit=true        # then: oc edit vm <name> -n <ns>
oc label vm <name> -n <ns> redbull.io/allow-edit-            # afterwards, remove it
```

Every denial message names what was blocked, why, the right path, and the exact command.
Forgotten labels show up in `oc get policyreports -A` (policy `kubevirt-kyverno-bypass-labels`).

The labels guard against accidents. They are **not a security boundary**: whoever may label
an object may bypass. RBAC is the boundary.

## Settings

| Value | Default | Notes |
|---|---|---|
| `global.action` | `Audit` | `Audit`, `Warn` or `Deny`. Per policy: `<policy>.action`. |
| `global.failurePolicy` | `Ignore` | `Ignore` or `Fail`. Per policy: `<policy>.failurePolicy`. See below. |
| `global.labels.allowDeletion` / `allowEdit` | `redbull.io/allow-deletion` / `redbull.io/allow-edit` | |
| `global.system.users` / `userPrefixes` | cluster components | Keep narrow: a prefix exempts every ServiceAccount under it. |
| `identities.vmDeleters` | `system:serviceaccount:redbull-workflows:vm-lifecycle-worker` | **List every vm-lifecycle-worker** that runs on the cluster. |
| `identities.vmEditors` | `system:serviceaccount:kubevirt-redfish:kubevirt-redfish` | **List every kubevirt-redfish instance's SA.** A second instance under another name is blocked. |
| `identities.gitops` | `[]` | The username Argo CD uses on this cluster (on a hosted cluster: the MCE Argo's cluster-secret credential). Never exempted by `global.system`. Empty = Argo is treated like a human, so NAD/NNCP changes from git are blocked. |
| `vmDelete.requireCreatedByLabel` | `redbull.io/created-by` | |
| `vmEdit.allowGitops` | `false` | `true` only where VMs come from git (hosted-cluster-nodes). |
| `diskDelete.namespaces` | `[inventory]` | The VM namespaces. Null = every namespace, which sends every PVC delete in the cluster through Kyverno (see `failurePolicy`). |
| `nad.namespaces` | `[openshift-cnv]` | Do not guard operator-owned NADs such as `openshift-ovn-kubernetes/default`. Null = every namespace. |
| `<policy>.enabled` | `true` | |

### `failurePolicy`

All exemptions are evaluated by the API server itself: Kyverno creates one webhook per
policy and copies the policy's `matchConditions` onto it (verified on Kyverno v1.20.0).
System, workflow, redfish and Argo traffic never calls Kyverno, so it keeps working even
while Kyverno is unreachable.

- `Ignore` (default): while Kyverno is unreachable, nothing is guarded.
- `Fail` (recommended once in Deny): while Kyverno is unreachable, the guarded operations
  are refused ("failed calling webhook") for everyone the exemptions do not cover; the
  workflows, kubevirt-redfish, Argo CD, cluster components and label-only edits are
  unaffected (verified in the lab). "Guarded operations" are: VM deletes and spec changes,
  VMI and virt-launcher deletes, PVC/DataVolume deletes **in `diskDelete.namespaces`**, and
  NAD/NNCP deletes and spec changes. Keep `diskDelete.namespaces` set: with it null, an
  outage would also refuse every other PVC delete in the cluster (operators, Argo CD prune).
- Either way, **scaling Kyverno's admission controller to zero turns the guards off**:
  Kyverno deletes its resource webhooks on a clean shutdown (verified). `Fail` covers a
  crashed, hung or unreachable Kyverno, not a deliberately stopped one.

## Rollout

1. Install with `global.action: Audit`. Check `oc get validatingpolicies` (all `READY true`).
2. Run the cluster normally through at least one `add-server-to-mce` and one
   `remove-server-from-mce`, and watch for violations. Every would-be denial is a
   `PolicyViolation` event, raised on the policy in `default` and on the object in its
   namespace, and its message names the requester
   (`[kubevirt-kyverno] [system:serviceaccount:…] Deleting …`):

   ```sh
   oc get events -n default --field-selector reason=PolicyViolation --sort-by=.eventTime \
     -o custom-columns=TIME:.eventTime,MESSAGE:.message \
     | grep '\[kubevirt-kyverno\]' | grep -v 'bypass label'
   ```

   Before the soak, make one deliberate violation (for example delete a throwaway VM) and
   check it shows up, so that an empty list later really means no violations. Deletes never
   reach a PolicyReport (the object is gone), and events expire after a few hours, so check
   during the soak, not a day later. Any violation by the workflows, kubevirt-redfish,
   Argo CD or a cluster component means a missing identity.
3. Set `global.action: Deny`. Run `tests/smoke.sh` on a prep cluster (it really deletes
   and edits its own test objects in its own namespace).
4. Optionally set `global.failurePolicy: Fail`.

**Emergency off switch:** set `global.action: Audit`, or `<policy>.enabled: false`, and sync.
Allow up to about two and a half minutes for it to take effect: in the lab a `global.action`
change took between 2 and 141 s, and `enabled: false` (Kyverno then removes the policy's
webhook) took 127 s. As a last resort, delete the ValidatingPolicy objects.

## Deployment (day2)

Published to the day2 helm-charts repo like kubevirt-stack, and enabled per KubeVirt
cluster under `sites/<site>/<env>/mces/<mce>/<cluster>/kubevirt-kyverno/`. The AppProject
must allow `policies.kyverno.io/ValidatingPolicy` and `ClusterRole`. Kyverno must already
be installed on the cluster.

## Limitations

- **Namespace and CRD deletion bypass every guard.** Deleting the VM namespace or
  `openshift-cnv` makes the namespace controller delete every VM, disk and NAD in it, and
  it is a system component (verified in the lab). The same applies to deleting the KubeVirt,
  CDI, NAD or NNCP CRDs.
- **Power actions through virt-api are not blocked.** `virtctl stop/restart` and the
  console's Stop button go through KubeVirt's aggregated API, and the resulting VM change
  is made by virt-api's own ServiceAccount (exempt). Control these with RBAC: do not grant
  humans `subresources.kubevirt.io` `virtualmachines/stop|restart|start`.
- **Only spec changes are guarded on VMs.** Removing a workflow label (`redbull.io/created-by`,
  `redbull.io/mce`, `redfish-enabled`) is not blocked, but it breaks remove-server-from-mce,
  and without `redfish-enabled` metal3 loses the VM.
- Kyverno's own `resourceFilters` and webhook namespace exclusions must not skip VMs, pods,
  PVCs, DataVolumes, NADs or NNCPs (the upstream defaults do not).
