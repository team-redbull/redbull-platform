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
Every image is rendered **by digest** (`repo@sha256:…`), never by tag, so an air-gapped
cluster needs only digest mirrors; see [Air-gapped](#air-gapped-hosted-kv-clusters).

## Layout

- `upstream.yaml`: the pins. Per component: repo, release tag, asset names and sha256, and
  the few edits made to the upstream text (each one with its reason).
- `files/upstream/`: each project's own release manifests (operators, RBAC, CRDs), written by
  `vendor.py` and **never edited by hand**. Kept byte-for-byte apart from the declared edits,
  so `git diff files/` after an upgrade shows exactly what upstream changed.
- `files/upstream/digests.yaml`, `files/upstream/mirror/`: also written by `vendor.py`. The
  digests the templates render, and what the air-gapped side needs to mirror the images
  ([Air-gapped](#air-gapped-hosted-kv-clusters)).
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
   ./vendor.py --update-sums   # records the new assets' sha256 and every image's digest, then vendors
   git diff --stat files/      # read what upstream changed
   git diff upstream.yaml      # the digests that moved (imageDigests, at the end)
   ```
   If an edit no longer matches, `vendor.py` stops and names it. Update the edit's `old`
   lines from the new upstream text; never drop an edit to make it pass. The edits and
   their reasons are in `upstream.yaml`. On a KubeVirt bump, also re-check `imageEnv`
   (`upstream.yaml`, kubevirt) against virt-operator's `*ImageEnvName` list: a component
   missing there is derived from virt-operator's own image, a digest, and falls back to the
   `latest` tag. `vendor.py` also stops on an image no `mirror.sources` entry covers (a new
   registry or org upstream): add the source, and its line reaches every KV cluster's day1
   file (Air-gapped).
3. In `values.yaml`, re-check
   `kubevirt.spec.configuration.developerConfiguration.featureGates` against upstream's
   `pkg/virt-config/featuregate/{active,inactive}.go`, because KubeVirt rejects gates it
   no longer knows.
4. The console plugin and `oc` follow the **OpenShift minor**, not KubeVirt:
   `consolePlugin.byOpenShift` has one row per minor the fleet runs, and each cluster gets
   its own minor's row by itself (see [OpenShift minors](#openshift-minors)). A new minor
   in the fleet is a new row (the newest `v4.N.x` plugin, the newest OKD `4.N.0-okd-scos.M-cli`), then
   `./vendor.py --update-sums`. Take `consolePlugin.proxy.image.tag` from the same HCO
   release, unless `values.yaml` says why not (it does for v0.0.14), and after the sync read
   the proxy's log: a TLS error there breaks every VM list in the console, while the plugin
   itself still loads.
5. Render and dry-run against a real cluster (repo CLAUDE.md, "Verifying a chart"):
   ```bash
   helm template kubevirt-stack gitops/charts/kubevirt-stack -n openshift-cnv \
     --kube-version "$(oc version -o json | jq -r .serverVersion.gitVersion)" \
     --set global.cluster.name=<cluster> [-f <the cluster's day2 kubevirt-stack/values.yaml>] \
     | oc apply --dry-run=server -f -
   ```
   `--kube-version` is the cluster's: it picks the plugin and `oc` for its OpenShift minor.
   Without it Helm assumes its own default Kubernetes version and the render fails.
6. Air-gapped: mirror the new images ([Air-gapped](#air-gapped-hosted-kv-clusters)). After a
   sync, compare what really runs with `IMAGES.txt`. Do it while a VM is running and a
   DataVolume is importing, so their pods' images are included, and check the specs of what
   is not running yet:
   ```bash
   { oc -n openshift-cnv get pods -o json; oc get pods -A -l kubevirt.io=virt-launcher -o json; } |
     jq -r '.items[].spec|((.containers//[])+(.initContainers//[]))[].image' | sort -u |
     comm -23 - <(grep -v '^#' files/upstream/IMAGES.txt | sort -u)   # expect nothing
   oc -n openshift-cnv get deploy,ds,job -o yaml |
     grep -E '(quay|ghcr)\.io|registry\.k8s\.io' | grep -v '@sha256:'      # expect nothing
   ```
7. Tag the release (see [Releases](#releases)).

**Running VMs during an upgrade.** After the new virt-handler and virt-launcher roll out,
virt-operator moves every running VM onto the new launcher (`workloadUpdateStrategy`,
method `Evict`). With `evictionStrategy: LiveMigrate` that is a live migration where the VM
can migrate, and a shutdown otherwise (a VM with `runStrategy: Always` then starts again).
The 1.8.4 to 1.9.1 rehearsal ran with no VMs running. The 0.5.0 to 0.6.0 move (every image
reference changed to a digest) did run it on the lab, with three containerDisk VMs running on
the control-plane node: all three were live-migrated to workers (`kubevirt-evacuation-*`
migrations, Succeeded) with no restart. On clusters whose VMs are hosted-cluster workers,
rehearse it with such VMs running first.

Changing an image's digest is a workload update too: moving from a chart that pulled tags
(0.5.0 and older) to the digest-pinned 0.6.0 changes every image reference, so it moves every
running VM onto the "new" launcher exactly like a KubeVirt upgrade, although the images are
the same.

`./vendor.py --check` re-vendors into a temp dir and fails if `files/upstream/` differs.
It is the check for a hand edit that slipped into `files/`. It is offline for images: it
checks against the pinned digests and does not ask the registries again.

## OpenShift minors

Only two images depend on the cluster's OpenShift minor: the console plugin (built and
tested per console minor) and `oc` in the registration Job (`oc` supports +/-1 minor).
KubeVirt, CDI and network-addons are one set for the whole fleet, chosen by the chart version.

`consolePlugin.byOpenShift` in `values.yaml` holds one row per minor, and the chart picks the
cluster's row by itself: Argo CD renders with the destination cluster's Kubernetes version,
and OpenShift 4.N runs Kubernetes 1.(N+13). So:

- a KV cluster needs no value for it, and one that upgrades from 4.20 to 4.22 gets the 4.22
  plugin on its next sync;
- a minor without a row fails the render, naming the row to add;
- `consolePlugin.openshiftMinor` forces a minor (also the way to render outside Argo CD
  without `--kube-version`);
- `consolePlugin.image.tag` (or `register.image.tag`) still overrides one cluster's image,
  and then needs a pinned digest for that tag, or `digest:` next to it.

## Air-gapped (hosted KV clusters)

The air-gapped KV clusters are hosted clusters, and that decides how images are mirrored:

- The hosted cluster **refuses** ImageDigestMirrorSet and ImageTagMirrorSet objects from
  anyone but HyperShift itself (a ValidatingAdmissionPolicy the hosted-cluster config
  operator installs), so the chart cannot carry its own mirror sets.
- The one mirror API is the HostedCluster's `spec.imageContentSources` (day1), which
  HyperShift turns into an ImageDigestMirrorSet. It redirects **digest pulls only**; there is
  no tag mirroring for hosted clusters.

So every image here is pinned by digest (`upstream.yaml`, `imageDigests`), and a KV cluster
needs only `imageContentSources` entries. The chart is installed as it is, with no image
edited, and the same chart runs connected or air-gapped.

`vendor.py` writes what the air-gapped side needs to `files/upstream/mirror/`. The mirror
root is `[FILLED]/redbull-docker/kubevirt-stack` (`upstream.yaml`, `mirror`). Replace
`[FILLED]` with the registry host in your copy of these files, never in `upstream.yaml`.

1. **Mirror the images** for the OpenShift minors you need: `common` always, plus the file of
   each minor you run (console plugin and `oc`). Whatever the tool, it must copy whole
   manifest lists: a copy that keeps one architecture changes the list digest, and every
   pull of that image then misses the mirror.
   - **Across the air gap** (nothing reaches both sides), oc-mirror v2, disk in the middle:
     ```bash
     # connected side
     oc mirror --v2 -c imageset-config-common.yaml file:///data/kvstack-common
     oc mirror --v2 -c imageset-config-4.22.yaml   file:///data/kvstack-4.22
     # carry /data across, then on the air-gapped side
     oc mirror --v2 -c imageset-config-common.yaml --from file:///data/kvstack-common \
       docker://<host>/redbull-docker/kubevirt-stack
     oc mirror --v2 -c imageset-config-4.22.yaml   --from file:///data/kvstack-4.22 \
       docker://<host>/redbull-docker/kubevirt-stack
     ```
     oc-mirror v2 drops the source registry's host from the path, which is the layout
     `image-content-sources.yaml` expects. This route was not run in the lab rehearsal:
     after the first run, check the paths against `mapping-*.txt` (the part after `=`).
     Ignore the IDMS/ITMS oc-mirror writes to `cluster-resources/`: a hosted cluster refuses them.
   - **One host reaching both registries** (this is what the lab rehearsal ran):
     ```bash
     cd files/upstream/mirror
     sed -i 's|\[FILLED\]|<host>|' mapping-*.txt
     oc image mirror --keep-manifest-list=true -f mapping-common.txt -f mapping-4.22.txt
     ```
     `oc image mirror` can also go through a directory (`--dir`, then `--from-dir`) for a disk hop.
   - Check: every digest in `IMAGES.txt` must be served by the mirror under its path in
     `mapping-*.txt`, e.g.
     `skopeo inspect --raw docker://<host>/redbull-docker/kubevirt-stack/kubevirt/virt-launcher:v1.9.1 | sha256sum`
     equals the `virt-launcher` digest in `IMAGES.txt`.
2. **Add the `imageContentSources` lines** of `image-content-sources.yaml` to every KV
   cluster's day1 file, next to the entries it already has (hostedclusters-setup merges the
   mirrors of one source, so an existing `ghcr.io/kubevirt` entry keeps working).
   A change to `imageContentSources` rolls the NodePool (`InPlace`: drain and reboot, node by
   node), so add the lines when the cluster is created, or before kubevirt-stack is installed.
3. **Install the chart**: nothing to set for the mirror.

The lines in `image-content-sources.yaml` change only when `upstream.yaml` `mirror` does,
which `vendor.py` forces only for an image from a new registry or org. A version bump
needs only step 1.

## Releases

A release is a git tag on `main` in this repo, `kubevirt-stack/vX.Y.Z` (`version` in
`Chart.yaml`), the same `<chart>/vX.Y.Z` form CI uses for the other charts. It marks what was
tested, and it is immutable. Publishing it is what "Installing it with day2" below describes:
copy this folder, at that tag, to the day2 chart repo and tag it `vX.Y.Z` there; day2's
`targetRevision` names that tag. Moving a version to the air-gapped side means the chart repo
at that tag plus the mirror lists in its `files/upstream/mirror/` (they travel with the
folder; `.helmignore` only keeps them out of the packaged chart).

The OpenShift minor needs no branch of its own: every release carries a row per minor
([OpenShift minors](#openshift-minors)), and the mirror lists are split per minor, so only
the images of the minors you run are transferred.

A **release branch** is for one case only: a KubeVirt line that must be maintained in
parallel, because some clusters cannot move to the next one yet (for example a KubeVirt
minor that drops the Kubernetes version of an OpenShift minor still in the fleet). Name it
after the KubeVirt line, `kubevirt-stack/release-1.9`, protect it, and cut its tags from it.
Protecting the `kubevirt-stack/v*` tags against deletion and moves is a GitHub ruleset
(repository settings, an admin's job).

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
