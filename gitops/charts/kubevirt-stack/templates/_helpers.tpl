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

{{/* repository:tag of an image map. */}}
{{- define "kvstack.image" -}}
{{- printf "%s:%s" .repository (toString .tag) -}}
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
