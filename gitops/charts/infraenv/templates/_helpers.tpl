{{/*
How this chart decides what to render: which InfraEnvs, their names and agent labels.
The InfraEnv itself is in infraenv.yaml. README.md is the user guide; this is the mechanism.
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
       infraEnvs.<key> with zoned: false -> <key> once, no zone (a fleet flavor whose servers
                             can't be zoned); flavor and size are still read from the name.
       legacyInfraEnvs.<key> -> <key> once, no zone (the legacy InfraEnvs of one cluster).
     A key in both renders both, and each entry's fields apply only to what it renders. A
     cluster changes a fleet entry by setting infraEnvs.<key> in its own values file,
     which Helm merges onto the chart's. */ -}}
{{- $sources := list
      (dict "what" "infraEnvs" "zoned" true "map" (.Values.infraEnvs | default dict))
      (dict "what" "legacyInfraEnvs" "zoned" false "map" (.Values.legacyInfraEnvs | default dict)) -}}
{{- $allowed := list "enabled" "zoned" "clusterTypes" "agentLabels" "namespace" "osImageVersion" "ipxeScriptType" "nmstateLabelSelector" -}}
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
{{-         fail (printf "infraenv: %s entry %q has unknown field %q (known: %s)." $what $key $field (join ", " $allowed)) -}}
{{-       end -}}
{{-     end -}}

{{- /* `zoned` belongs to the fleet only: a legacy entry is unzoned by definition, so the field
       there is either redundant or a contradiction. */ -}}
{{-     if hasKey $e "zoned" -}}
{{-       if not $src.zoned -}}
{{-         fail (printf "infraenv: legacyInfraEnvs entry %q sets `zoned`; legacy InfraEnvs are always unzoned. Remove it. For a fleet InfraEnv without a zone use `infraEnvs.%s: { zoned: false }`." $key $key) -}}
{{-       end -}}
{{-       if not (kindIs "bool" (index $e "zoned")) -}}
{{-         fail (printf "infraenv: infraEnvs entry %q: zoned must be true or false (unquoted), got %q" $key (toString (index $e "zoned"))) -}}
{{-       end -}}
{{-     end -}}
{{-     $zoned := and $src.zoned (ternary (index $e "zoned") true (hasKey $e "zoned")) -}}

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
{{-       fail (printf "infraenv: infraEnvs entry %q is not named <flavor>-<size> (`c200-mtl`, `c200-kv32`); the chart appends the zone (unless `zoned: false`). For a name outside the convention use `legacyInfraEnvs`." $key) -}}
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
{{- /* Legacy: the exact name, no zone, and exactly the labels the entry writes. */ -}}
{{-         $plan = append $plan (dict "entry" $e "name" $key "key" (printf "%s.%s" $what $key) "labels" (deepCopy $agentLabels)) -}}
{{-       else -}}
{{- /* Fleet. Flavor and size from the name are defaults: a value the entry writes wins. The
       zone label is never the entry's: a zoned entry renders one InfraEnv per zone, so one
       written value would be wrong on all but one; an unzoned entry has no zone at all. */ -}}
{{-         if hasKey $agentLabels "topology.kubernetes.io/zone" -}}
{{-           if $zoned -}}
{{-             fail (printf "infraenv: infraEnvs entry %q sets agentLabels topology.kubernetes.io/zone. The chart sets it per InfraEnv (one per zone), so a single value would be wrong on the others. Remove it." $key) -}}
{{-           else -}}
{{-             fail (printf "infraenv: infraEnvs entry %q is `zoned: false` but sets agentLabels topology.kubernetes.io/zone. An unzoned InfraEnv has no zone. Remove the label, or drop `zoned: false`." $key) -}}
{{-           end -}}
{{-         end -}}
{{-         $base := merge (deepCopy $agentLabels) (dict "redbull.io/flavor" $flavor "redbull.io/size" $size) -}}
{{-         if not $zoned -}}
{{- /* Unzoned fleet entry: <key> once, on whichever cluster type it renders for. */ -}}
{{-           $plan = append $plan (dict "entry" $e "name" $key "key" (printf "%s.%s" $what $key) "labels" $base) -}}
{{-         else -}}
{{-         range (ternary $zones (list $clusterZone) (eq $type "mce")) -}}
{{-           $plan = append $plan (dict "entry" $e "name" (printf "%s-%s" $key .) "key" (printf "%s.%s" $what $key) "labels" (merge (dict "topology.kubernetes.io/zone" (toString .)) $base)) -}}
{{-         end -}}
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
