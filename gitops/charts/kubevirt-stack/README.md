# kubevirt-stack

Upstream KubeVirt and its add-ons from one chart, for clusters that may not run OpenShift
Virtualization (CNV) or its HyperConverged operator (HCO). It installs what CNV runs, from
the same open-source projects, without OLM:

| Component | Upstream | What it gives |
|---|---|---|
| KubeVirt | `kubevirt/kubevirt` | VMs, live migration, snapshots, export, hot-plug |
| CDI | `kubevirt/containerized-data-importer` | DataVolumes: imports, uploads, clones (root disks, Redfish virtual media) |
| cluster-network-addons | `kubevirt/cluster-network-addons-operator` | KubeMacPool, Linux bridge CNI + bridge-marker, IPAM controller |
| console plugin | `kubevirt-ui/kubevirt-plugin` + `kubevirt-apiserver-proxy` | the console's Virtualization section |

Pinned versions are in [`upstream.yaml`](upstream.yaml) and [`values.yaml`](values.yaml);
every image the chart can pull is in [`files/upstream/IMAGES.txt`](files/upstream/IMAGES.txt).

## Layout

- `upstream.yaml`: the pins. Per component: repo, release tag, asset names and sha256, and
  the few edits made to the upstream text (each one with its reason).
- `files/upstream/`: each project's own release manifests (operators, RBAC, CRDs), written by
  `vendor.py` and **never edited by hand**. Kept byte-for-byte apart from the declared edits,
  so `git diff files/` after an upgrade shows exactly what upstream changed.
- `templates/`: everything HCO used to create on top. `settings.yaml` holds the three
  operators' settings objects (KubeVirt, CDI, NetworkAddonsConfig), whose specs are
  plain values. The other templates are the console plugin and its registration Job, the
  health metric rule, boot-image RBAC, and the VM bridge NNCP with its NAD
  (`openshift-cnv/vm-external-network`).

Everything lands in namespace **`openshift-cnv`** under the names CNV uses
(`kubevirt-kubevirt-hyperconverged`, `cdi-kubevirt-hyperconverged`, ...), and the render
fails for any other namespace. The console plugin finds its namespace and objects by those
fixed names.

## Upgrading

Every version change goes through `upstream.yaml`, never through `files/`.

1. Choose the set. KubeVirt supports one minor at a time (N-1 to N, no skipping). For a
   matching CDI / network-addons set, use the versions that upstream HCO's release of
   the same KubeVirt minor ships (`deploy/images.env` in `kubevirt/hyperconverged-cluster-operator`).
   It is the combination upstream tests together.
2. Change the `version`s in `upstream.yaml`, then:
   ```bash
   cd gitops/charts/kubevirt-stack
   ./vendor.py --update-sums   # records the new assets' sha256, then vendors
   git diff --stat files/      # read what upstream changed
   ```
   If an edit no longer matches, `vendor.py` stops and names it. Update the edit's `old`
   lines from the new upstream text; never drop an edit to make it pass. The edits and
   their reasons are in `upstream.yaml`.
3. In `values.yaml`, re-check
   `kubevirt.spec.configuration.developerConfiguration.featureGates` against upstream's
   `pkg/virt-config/featuregate/{active,inactive}.go`, because KubeVirt rejects gates it
   no longer knows.
4. The console plugin follows the **OpenShift console**, not KubeVirt. When the cluster
   moves to OCP 4.N, set `consolePlugin.image.tag` to the newest `v4.N.x` and
   `consolePlugin.register.image.tag` to `4.N`. Take `consolePlugin.proxy.image.tag` from
   the same HCO release, unless `values.yaml` says why not (it does for v0.0.14), and after
   the sync read the proxy's log: a TLS error there breaks every VM list in the console,
   while the plugin itself still loads. While the fleet runs mixed OCP minors, a cluster
   ahead or behind sets `consolePlugin.image.tag` in its own day2 values.
