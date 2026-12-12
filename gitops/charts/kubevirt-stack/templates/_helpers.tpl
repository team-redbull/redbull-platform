{{/*
Labels for everything the chart's own templates render. The vendored upstream files keep
their own labels untouched (vendor.py never re-serialises them).
*/}}
{{- define "kvstack.labels" -}}
app.kubernetes.io/name: kubevirt-stack
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: kubevirt-stack
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- with .Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
The one namespace this chart works in. The vendored files hard-code openshift-cnv and the
console plugin looks for exactly that name, so any other release namespace is a mistake
that would otherwise surface as a half-installed stack. Called from every template.
*/}}
{{- define "kvstack.namespace" -}}
{{- if ne .Release.Namespace "openshift-cnv" -}}
{{- fail (printf "kubevirt-stack must be released into namespace openshift-cnv, not %q: the vendored manifests and the console plugin both hard-code it" .Release.Namespace) -}}
{{- end -}}
openshift-cnv
{{- end }}

{{/*
An image as repository@sha256:<digest>, never by tag: the air-gapped KV clusters are hosted
clusters, whose only mirror API (HostedCluster imageContentSources) redirects digest pulls only.
Takes a dict: root (the chart's root context), image (a values map: repository, tag, digest) and
tag (used when image.tag is empty). The digest is image.digest, else the one pinned for
repository:tag in files/upstream/digests.yaml (vendor.py). Neither fails the render.
*/}}
{{- define "kvstack.image" -}}
{{- $img := .image -}}
{{- $tag := toString ($img.tag | default .tag | default "") -}}
{{- $digest := toString ($img.digest | default "") -}}
{{- if not $digest -}}
{{- $pins := fromYaml (.root.Files.Get "files/upstream/digests.yaml") | default dict -}}
{{- $digest = toString (index $pins (printf "%s:%s" $img.repository $tag) | default "") -}}
{{- end -}}
{{- if not (regexMatch "^sha256:[0-9a-f]{64}$" $digest) -}}
{{- fail (printf "image %s:%s has no pinned digest (a tag pull never reaches the air-gapped mirror): run ./vendor.py --update-sums, or set the image's digest: in values" $img.repository $tag) -}}
{{- end -}}
{{- printf "%s@%s" $img.repository $digest -}}
{{- end }}

{{/*
The OpenShift minor ("4.N") the console plugin and `oc` images follow: consolePlugin.openshiftMinor,
else the cluster's own, from the Kubernetes version the render runs with (Argo CD passes the
destination cluster's; OpenShift 4.N runs Kubernetes 1.(N+13)). Fails without a
consolePlugin.byOpenShift row for it.
*/}}
{{- define "kvstack.openshiftMinor" -}}
{{- $cp := .Values.consolePlugin -}}
{{- $minor := toString ($cp.openshiftMinor | default "") -}}
{{- if not $minor -}}
{{- $kube := regexReplaceAll "[^0-9]" (toString .Capabilities.KubeVersion.Minor) "" -}}
{{- $minor = printf "4.%d" (sub (atoi $kube) 13) -}}
{{- end -}}
{{- if not (hasKey ($cp.byOpenShift | default dict) $minor) -}}
{{- fail (printf "OpenShift %s (rendering for Kubernetes %s) has no row in consolePlugin.byOpenShift: add one and run ./vendor.py --update-sums. A render outside Argo CD must name the cluster's version: --kube-version, or consolePlugin.openshiftMinor" $minor .Capabilities.KubeVersion.Version) -}}
{{- end -}}
{{- $minor -}}
{{- end }}

{{/*
Sync-wave + dry-run annotations for an object whose CRD comes from a vendored operator
file. Wave 1: Argo CD applies the vendored files (wave 0, CRDs included) and waits for
their Deployments to be healthy first. SkipDryRunOnMissingResource covers the first sync,
when the CRD is in the same sync and so unknown to the dry run.
*/}}
{{- define "kvstack.crAnnotations" -}}
argocd.argoproj.io/sync-wave: "1"
argocd.argoproj.io/sync-options: SkipDryRunOnMissingResource=true
{{- end }}

{{/*
KubeMacPool's MAC range, as the `kubeMacPool` block of the NetworkAddonsConfig spec:
65,536 MACs from `0e:<sha256(global.cluster.name)[0:6]>:00:00`, or from networkAddons.macPrefix
when set (values.yaml, networkAddons). The render fails without global.cluster.name, on a
malformed name or prefix, and on a range set by hand in networkAddons.spec.kubeMacPool:
the range has ONE source, so check_mac_ranges.py sees every cluster's real range.
*/}}
{{- define "kvstack.kubeMacPool" -}}
{{- $name := ((.Values.global).cluster).name | default "" -}}
{{- if not $name -}}
{{- fail "global.cluster.name is required: the cluster's day1 file name (e.g. ocp4-prod-kv-five-az1-a), passed by day2. KubeMacPool's MAC range is computed from it (values.yaml, networkAddons)." -}}
{{- end -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $name) -}}
{{- fail (printf "global.cluster.name %q is not a cluster name (lowercase letters, digits and '-'): it must be the cluster's day1 file name, exactly" $name) -}}
{{- end -}}
{{- $kmp := .Values.networkAddons.spec.kubeMacPool | default dict -}}
{{- if or $kmp.rangeStart $kmp.rangeEnd -}}
{{- fail "networkAddons.spec.kubeMacPool must stay empty: the chart computes the range from global.cluster.name. To choose a range, set networkAddons.macPrefix." -}}
{{- end -}}
{{- $prefix := .Values.networkAddons.macPrefix | default "" -}}
{{- if $prefix -}}
{{- if not (regexMatch "^0e(:[0-9a-f]{2}){3}$" $prefix) -}}
{{- fail (printf "networkAddons.macPrefix %q must be four lowercase octets starting with 0e, e.g. 0e:3f:a1:07" $prefix) -}}
{{- end -}}
{{- else -}}
{{- $h := sha256sum $name -}}
{{- $prefix = printf "0e:%s:%s:%s" (substr 0 2 $h) (substr 2 4 $h) (substr 4 6 $h) -}}
{{- end -}}
{{- $out := deepCopy $kmp -}}
{{- $_ := set $out "rangeStart" (printf "%s:00:00" $prefix) -}}
{{- $_ := set $out "rangeEnd" (printf "%s:ff:ff" $prefix) -}}
{{- toYaml $out -}}
{{- end }}
