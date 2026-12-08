{{/*
How this chart decides what to render. README.md is the user guide; this is the mechanism.
*/}}

{{/*
infraenv.clusterZone: the zone of the cluster this renders for when it is a SEED, "" for an MCE.

day2's deployApp.yaml passes the MCE's (or seed's) folder name as global.cluster.name. A seed
carries its zone in its name, `ocp4-<lifecycle>-seed-<site>-<azN>-<id>` (workflows'
shared/cluster_names.py, `_ZONED`); the site may have several words (`bat-yam`), so the zone
is found from the END of the name. Fails closed: a name that says `-seed-` but cannot be
parsed must never render MCE-style (every zone, plus legacy InfraEnvs).
*/}}
{{- define "infraenv.clusterZone" -}}
{{- $name := dig "cluster" "name" "" (.Values.global | default dict) | toString -}}
{{- $seed := "^ocp4-[a-z0-9]+-seed-[a-z0-9]+(?:-[a-z0-9]+)*-(az[1-9][0-9]*)-[a-z]$" -}}
{{- if regexMatch $seed $name -}}
{{-   $zone := regexReplaceAll $seed $name "${1}" -}}
{{-   if not (regexMatch "^az[1-9][0-9]*$" $zone) -}}
{{-     fail (printf "infraenv: could not read the zone of seed %q (got %q)" $name $zone) -}}
{{-   end -}}
{{-   $zone -}}
{{- else if contains "-seed-" $name -}}
{{-   fail (printf "infraenv: cluster %q looks like a seed but is not named ocp4-<lifecycle>-seed-<site>-<azN>-<id> (e.g. ocp4-prod-seed-site1-az1-a), so its zone is unknown. Refusing to render it as an MCE." $name) -}}
{{- end -}}
{{- end -}}

{{/*
infraenv.object: one InfraEnv. Takes a dict: root (the chart's top context), entry (the
values entry), name (the rendered name), labels (the agentLabels to set besides the site).
With labels equal to the entry's agentLabels it renders exactly what the chart rendered
before the zones were introduced, so a legacy InfraEnv does not change.
*/}}
{{- define "infraenv.object" -}}
{{- $root := .root -}}
{{- $e := .entry -}}
apiVersion: agent-install.openshift.io/v1beta1
kind: InfraEnv
metadata:
  annotations:
    {{- if $root.Values.ironicAgentImage }}
    infraenv.agent-install.openshift.io/ironic-agent-image-override: {{ $root.Values.ironicAgentImage }}
    {{- end }}
  name: {{ .name }}
  namespace: {{ $e.namespace | default "inventory" }}
  finalizers:
    - infraenv.agent-install.openshift.io/ai-deprovision
  labels:
    networkType: dhcp
spec:
  osImageVersion: {{ $e.osImageVersion | default $root.Values.osImageVersion }}
  agentLabels:
    redbull.io/site: {{ $root.Values.site }}
    {{- range $key, $value := .labels }}
    {{ $key }}: {{ $value | quote }}
    {{- end }}
  additionalTrustBundle: ...
  additionalNTPSources: ...
  ipxeScriptType: {{ $e.ipxeScriptType | default "DiscoveryImageAlways" }}
  ignitionConfigOverride: ...
  cpuArchitecture: x86_64
  sshAuthorizedKey: ...
  pullSecretRef:
    name: pull-secret
  nmStateConfigLabelSelector:
    matchLabels:
      infraenvs.agent-install.openshift.io: {{ .name }}
      {{- range $e.nmstateLabelSelector }}
      {{ .key }}: {{ .value }}
      {{- end }}
{{- end -}}

{{/*
infraenv.plan: every InfraEnv this cluster gets, as a JSON list of {entry, name, key, labels},
in key order. Validates the values on the way; every rule fails the render with a message
naming the entry, because a failed render changes nothing on the cluster while a silently
wrong one is pruned.
*/}}
{{- define "infraenv.plan" -}}
{{- if hasKey .Values "InfraEnv" -}}
{{-   fail "infraenv: the `InfraEnv:` list is gone. Zoned InfraEnvs go in the `infraEnvs:` map (the chart's values.yaml), a cluster's legacy unzoned ones in a `legacyInfraEnvs:` map, both keyed by name (`c201-mtl: {}`). Remove `InfraEnv:` from every values file (see README.md)." -}}
{{- end -}}

{{- $zones := .Values.zones | default list -}}
{{- if not (kindIs "slice" $zones) -}}
{{-   fail "infraenv: `zones` must be a list, e.g. [az1, az2, az3]" -}}
{{- end -}}
{{- range $zones -}}
{{-   if not (regexMatch "^az[1-9][0-9]*$" (toString .)) -}}
{{-     fail (printf "infraenv: zone %q in `zones` is not az<N> (az1, az2, ...)" (toString .)) -}}
{{-   end -}}
{{- end -}}

{{- $clusterZone := include "infraenv.clusterZone" . -}}
{{- $type := ternary "seed" "mce" (ne $clusterZone "") -}}

{{- /* The map decides what an entry renders; the two maps are never merged.
       infraEnvs.<key>       -> <key>-<zone>: every zone of `zones` on an MCE, its own on a seed.
       legacyInfraEnvs.<key> -> <key> once, no zone (the legacy InfraEnvs of one cluster).
     A key in both renders both, and each entry's fields apply only to what it renders. A
     cluster changes a fleet entry by setting infraEnvs.<key> in its own values file,
     which Helm merges onto the chart's. */ -}}
{{- $sources := list
      (dict "what" "infraEnvs" "zoned" true "map" (.Values.infraEnvs | default dict))
      (dict "what" "legacyInfraEnvs" "zoned" false "map" (.Values.legacyInfraEnvs | default dict)) -}}
{{- $allowed := list "enabled" "clusterTypes" "agentLabels" "namespace" "osImageVersion" "ipxeScriptType" "nmstateLabelSelector" -}}
{{- $convention := "^([a-z][0-9a-z]*)-(mtl|kv[1-9][0-9]*)$" -}}
{{- $plan := list -}}
{{- $seen := dict -}}