5. Render and dry-run against a real cluster (repo CLAUDE.md, "Verifying a chart"):
   ```bash
   helm template kubevirt-stack gitops/charts/kubevirt-stack -n openshift-cnv \
     --set global.cluster.name=<cluster> [-f <the cluster's day2 kubevirt-stack/values.yaml>] \
     | oc apply --dry-run=server -f -
   ```
6. Air-gapped: add `files/upstream/IMAGES.txt` to the mirror's `additionalImages`. The
   operators reference images by tag, so the mirror needs a tag-based mirror set
   (ImageTagMirrorSet), not only a digest one. `runtimeImages` in `upstream.yaml` is kept
   by hand, so after a sync compare it with what really runs. Do it while a VM is running
   and a DataVolume is importing, so their pods' images are included:
   ```bash
   { oc -n openshift-cnv get pods -o json; oc get pods -A -l kubevirt.io=virt-launcher -o json; } |
     jq -r '.items[].spec|((.containers//[])+(.initContainers//[]))[].image' | sort -u |
     comm -23 - <(grep -v '^#' files/upstream/IMAGES.txt | sort -u)   # expect nothing
   ```

**Running VMs during an upgrade.** After the new virt-handler and virt-launcher roll out,
virt-operator moves every running VM onto the new launcher (`workloadUpdateStrategy`,
method `Evict`). With `evictionStrategy: LiveMigrate` that is a live migration where the VM
can migrate, and a shutdown otherwise (a VM with `runStrategy: Always` then starts again).
The 1.8.4 to 1.9.1 rehearsal ran with no VMs running, so this path is not proven yet. On
clusters whose VMs are hosted-cluster workers, rehearse it with VMs running first.

`./vendor.py --check` re-vendors into a temp dir and fails if `files/upstream/` differs.
It is the check for a hand edit that slipped into `files/`.

## Installing it with day2

The chart is installed by gitops day2, like every other operator. The chart repo and the
application settings stay apart:

- **The chart** has its own day2 chart repo, `<git host>/<group>/helm-charts/kubevirt-stack.git`,
  with the chart at the repo root. To publish a version, copy this folder to that repo's
  root and tag it (`.helmignore` already leaves out the tooling: `vendor.py`, `upstream.yaml`,
  `check_mac_ranges.py`). Its `values.yaml` holds the **fleet defaults**: a KV cluster needs
  no values of its own.
- **The application settings**, and any extra Helm values, live only in the sig repo:
  `<sig>/operators/kubevirt-stack/kubevirt-stack.yaml`. There is no
  `operators/kubevirt-stack/values.yaml`; a sig-level values file would apply to every site
  and cluster, and those defaults belong in the chart.

### `<sig>/operators/kubevirt-stack/kubevirt-stack.yaml`

The chart only works with these settings. day2's `deployApp.yaml` copies `syncPolicy` and
`ignoreDifferences` into the Application as they are.

