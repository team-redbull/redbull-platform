# infraenv

Deploys the InfraEnvs of **MCE clusters** and **seed clusters**. Both kinds get the chart
from the same day2 path, `defaults/mces/infraenv`.

- **`infraEnvs`** (the chart's `values.yaml`) holds the **fleet** InfraEnvs. You declare
  each one once, as `<flavor>-<size>`, and the chart adds the zone and works out what each
  cluster gets. A flavor whose servers can't be zoned sets `zoned: false` and renders as
  plain `<flavor>-<size>`, with no zone.
- **`legacyInfraEnvs`** (a cluster's values file) holds the **legacy, unzoned** InfraEnvs of that
  cluster, under their exact names.

You only ever edit values files. This page covers everything you can set.

- [1. What it deploys](#1-what-it-deploys)
- [2. MCE or seed](#2-mce-or-seed)
- [3. Where the values come from](#3-where-the-values-come-from)
- [4. Field reference](#4-field-reference)
- [5. Recipes](#5-recipes)
- [6. What renders where: a worked example](#6-what-renders-where-a-worked-example)
- [7. Errors](#7-errors)
- [8. Dangers](#8-dangers)
- [9. day2 wiring](#9-day2-wiring)

## 1. What it deploys

An InfraEnv is named `<flavor>-<size>-<zone>`:

| part | values | example |
|---|---|---|
| flavor | a letter, then lowercase letters and digits | `c200`, `c206n` |
| size | `mtl` for bare metal, `kv<cpu>` for KubeVirt VMs with `<cpu>` vCPUs | `mtl`, `kv32` |
| zone | `az<N>` | `az1` |

So `c200-mtl-az1` holds bare-metal `c200` servers in zone `az1`. A fleet entry with
`zoned: false` (§4) has no zone part: `c300-mtl` holds bare-metal `c300` servers that can't be
zoned.

Every InfraEnv gives its agents these labels:

| label | value |
|---|---|
| `redbull.io/site` | the `site` chart parameter, set by day2 |
| `redbull.io/flavor` | **fleet** (`infraEnvs`, zoned or not): from the name, unless you set it. **Legacy** (`legacyInfraEnvs`): what you write. |
| `redbull.io/size` | the same as flavor |
| `topology.kubernetes.io/zone` | **zoned fleet**: always the chart's, one per zone. **Unzoned fleet** (`zoned: false`): none, and you can't set one. **Legacy**: what you write, if anything. |

add-server-to-mce picks servers by these labels, not by the InfraEnv's name, so they must be
right. For a fleet entry the chart derives them, so you normally write none. For a legacy entry
the chart can't tell what its name means, so **you write every label yourself**: at least
`redbull.io/flavor` and `redbull.io/size` on any InfraEnv that receives servers.

## 2. MCE or seed

The chart reads the cluster's name, which day2 passes in for you.

| cluster | name shape | what it gets for each `<flavor>-<size>` |
|---|---|---|
| **seed** | `ocp4-<lifecycle>-seed-<site>-<azN>-<id>`, e.g. `ocp4-prod-seed-site1-az2-a` | one InfraEnv, in **its own zone**: `<flavor>-<size>-az2` |
| **MCE** | anything else, e.g. `ocp4-prod-mce-site1-a` | one InfraEnv **per zone** in `zones`: `-az1`, `-az2`, `-az3` |

A seed is already scoped to one zone, which is why it gets only that zone. An unzoned fleet
entry (`zoned: false`) renders once, as `<flavor>-<size>`, on an MCE and on a seed alike.

By default, a fleet `kv<cpu>` (VM) size renders on **MCEs only**, because VM InfraEnvs live on
MCEs. Every other fleet size, and every legacy entry, renders on both. You can change this per
entry with `clusterTypes` (§4).

If a name contains `-seed-` but doesn't match the shape above, the render **fails**. The chart
never guesses that it's an MCE.

## 3. Where the values come from

**The map an entry is under decides what it renders**, and in `infraEnvs`, so does `zoned`.

| map | renders | usually set in |
|---|---|---|
| `infraEnvs.<key>` | **zoned**: `<key>-<zone>`, one per zone on an MCE, its own zone on a seed | the chart's `values.yaml` |
| `infraEnvs.<key>` with `zoned: false` | **unzoned fleet**: `<key>` once, with no zone; labels still come from the name | the chart's `values.yaml` |
| `legacyInfraEnvs.<key>` | **legacy**: `<key>` once, with no zone; labels are only what you write | one cluster's values file |

Unzoned fleet and legacy both render `<key>` with no zone. The difference is who it is for:
an unzoned fleet entry is a current flavor every cluster gets (servers that can't be zoned),
with labels from its name; a legacy entry is an old InfraEnv one cluster keeps, with labels
you write.

The two maps are independent. A key in both renders both, for example the fleet's
`c201-mtl-az1/2/3` **and** the old `c201-mtl`. Each entry's fields apply only to what that
entry renders.

day2 renders the chart with a chain of values files, each applied on top of the ones before
it. These are the ones that matter here:

| order | file | what goes in it |
|---|---|---|
| 1 | the chart's `values.yaml` | **the fleet**: `zones` and `infraEnvs` |
| 2 | sig `operators/infraenv/ocp-versions/<x.y>/values.yaml` | `osImageVersion`, `ironicAgentImage` |
| 3 | sig `defaults/mces/infraenv/values-<cluster>.yaml` | **one cluster**: its `legacyInfraEnvs`, and any change to a fleet entry under `infraEnvs` |

`<cluster>` is the cluster's folder name under `sites/<site>/<env>/mces/`, for example
`values-ocp4-prod-mce-site1-a.yaml`. The cluster's own
`sites/<site>/<env>/mces/<cluster>/in-cluster/infraenv/values.yaml` also works, because it
comes later in the chain. Pick one place per cluster.

Both maps are keyed by name because maps **merge** across values files, and lists don't.
Writing `infraEnvs.c206d-mtl` in a cluster's file changes only the fields you write, on
that cluster only; the rest of the fleet stays as it is.

## 4. Field reference

These keys go at the top level of a values file:

| key | default | meaning |
|---|---|---|
| `zones` | `[az1, az2, az3]` | the zones an MCE renders each fleet entry in |
| `infraEnvs` | the chart's fleet | fleet InfraEnvs, zoned unless `zoned: false`. A cluster file can change or add entries for that cluster only. |
| `legacyInfraEnvs` | `{}` | legacy, unzoned InfraEnvs of one cluster |
| `osImageVersion`, `ironicAgentImage` | from the sig's `ocp-versions/` | apply to every InfraEnv |

The same fields work in both maps:

| field | default | meaning |
|---|---|---|
| `enabled` | `true` | `false` drops the entry on this cluster. Use it to remove an entry, never `null` (§7). |
| `zoned` | `true` | **`infraEnvs` only.** `false` renders `<key>` once, with no zone and no zone label, for servers that can't be zoned. Flavor and size still come from the name. Unquoted `true`/`false` only. Setting it in `legacyInfraEnvs` fails: those are always unzoned. Changing it renames the InfraEnvs (§8). |
| `clusterTypes` | `[mce]` for an `infraEnvs` key with a `kv<cpu>` size, zoned or not; `[mce, seed]` otherwise, including every `legacyInfraEnvs` entry | where the entry renders: a list of `mce` and/or `seed`. A value you set always wins. |
| `agentLabels` | `{}` | agent labels. **`infraEnvs`:** flavor and size come from the name unless you set them here (yours win). The zone label is the chart's, and setting it fails: on a zoned entry one value can't be right for every zone, and a `zoned: false` entry has no zone. **`legacyInfraEnvs`:** the labels are exactly what you write here; nothing comes from the name. Never set `redbull.io/site`. |
| `namespace` | `inventory` | |
| `osImageVersion` | the top-level `osImageVersion` | overrides it for this entry |
| `ipxeScriptType` | `DiscoveryImageAlways` | |
| `nmstateLabelSelector` | none | extra `{key, value}` pairs for `nmStateConfigLabelSelector`. The selector always includes `infraenvs.agent-install.openshift.io: <rendered name>`. |

An `infraEnvs` key must be `<flavor>-<size>`, zoned or not. A `legacyInfraEnvs` key can be any name.

Maps inside an entry (`agentLabels`) merge across files. **Lists** (`clusterTypes`,
`nmstateLabelSelector`) are **replaced** by the later file.

## 5. Recipes

The first four recipes edit the chart's `values.yaml`. The rest edit a cluster's file,
`defaults/mces/infraenv/values-<cluster>.yaml`.

**Add a flavor to the whole fleet.** Every MCE gets `c207-mtl-az1/2/3`, and every seed gets
`c207-mtl-<its zone>`.
```yaml
infraEnvs:
  c207-mtl: {}
```

**Add a VM size.** It goes to MCEs only, with no extra setting needed.
```yaml
infraEnvs:
  c200-kv32: {}
```

**Add a seed-only flavor.**
```yaml
infraEnvs:
  c210-mtl: { clusterTypes: [seed] }
```

**Add a flavor whose servers can't be zoned.** Every MCE and every seed gets one `c300-mtl`,
with `redbull.io/flavor: c300` and `redbull.io/size: mtl` and no zone label. This is a current
flavor, not a legacy one: it belongs in the fleet, so don't put it under `legacyInfraEnvs`.
```yaml
infraEnvs:
  c300-mtl: { zoned: false }
```

**Keep an old, unzoned InfraEnv that still holds hosts.** This keeps `c201-mtl` beside the
fleet's `c201-mtl-az1/2/3`, on this cluster only. Write the labels it has today: copy them
from the old `InfraEnv:` list, so the InfraEnv stays exactly as it is. The same works for an
old InfraEnv whose flavor is no longer in the fleet.
```yaml
legacyInfraEnvs:
  c201-mtl:
    agentLabels:
      redbull.io/flavor: c201
      redbull.io/size: mtl
```

**Keep or add an InfraEnv outside the convention.** It renders once, under exactly this name,
with only the labels you write (plus `redbull.io/site`), like every legacy entry.
```yaml
legacyInfraEnvs:
  classic-baremetal:
    agentLabels:
      redbull.io/flavor: classic
      redbull.io/size: mtl
```

**Drop a fleet entry on this cluster.** None of `c206d-mtl-*` render here.
```yaml
infraEnvs:
  c206d-mtl: { enabled: false }
```

**Change a fleet entry on this cluster.** This affects only this cluster's `c201-mtl-*`, not an
`legacyInfraEnvs.c201-mtl`.
```yaml
infraEnvs:
  c201-mtl:
    osImageVersion: 4.22.0
```

**Give a fleet entry a label that differs from its name.** A flavor or size you write replaces
the one the chart reads from the name. In the chart's `values.yaml` this applies to the whole
fleet; in a cluster's file, to that cluster only. Here `c201-mtl-az*` get
`redbull.io/flavor: c201x`.
```yaml
infraEnvs:
  c201-mtl:
    agentLabels:
      redbull.io/flavor: c201x
```

**Add a zoned InfraEnv on this cluster only, in every zone.** Put the key under
`infraEnvs` in the cluster's file. Helm merges it onto the fleet for this cluster only, so
this MCE gets `c999-mtl-az1/2/3` (a seed would get its own zone) and no other cluster changes.
The labels come from the name.
```yaml
infraEnvs:
  c999-mtl: {}
```

**Add a zoned InfraEnv on this cluster only, in one zone.** Put the full name under
`legacyInfraEnvs`. It renders exactly `c999-mtl-az1`, on this cluster only. Like every legacy
entry it gets no labels from its name, so write all three. Without the zone label,
add-server-to-mce can't tell which zone the InfraEnv's servers are in.
```yaml
legacyInfraEnvs:
  c999-mtl-az1:
    agentLabels:
      redbull.io/flavor: c999
      redbull.io/size: mtl
      topology.kubernetes.io/zone: az1
```
Don't combine the two recipes for the same flavor on one cluster: both would render
`c999-mtl-az1`, and the render fails with `would be rendered twice` (§7). To get only some of
the zones, list each zoned name under `legacyInfraEnvs`, as in this recipe.

**Retire a legacy InfraEnv.**
1. Move its hosts off it, then check that it is empty:
   `oc get agents -A -l infraenvs.agent-install.openshift.io=c201-mtl`, plus any BareMetalHost
   that points at it.
2. Remove its key from the cluster's `legacyInfraEnvs`. The next sync deletes the InfraEnv (§8). The
   fleet's zoned InfraEnvs with the same key stay.

## 6. What renders where: a worked example

The chart's `values.yaml`:
```yaml
zones: [az1, az2, az3]
infraEnvs:
  c201-mtl: {}
  c206d-mtl: {}
  c200-kv32: {}
```
`values-ocp4-prod-mce-site1-a.yaml`:
```yaml
infraEnvs:
  c206d-mtl: { enabled: false }
legacyInfraEnvs:
  c201-mtl:
    agentLabels: { redbull.io/flavor: c201, redbull.io/size: mtl }
  classic-baremetal:
    agentLabels: { redbull.io/flavor: classic, redbull.io/size: mtl }
```

To check a change before pushing, render it locally. Pass the cluster's name, and the files in
the same order as day2:
```bash
helm template infraenv . -n inventory --set site=site1 \
  --set-string global.cluster.name=ocp4-prod-mce-site1-a \
  -f <ocp-versions values> -f values-ocp4-prod-mce-site1-a.yaml
```

## 7. Errors

The chart refuses to render anything it isn't sure of. A failed render changes nothing on the
cluster; a wrong one would be applied, and possibly pruned. Each message starts with
`infraenv:` and names the map and the entry.

| message says | cause | fix |
|---|---|---|
| `looks like a seed but is not named ocp4-<lifecycle>-seed-<site>-<azN>-<id>` | a seed name without a readable zone | name the seed by the convention |
| `zone "x" in zones is not az<N>` | a bad `zones` item | use `az1`, `az2`, … |
| `the InfraEnv: list is gone` | an old-style `InfraEnv:` list in some values file | move its entries to `infraEnvs` (zoned) or `legacyInfraEnvs` (legacy), and delete `InfraEnv:` |
| `entry "X" is empty (null)` | a bare `X:` with nothing after it | write `X: {}`, or `X: { enabled: false }` to drop it |
| `infraEnvs entry "X" is not named <flavor>-<size>` | a fleet key outside the convention | rename it, or move it to `legacyInfraEnvs` (unzoned) |
| `infraEnvs entry "X" is zoned: false but sets agentLabels topology.kubernetes.io/zone` | a zone label on an unzoned fleet entry | remove the label, or drop `zoned: false` if the servers are zoned after all |
| `zoned must be true or false` | `zoned: "false"` (quoted) or another non-boolean | write `zoned: false`, unquoted |
| `legacyInfraEnvs entry "X" sets zoned` | `zoned` under `legacyInfraEnvs`, which is always unzoned | remove it; for a current flavor without a zone, use `infraEnvs.X: { zoned: false }` |
| `infraEnvs entry "X" sets agentLabels topology.kubernetes.io/zone` | a zone label on a zoned entry, which renders one InfraEnv per zone, so one value would be wrong on the others | remove it; the chart sets it per InfraEnv. To put a single zone on one cluster, use a `legacyInfraEnvs` entry (§5) |
| `sets redbull.io/site in agentLabels` | often a label copied from a live InfraEnv | remove it; the chart sets it from `site` |
| `would be rendered twice` | two entries produce the same name (for example `legacyInfraEnvs.c201-mtl-az1` beside `infraEnvs.c201-mtl`, or `legacyInfraEnvs.c300-mtl` beside `infraEnvs.c300-mtl: { zoned: false }`) | rename one, or drop the legacy entry if the fleet one replaces it |
| `clusterTypes item "x" is not mce or seed` | a typo, or an unsupported cluster type | use `mce` and/or `seed` |
| `has unknown field "x"` | a typo such as `enabeld`, or an old `legacy` field | fix the spelling (the message lists the known fields) |

There is one mistake the chart **cannot** catch: `infraEnvs: { X: null }` in a values file
outside the chart. Helm deletes that entry before the chart sees it, so `X` silently
disappears from that cluster. Use `infraEnvs: { X: { enabled: false } }` instead.

## 8. Dangers

- **Removing an InfraEnv deletes it.** Each of these removes an InfraEnv from the render:
  - deleting an entry, from either map;
  - setting `enabled: false`;
  - changing `clusterTypes` or `zones`;
  - renaming a key;
  - moving a key from one map to the other (`c203-mtl` becomes `c203-mtl-az1/2/3`, or the
    reverse);
  - changing `zoned` on a fleet entry (`c300-mtl` becomes `c300-mtl-az1/2/3`, or the reverse).
    In the chart's `values.yaml` that happens on every cluster at once.
  
  On the next sync with prune, Argo deletes that InfraEnv (through its `ai-deprovision`
  finalizer), and with auto-sync that happens by itself. Check first that it holds no hosts:
  `oc get agents -A -l infraenvs.agent-install.openshift.io=<name>`.
- **A misnamed cluster file is silently ignored.** day2 renders with
  `ignoreMissingValueFiles: true`. If `values-<cluster>.yaml` has a typo in the cluster name,
  or the cluster's folder is renamed, the file is skipped without an error. Every legacy
  InfraEnv in it stops rendering and is pruned on the next sync, and its fleet changes are
  undone. Copy the cluster name from its folder, and read the sync diff.
- **`infraEnvs` in a file every cluster reads changes the fleet everywhere.** For example,
  `defaults/mces/infraenv/values.yaml` applies to every MCE and seed of the sig. Fleet-wide
  changes belong in the chart; put per-cluster changes in that cluster's file.
- **A seed renders whatever its file lists.** Seeds normally get fleet InfraEnvs only, but a
  `legacyInfraEnvs` key in a seed's file, or in a file every cluster reads, renders on the seed too.
- **Adopting an InfraEnv created by hand.** If you list an InfraEnv that wasn't created by this
  chart (for example one made with `oc apply`), Argo takes it over and rewrites its spec with
  this chart's (trust bundle, NTP, ignition, iPXE type). Review that diff before syncing.

## 9. day2 wiring

Per the day2 rule, the operator file is documented here and lives only in the sig. The
example uses the air-gapped host's placeholder; set your own.

`operators/infraenv/infraenv.yaml`:
```yaml
projectNamespace: inventory
repourl: 'https://<git-host>/<group>/helm-charts/infraenv.git'
targetRevision: main
chartParameters:
  - name: site
    value: '{{ .Values.site }}'
syncPolicy:
  # Manual sync: read the diff, then sync. To automate, add
  #   automated: { selfHeal: true, prune: true }
  # and read §8 first.
  syncOptions:
    - CreateNamespace=true
    - ServerSideApply=true
```
`operators/infraenv/ocp-versions/<x.y>/values.yaml` holds `osImageVersion` and
`ironicAgentImage`. `defaults/mces/infraenv/` enables the chart on every MCE and seed of the
sig, and holds the per-cluster `values-<cluster>.yaml` files.