{{- range $src := $sources -}}
{{-   $what := $src.what -}}
{{-   if not (kindIs "map" $src.map) -}}
{{-     fail (printf "infraenv: `%s` must be a map keyed by InfraEnv name, e.g. `c201-mtl: {}`" $what) -}}
{{-   end -}}
{{-   range $key, $e := $src.map -}}
{{-     if kindIs "invalid" $e -}}
{{-       fail (printf "infraenv: %s entry %q is empty (null). Write `%s: {}` to declare it, or `%s: { enabled: false }` to drop it on this cluster." $what $key $key $key) -}}
{{-     end -}}
{{-     if not (kindIs "map" $e) -}}
{{-       fail (printf "infraenv: %s entry %q must be a map of fields, e.g. `%s: {}`" $what $key $key) -}}
{{-     end -}}
{{-     range $field, $_ := $e -}}
{{-       if not (has $field $allowed) -}}
{{-         fail (printf "infraenv: %s entry %q has unknown field %q (known: %s). Whether an InfraEnv is zoned depends only on the map it is under." $what $key $field (join ", " $allowed)) -}}
{{-       end -}}
{{-     end -}}

{{-     $agentLabels := $e.agentLabels | default dict -}}
{{-     if not (kindIs "map" $agentLabels) -}}
{{-       fail (printf "infraenv: %s entry %q: agentLabels must be a map" $what $key) -}}
{{-     end -}}
{{-     if hasKey $agentLabels "redbull.io/site" -}}
{{-       fail (printf "infraenv: %s entry %q sets redbull.io/site in agentLabels; the chart sets it from the `site` parameter. Remove it (when copying labels from a live InfraEnv, drop that key)." $what $key) -}}
{{-     end -}}

{{- /* Only a fleet (zoned) key is read for its flavor and size. A legacy key's shape can't be
       predicted, so nothing is derived from it: its labels are what the entry writes. */ -}}
{{-     $flavor := "" -}}
{{-     $size := "" -}}
{{-     $named := and $src.zoned (regexMatch $convention $key) -}}
{{-     if $named -}}
{{-       $flavor = regexReplaceAll $convention $key "${1}" -}}
{{-       $size = regexReplaceAll $convention $key "${2}" -}}
{{-     end -}}
{{-     if and $src.zoned (not $named) -}}
{{-       fail (printf "infraenv: infraEnvs entry %q is not named <flavor>-<size> (`c200-mtl`, `c200-kv32`); the chart appends the zone. For a name outside the convention use `legacyInfraEnvs` (unzoned)." $key) -}}
{{-     end -}}

{{-     $defaultTypes := ternary (list "mce") (list "mce" "seed") (hasPrefix "kv" $size) -}}
{{-     $types := ternary (index $e "clusterTypes") $defaultTypes (hasKey $e "clusterTypes") -}}
{{-     if not (kindIs "slice" $types) -}}
{{-       fail (printf "infraenv: %s entry %q: clusterTypes must be a list, e.g. [mce] or [seed]" $what $key) -}}
{{-     end -}}
{{-     range $types -}}
{{-       if not (has (toString .) (list "mce" "seed")) -}}
{{-         fail (printf "infraenv: %s entry %q: clusterTypes item %q is not `mce` or `seed`" $what $key (toString .)) -}}
{{-       end -}}
{{-     end -}}
{{-     $enabled := ternary (index $e "enabled") true (hasKey $e "enabled") -}}

{{-     if and $enabled (has $type $types) -}}
{{-       if not $src.zoned -}}
{{- /* The exact name, no zone, and exactly the labels the entry writes. */ -}}
{{-         $plan = append $plan (dict "entry" $e "name" $key "key" (printf "%s.%s" $what $key) "labels" (deepCopy $agentLabels)) -}}
{{-       else -}}
{{- /* Flavor and size from the name are defaults: a value the entry writes wins. The zone is
       the chart's: the entry renders one InfraEnv per zone, so one written value would be
       wrong on all but one of them. */ -}}
{{-         if hasKey $agentLabels "topology.kubernetes.io/zone" -}}
{{-           fail (printf "infraenv: infraEnvs entry %q sets agentLabels topology.kubernetes.io/zone. The chart sets it per InfraEnv (one per zone), so a single value would be wrong on the others. Remove it." $key) -}}
{{-         end -}}
{{-         $base := merge (deepCopy $agentLabels) (dict "redbull.io/flavor" $flavor "redbull.io/size" $size) -}}
{{-         range (ternary $zones (list $clusterZone) (eq $type "mce")) -}}
{{-           $plan = append $plan (dict "entry" $e "name" (printf "%s-%s" $key .) "key" (printf "%s.%s" $what $key) "labels" (merge (dict "topology.kubernetes.io/zone" (toString .)) $base)) -}}
{{-         end -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}

{{- range $plan -}}
{{-   if hasKey $seen .name -}}
{{-     fail (printf "infraenv: InfraEnv %q would be rendered twice (by %s and %s). Rename one of them." .name (index $seen .name) .key) -}}
{{-   end -}}
{{-   $_ := set $seen .name .key -}}
{{- end -}}
{{- toJson $plan -}}
{{- end -}}