```yaml
name: kubevirt-stack
# The render fails in any other namespace (the console plugin hard-codes it).
projectNamespace: openshift-cnv
repourl: 'https://<git host>/<group>/helm-charts/kubevirt-stack.git'
# A tag, not main: a KubeVirt upgrade then reaches a cluster only when its tag moves. To roll
# one out cluster by cluster, set targetRevision in that cluster's own kubevirt-stack.yaml
# first. KubeVirt moves one minor at a time (Upgrading, above).
targetRevision: <tag>
syncPolicy:
  automated:
    selfHeal: true
    # Never prune automatically: a CRD dropped from the chart would be pruned, and every
    # VM or DataVolume of that kind with it. Prune is a deliberate manual sync (see
    # "Removing SSP from a cluster that already runs it" below needs one).
    prune: false
  # Labels for openshift-cnv, which day2 creates (CreateNamespace below). Only together
  # with CreateNamespace=true. Both are what OpenShift Virtualization's namespace carries:
  managedNamespaceMetadata:
    labels:
      # The platform Prometheus reads ServiceMonitors and alert rules only from namespaces
      # with this label. Without it: no KubeVirt metrics, no alerts, and no error either.
      openshift.io/cluster-monitoring: "true"
      # virt-handler and the bridge CNI pods are privileged. openshift-* namespaces get no
      # level from OpenShift's label syncer. The SCCs granted to KubeVirt's own
      # ServiceAccounts remain the real gate.
      pod-security.kubernetes.io/enforce: privileged
      pod-security.kubernetes.io/audit: privileged
      pod-security.kubernetes.io/warn: privileged
  syncOptions:
    # Creates openshift-cnv, the destination, and ONLY it. The chart renders its second
    # namespace, openshift-virtualization-os-images, itself (values.yaml, osImages).
    - CreateNamespace=true
    # Big CRDs, and fields shared with the operators: apply server-side.
    - ServerSideApply=true
    - RespectIgnoreDifferences=true
  # day2 has no ordering between apps (e.g. kubernetes-nmstate for the VM bridge).
  retry:
    limit: 10
    backoff:
      duration: 15s
      factor: 2
      maxDuration: 5m
ignoreDifferences:
  # The operators inject their CA into these at runtime.
  - group: admissionregistration.k8s.io
    kind: ValidatingWebhookConfiguration
    jqPathExpressions:
      - '.webhooks[]?.clientConfig.caBundle'
  - group: admissionregistration.k8s.io
    kind: MutatingWebhookConfiguration
    jqPathExpressions:
      - '.webhooks[]?.clientConfig.caBundle'
  - group: apiextensions.k8s.io
    kind: CustomResourceDefinition
    jqPathExpressions:
      - '.spec.conversion.webhook?.clientConfig?.caBundle'
  # network-addons' CRD file sets preserveUnknownFields: false, the default, which the
  # API server never returns: without this the app is OutOfSync for ever.
  - group: apiextensions.k8s.io
    kind: CustomResourceDefinition
    name: networkaddonsconfigs.networkaddonsoperator.network.kubevirt.io
    jsonPointers:
      - /spec/preserveUnknownFields
  # cdi-operator removes the deprecated v1alpha1 version from its own CRD after install;
  # without this, selfHeal puts it back and the two fight for ever.
  - group: apiextensions.k8s.io
    kind: CustomResourceDefinition
    name: cdis.cdi.kubevirt.io
    jsonPointers:
      - /spec/versions
  # Written by the console: per-user settings and the Settings pages' feature switches.
  - kind: ConfigMap
    name: kubevirt-user-settings
    jsonPointers:
      - /data
  - kind: ConfigMap
    name: kubevirt-ui-features
    jsonPointers:
      - /data
```

### Enabling it on a cluster

A folder `sites/<site>/<env>/mces/<mce>/<cluster>/kubevirt-stack/` in the sig enables the
chart on that cluster. Its `kubevirt-stack.yaml` and `values.yaml` hold only what differs
for that cluster, and both may be empty. **Never** create
`defaults/hosted-clusters/kubevirt-stack/`: day2 deploys every folder there to every hosted
cluster of the sig.

`global.cluster.name` comes from day2 as an Argo CD parameter: the cluster's folder name,
which is its day1 file name. For an MCE (`in-cluster`) it is the MCE's name. Hub apps get
none, so the render fails there. No values file can change it, because parameters win.
KubeMacPool's MAC range is computed from it (below).

The only per-cluster exceptions, in the cluster's own `kubevirt-stack/values.yaml`. Never
put them in the cluster's shared `values.yaml`, which every chart on that cluster reads:

