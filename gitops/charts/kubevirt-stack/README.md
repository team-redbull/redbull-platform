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
  digests the templates render, and the image lists and day1 lines for the air-gapped side
  ([Air-gapped](#air-gapped-hosted-kv-clusters)).
- `pull-images.sh`, `push-images.sh`: save the images as tar files (connected side, podman)
  and push them to the mirror registry (air-gapped side, skopeo), digests kept.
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
4. The console plugin and `oc` follow the **OpenShift version**, not KubeVirt: leave them
   unless the fleet moves to a new OpenShift version ([OpenShift version](#openshift-version)).
   Take `consolePlugin.proxy.image.tag` from the same HCO
   release, unless `values.yaml` says why not (it does for v0.0.14), and after the sync read
   the proxy's log: a TLS error there breaks every VM list in the console, while the plugin
   itself still loads.
5. Render and dry-run against a real cluster (repo CLAUDE.md, "Verifying a chart"):
   ```bash
   helm template kubevirt-stack gitops/charts/kubevirt-stack -n openshift-cnv \
     --set global.cluster.name=<cluster> [-f <the cluster's day2 kubevirt-stack/values.yaml>] \
     | oc apply --dry-run=server -f -
   ```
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
The 1.8.4 to 1.9.1 rehearsal ran with no VMs running. The 0.5.0 to 4.22-1 move (every image
reference changed to a digest) did run it on the lab, with three containerDisk VMs running on
the control-plane node: all three were live-migrated to workers (`kubevirt-evacuation-*`
migrations, Succeeded) with no restart. On clusters whose VMs are hosted-cluster workers,
rehearse it with such VMs running first.

Changing an image's digest is a workload update too: moving from a chart that pulled tags
(0.5.0 and older) to the digest-pinned 4.22-1 changes every image reference, so it moves every
running VM onto the "new" launcher exactly like a KubeVirt upgrade, although the images are
the same.

`./vendor.py --check` re-vendors into a temp dir and fails if `files/upstream/` differs.
It is the check for a hand edit that slipped into `files/`. It is offline for images: it
checks against the pinned digests and does not ask the registries again.

## OpenShift version

Every release is for **one OpenShift version**, which its version number names: `4.22.x` is
for OpenShift 4.22 ([Releases](#releases)). 4.22 is the minimum for kubevirt-stack. Only two
images depend on the OpenShift version: the console plugin (`consolePlugin.image.tag`, built
and tested per console version) and `oc` in the registration Job
(`consolePlugin.register.image.tag`, `oc` supports +/-1 minor). KubeVirt, CDI and
network-addons do not, but KubeVirt must support the cluster's Kubernetes version.

Moving to a new OpenShift version (4.23, or 5.x):

1. Within the current line, release a KubeVirt that supports the new version's Kubernetes as
   well as the current one (Upgrading, above). A cluster keeps its old release from its
   OpenShift upgrade until its day2 `targetRevision` moves, so that release must already run
   on the new Kubernetes.
2. Start the new line on `main`: `version` `X.Y-1` in `Chart.yaml`, both tags set to that
   version's (the newest plugin `vX.Y.z`, the newest OKD `X.Y.0-okd-scos.M-cli`),
   `./vendor.py --update-sums`, the usual checks, tag `kubevirt-stack/vX.Y-1`, carry its images
   across.
3. Per cluster: upgrade OpenShift, then move its `targetRevision` to the new line's tag. The
   plugin is the console's UI only: until then a mismatch can break the Virtualization pages,
   never a running VM.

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

`vendor.py` writes what the air-gapped side needs to `files/upstream/mirror/`: the image list
(`mapping.txt`, source=destination of every image) and the day1 lines
(`image-content-sources.yaml`). The mirror root is `[FILLED]/redbull-docker/kubevirt-stack`
(`upstream.yaml`, `mirror`); `[FILLED]` stays in git and becomes the registry host only on
the air-gapped side.

1. **Save the images** with [`pull-images.sh`](pull-images.sh), on a machine with podman (or
   Docker: `CONTAINER_ENGINE=docker`) and internet; Linux, or macOS with its own bash 3.2. It
   reads the image list of that tag from GitHub:
   ```bash
   ./pull-images.sh --ref kubevirt-stack/v4.22-1
   ```
   It writes `kubevirt-stack-images-kubevirt-stack_v4.22-1/`: `images/<name>.tar`, one per
   image (about 13 GB in all), plus `mapping.txt` and `image-content-sources.yaml`.
   Re-running resumes. Options: `./pull-images.sh --help`.

   **A later release** (one image changed, or a few): run it for the new tag with `--out`
   pointing at the folder you already have. It keeps every tar whose digest still matches,
   saves only the new or changed ones, and lists them in `new-images.txt`; carry those tars
   and the new `mapping.txt` across, and keep the old images in the mirror for clusters still
   on the old release. The tars can travel one by one, any way that copies files: a file copy
   never changes a digest, only `podman load`/`push` does.

   Each tar holds one image in skopeo's `dir:` format, all architectures, manifests byte for
   byte (skopeo runs inside podman, nothing to install). Carry the folder across, the tars
   together or one by one: a file copy never changes a digest.
2. **Push them** with [`push-images.sh`](push-images.sh), on the air-gapped side, from that
   folder (it needs skopeo):
   ```bash
   skopeo login <registry>
   ./push-images.sh <registry>
   ```
   It pushes each image to `<registry>/redbull-docker/kubevirt-stack/<path>:<tag>`
   (`mapping.txt`), then asks the registry for it by the digest the chart pulls and stops on a
   mismatch; it ends with `pushed and checked 34 images`. Never `podman load` + `podman push`:
   they keep one architecture and write a new manifest, so the mirror would hold every image
   under another digest and each pull would miss it (verified with the coredns image).
   Artifactory keeps the digests (checked with the coredns image, both architectures); it
   needs `redbull-docker` reached by repository path, the layout `image-content-sources.yaml`
   expects.
3. **Add the `imageContentSources` lines** of `image-content-sources.yaml` to every KV
   cluster's day1 file, next to the entries it already has (hostedclusters-setup merges the
   mirrors of one source, so an existing `ghcr.io/kubevirt` entry keeps working).
   A change to `imageContentSources` rolls the NodePool (`InPlace`: drain and reboot, node by
   node), so add the lines when the cluster is created, or before kubevirt-stack is installed.
4. **Install the chart**: nothing to set for the mirror.

The lines in `image-content-sources.yaml` change only when `upstream.yaml` `mirror` does,
which `vendor.py` forces only for an image from a new registry or org. A version bump
needs only steps 1 and 2.

## Releases

A release is a git tag in this repo, `kubevirt-stack/vX.Y-N` (`version` in `Chart.yaml`),
the `<chart>/v<version>` form CI uses for the other charts. It marks what was tested, and it
is immutable. The version reads `<OpenShift major>.<OpenShift minor>-<revision>`:

- `X.Y` is the OpenShift version the release is for ([OpenShift version](#openshift-version)).
  There is no third number on purpose: in an OpenShift version it would be the patch, and a
  release does not depend on the OpenShift patch.
- `N` is this chart's revision for that OpenShift version, from 1, and goes up with every
  other change: a KubeVirt/CDI/network-addons upgrade, a fix, a value. `4.22-1` was the first,
  the move to digest-pinned images (0.5.0 before it). A day2 `targetRevision` therefore shows
  a cluster's OpenShift version at a glance.
- Helm and Argo CD (Helm 3.18 and 4.2, checked) accept it and order it right
  (`4.22-2 < 4.22-10 < 5.0-1`). SemVer reads it as a pre-release of `4.22.0`, which matters
  only to a Helm chart *repository* (`helm install --version` ranges skip it without
  `--devel`); day2 installs from git by tag, so it never does.

Publishing a release is what "Installing it with day2" below describes: copy this folder, at
that tag, to the day2 chart repo and tag it `vX.Y-N` there; day2's `targetRevision` names that
tag. Moving a release to the air-gapped side means the chart repo at that tag; its images go
across with `pull-images.sh --ref kubevirt-stack/vX.Y-N`, which reads that tag's image list
(`.helmignore` keeps the list and the script out of the packaged chart, not out of the folder).

`main` carries the newest OpenShift version's line. A **release branch** is only for an older
line that still needs releases while the fleet is mixed (some clusters on 4.22, others already
on 5.0, and a fix both need): cut `kubevirt-stack/release-4.22` from that line's last tag,
protect it, and release `4.22-N` from it. Delete it once no cluster runs that version.
Protecting the branches and the `kubevirt-stack/v*` tags against deletion and moves is a
GitHub ruleset (repository settings, an admin's job).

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