| Key | Fleet default (chart) | Set on a cluster when |
|---|---|---|
| `controlPlaneNodes` | `false` | `true`: it has control-plane nodes and KubeVirt's control pods should run there (below) |
| `kubevirt.spec.infra.replicas` | KubeVirt's 2 | `1`: it has fewer than two workers |
| `vmBridge.enabled` | `true` | `false`: no kubernetes-nmstate, or no dedicated VM NIC (drops the NAD too) |
| `vmBridge.ports` / `copyMacFrom` / `mtu` | `bond0`, `bond0`, `9000` | the VM uplink has another name, or the switch carries another MTU |
| `networkAddons.macPrefix` | unset: computed from `global.cluster.name` | it collides with another cluster's range (`check_mac_ranges.py`, below) |
| `consolePlugin.image.tag` | the fleet's OCP minor | the cluster runs another OCP minor than the fleet (Upgrading, step 4) |

`macPrefix` can never be a fleet value: it is the cluster's own MAC range, and one value for
every cluster is exactly the collision it prevents.

day2 sets `ignoreMissingValueFiles: true` on every app, so a cluster's `values.yaml` that
moved or was deleted is not an error: the app renders on the fleet defaults alone. Check the
cluster's folder after moving it.

Sync order inside the app: wave -1 is the `openshift-virtualization-os-images` namespace.
Wave 0 is the vendored operators and CRDs (Argo waits for their Deployments to be healthy).
Wave 1 is the three settings objects. Wave 2 is the VM bridge and its NAD. The console registration Job
runs PostSync. The VM bridge needs kubernetes-nmstate (its own day2 operator), and day2 does
not order apps: until nmstate is installed only that last wave fails
(`SkipDryRunOnMissingResource`), and `retry` repeats it.

### Before and after

- **Never on a cluster with OpenShift Virtualization**, from any sig: the two use the same
  namespace, object names and CRDs. Remove CNV from a cluster before enabling this chart.
  If `openshift-cnv` is left behind with labels, Argo CD's docs ask for server-side apply
  before `managedNamespaceMetadata` takes it over; otherwise it may remove existing labels.
- **Removing the cluster's folder uninstalls nothing.** `deployApp.yaml` sets no resources
  finalizer, so the Application goes and everything it deployed keeps running, unmanaged.
- **The sig's AppProject** (`spec.project` is the sig's group, and it comes from day2's
  `argo-appproject` chart) must allow everything the chart renders, or the sync fails with
  `resource <group>:<kind> is not permitted in project <group>`:
  - `clusterResourceWhitelist`, which denies everything when empty: `Namespace`,
    `CustomResourceDefinition`, `ClusterRole`, `ClusterRoleBinding`, `PriorityClass`, `CDI`
    (`cdi.kubevirt.io`), `NetworkAddonsConfig` (`networkaddonsoperator.network.kubevirt.io`),
    `ConsolePlugin` (`console.openshift.io`), and `NodeNetworkConfigurationPolicy`
    (`nmstate.io`) when `vmBridge` is on. The webhook configurations are not on the list,
    because the operators create them at runtime and Argo never applies them.
  - `destinations`: both `openshift-cnv` and `openshift-virtualization-os-images`.
  - `sourceRepos`: the `helm-charts/kubevirt-stack.git` repo.

  To check before the first sync, save the live project with
  `oc get appproject <group> -n <argo ns> -o yaml`, render the chart, and compare the two.
  Run `grep -E '^kind:' <render> | sort -u` to get the kinds.

## KubeMacPool's MAC range

KubeMacPool gives every VM its MAC, and keeps MACs unique only inside its own cluster. Left
alone (`kubeMacPool: {}`), the network-addons operator draws a random `02:xx:xx` range per
cluster, so two clusters can draw the same one. Their VMs then share MACs on networks both
clusters reach (the inventory VLAN, DHCP, Ironic). So the chart computes the range:

    0e:<first 6 hex digits of sha256(global.cluster.name)>:00:00 .. :ff:ff      65,536 MACs per cluster

- `0e` is a unicast, locally administered first octet. The operator's random ranges always
  start with `02`, so a computed range never overlaps one that a cluster drew before.
- The range has ONE source. A range written by hand in `networkAddons.spec.kubeMacPool` fails
  the render. To choose a range, set `networkAddons.macPrefix: 0e:xx:xx:xx`, which wins
  over the hash.
- **Collisions.** Two names can hash to the same range: about 0.03% for 100 clusters. Before a
  new KV cluster ships, run `check_mac_ranges.py` (next to this file, not packaged). It
  renders THIS chart for every cluster and compares the ranges the chart really produces, so
  it never re-implements the hash:

      ./check_mac_ranges.py --day1 <day1 checkout> [--values <cluster>=<its values file> ...]

  `--day1` takes every file under a seed folder (`sites/<site>/mces/ocp4-<lifecycle>-seed-…/
  hostedClusters/`). `--values` adds the cluster's own values file, where an override lives.
  It exits 1 on an overlap and names both clusters; set `macPrefix` on one of them.
- **Changing a range on a cluster with VMs is safe** (tested on two lab clusters,
  2026-12-07). The operator accepts the change. KubeMacPool reloads its range from its
  ConfigMap without a restart (`MAC address ranges changed, applying update`). Existing VMs
  keep their MACs through a start, an update and a restart, and new VMs take the new range.
  Nothing renumbers an existing VM: its MAC simply stays outside the cluster's range.
- A missing `global.cluster.name` is a render error in Argo CD (`ComparisonError` naming the value).
  Nothing is synced, and the live range stays as it was.

## Clusters with workers only (hosted clusters)

A hosted cluster's control plane runs as pods on the MCE cluster, so the cluster itself
has worker nodes only. Upstream KubeVirt assumes control-plane nodes in two places, and
both are handled:

- **virt-operator**: its Deployment *requires* a control-plane node. The vendoring edit
  keeps only the *preference*, for every cluster (`upstream.yaml`).
- **virt-api and virt-controller**: virt-operator places them on control-plane nodes unless
  `KubeVirt.spec.infra.nodePlacement` is set. `controlPlaneNodes: false`, the default,
  renders `infra.nodePlacement: {}` (no constraint), as HCO does when it finds no
  control-plane node. It schedules on clusters that do have control-plane nodes too, just
  without preferring them; set `true` on such a cluster to keep the upstream placement.

CDI, network-addons and the plugin have no such rule.

Rehearsed on a lab cluster (KubeVirt v1.9.1): with `controlPlaneNodes: false` and the only
control-plane node cordoned, every Deployment pod in `openshift-cnv` was restarted. All of
them came back on workers, none Pending, every settings object stayed Available, and a VM
started on a worker. A real hosted cluster has not been tried yet.

On such a cluster:
- `controlPlaneNodes: false` is the default; set `kubevirt.spec.infra.replicas: 1` if it has
  fewer than two workers;
- KubeVirt's control pods share the workers with the VMs (about six small pods). To keep
  them off VM workers, label a few workers and set `kubevirt.spec.infra.nodePlacement`;
- the workers must expose `/dev/kvm`. If they are VMs themselves, nested virtualization
  must be on, or VMs need `useEmulation` and run very slowly;
- the plugin uses the hosted cluster's own console, which hosted clusters run as usual.

## Not the same as OpenShift Virtualization

- **Console**: Virtualization > Overview > Settings > Cluster edits the HyperConverged object
  and does not work. The version and update-channel fields are blank, and the Quotas page
  is hidden. VM pages, boot volumes, migrations and the console work (rehearsed with SSP
  still installed; not yet re-rehearsed since SSP was removed).
- **No virtio-win, no virtctl download**, on purpose. Without the `virtio-win` ConfigMap the
  console's Windows VM wizard attaches no VirtIO drivers disk; no VM here is Windows or made
  in that wizard. The console's Command line tools page has no virtctl entry: nothing here
  runs virtctl (the workflows and kubevirt-redfish call the API), so people who want it take
  it from the `kubevirt/kubevirt` release matching `appVersion`. Git history has both
  templates (`virtio-win.yaml`, `virtctl-download.yaml`) if either is wanted back.
- **nginx TLS curves**: the plugin's nginx config omits CNV's `ssl_ecdh_curve` line (the
  post-quantum hybrid groups), because the upstream image's OpenSSL may not know them, and
  an unknown curve stops nginx. Its default curves apply.
- **No SSP** (`kubevirt/ssp-operator`), on purpose. It only serves VM *templates*: the
  common templates in `openshift`, the template validator webhook (it sees every VM but
  checks only those created from a template), template boot sources, and the VNC token
  service. Nothing here
  uses a template: create-vm (`team-redbull/workflows`, `activities/vm_lifecycle/vm_spec.py`)
  writes a plain VirtualMachine with a blank DataVolume root disk, and `hosted-cluster-nodes`
  uses instancetypes and a preference, which are core KubeVirt APIs it renders itself. So the
  console's Templates page and "create from template" catalog are empty. To bring SSP back,
  vendor `kubevirt/ssp-operator` at the version HCO pairs with this KubeVirt and add an
  `SSP` object named `ssp-kubevirt-hyperconverged` to `settings.yaml`; git history has both.

### Removing SSP from a cluster that already runs it

Chart versions before 0.4.0 installed SSP. Moving such a cluster to 0.4.0 must not let Argo
CD prune the SSP operator before the operator has cleaned up after itself. The SSP object
carries `ssp.kubevirt.io/finalizer`, and only the running operator removes what it created
at runtime. Above all, that includes ValidatingWebhookConfiguration `virt-template-validator`:
`failurePolicy: Fail`, an empty object selector, every VirtualMachine CREATE and UPDATE
cluster-wide, and no ownerReference. If that webhook is orphaned, its Service is gone, and
**every VM create and update on the cluster is rejected**: create-vm, kubevirt-redfish's
virtual media and power changes, and hosted-cluster-nodes. (Seen on the lab: it is not
SSP's own `ssp-validating-webhook-configuration`, which the chart ships and Argo prunes.)

Order, on the cluster, before the Application moves to 0.4.0:

1. Stop Argo CD from putting the SSP object back: turn off auto-sync on the Application
   (selfHeal would recreate it within seconds).
2. Delete the SSP object while its operator still runs, and wait for it to go:
   `oc -n openshift-cnv delete ssp ssp-kubevirt-hyperconverged --wait --timeout=10m`
3. Check that the cleanup ran:
   ```bash
   oc get validatingwebhookconfiguration virt-template-validator      # NotFound
   oc get templates -n openshift -l template.kubevirt.io/type=base   # nothing left
   for k in clusterrole clusterrolebinding validatingwebhookconfiguration prometheusrule \
            servicemonitor deployment service serviceaccount configmap; do
     oc get $k -A -l app.kubernetes.io/managed-by=ssp-operator --no-headers
   done
   ```
   Delete anything left by hand: the webhook first, then the rest.
4. Move the Application to 0.4.0, sync with prune (the operator, its CRD and webhook go),
   and turn auto-sync back on.

If the order was missed and VMs cannot be created or changed, delete
`validatingwebhookconfiguration virt-template-validator` at once. Then clean up the rest
with step 3. The same webhook object also guards deletion of the base templates, so delete
it before the templates.
- **Not installed**: the migration operator (storage-migration pages), application-aware
  quota, the hostpath provisioner, HCO's own alert rules, and CNV's auto-tuning.
- **Static**: HCO followed the cluster's TLS profile, node placement and replica counts.
  Here they are values (`*.tlsSecurityProfile`, `kubevirt.spec.configuration.tlsConfiguration`,
  `consolePlugin.tls`, `*.infra`).
- **Lifecycle**: community support only, no FIPS builds. Each KubeVirt minor supports a
  window of Kubernetes versions. Upgrade KubeVirt before the cluster leaves that window.

## What is taken from HCO

Nothing of HCO runs. From the HCO project the chart borrows: its version matrix, as a
reference; the console plugin objects, transcribed from its source; the health metric `kubevirt_hyperconverged_operator_health_status`;
and the `*-kubevirt-hyperconverged` object names the plugin expects.
