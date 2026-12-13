{{/*
Common labels.
*/}}
{{- define "kvk.labels" -}}
app.kubernetes.io/name: kubevirt-kyverno
app.kubernetes.io/part-of: kubevirt-kyverno
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end }}

{{/*
Check global values once, so a typo fails the render with a clear message instead of
producing a policy that silently matches nothing.
*/}}
{{- define "kvk.validate" -}}
{{- $g := .Values.global -}}
{{- $t := $g.webhookTimeoutSeconds | int -}}
{{- if or (lt $t 1) (gt $t 30) -}}
{{- fail "global.webhookTimeoutSeconds must be between 1 and 30" -}}
{{- end -}}
{{- range $k := list "allowDeletion" "allowEdit" -}}
{{- $v := index ($g.labels | default dict) $k | toString -}}
{{- if not (regexMatch "^([a-z0-9]([-a-z0-9.]*[a-z0-9])?/)?[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$" $v) -}}
{{- fail (printf "global.labels.%s must be a valid label key, got %q" $k $v) -}}
{{- end -}}
{{- end -}}
{{- range $k := list "vmDeleters" "vmEditors" "gitops" -}}
{{- $l := index $.Values.identities $k -}}
{{- if and $l (not (kindIs "slice" $l)) -}}
{{- fail (printf "identities.%s must be a list of usernames" $k) -}}
{{- end -}}
{{- end -}}
{{- if and .Values.vmDelete.enabled (not .Values.vmDelete.requireCreatedByLabel) -}}
{{- fail "vmDelete.requireCreatedByLabel must be set: it limits identities.vmDeleters to VMs a workflow created" -}}
{{- end -}}
{{- end }}

{{/*
A list value as a CEL list literal. Drops empty entries, so `--set x={}` (which Helm
turns into [""]) cannot exempt the empty username.
*/}}
{{- define "kvk.celList" -}}
{{- if and . (not (kindIs "slice" .)) -}}
{{- fail (printf "expected a list of names (identities.*, global.system.*, nad.namespaces), got %q" (toString .)) -}}
{{- end -}}
{{- $out := list -}}
{{- range . | default list -}}
{{- if . -}}{{- $out = append $out (toString .) -}}{{- end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end }}

{{/*
validationActions, failurePolicy, evaluation and webhook timeout of an admission policy.
Call with (dict "root" $ "p" <policy values>).
*/}}
{{- define "kvk.commonSpec" -}}
{{- $g := .root.Values.global -}}
{{- $action := .p.action | default $g.action -}}
{{- $fp := .p.failurePolicy | default $g.failurePolicy -}}
{{- if not (has $action (list "Deny" "Warn" "Audit")) -}}
{{- fail (printf "action must be Deny, Warn or Audit, got %q" $action) -}}
{{- end -}}
{{- if not (has $fp (list "Ignore" "Fail")) -}}
{{- fail (printf "failurePolicy must be Ignore or Fail, got %q" $fp) -}}
{{- end -}}
validationActions:
  - {{ $action }}
failurePolicy: {{ $fp }}
evaluation:
  admission:
    enabled: true
  background:
    enabled: false
webhookConfiguration:
  timeoutSeconds: {{ $g.webhookTimeoutSeconds | int }}
{{- end }}

{{/*
Match condition that skips cluster components (global.system). Kyverno hands match
conditions to the API server, so these requests never reach Kyverno at all.
identities.gitops is never treated as a system component, even under a system prefix.
*/}}
{{- define "kvk.notSystem" -}}
- name: not-a-system-component
  expression: >-
    request.userInfo.username in {{ include "kvk.celList" .Values.identities.gitops }} ||
    (!(request.userInfo.username in {{ include "kvk.celList" .Values.global.system.users }}) &&
    !({{ include "kvk.celList" .Values.global.system.userPrefixes }}.exists(p, request.userInfo.username.startsWith(p))))
{{- end }}

{{/*
CEL: is the label (a key in global.labels) set to "true" on the given object?
Call with (dict "obj" "<CEL object>" "key" "<label key>").
*/}}
{{- define "kvk.hasLabel" -}}
{{ .obj }}.?metadata.?labels[?'{{ .key }}'].orValue('') == 'true'
{{- end }}

{{/*
CEL: `oc label` command that sets the label on the object being deleted/updated.
Call with (dict "resource" "<oc resource name>" "key" "<label key>" "namespaced" true|false).
*/}}
{{- define "kvk.labelCmd" -}}
'oc label {{ .resource }} ' + oldObject.metadata.name + {{ if .namespaced }}' -n ' + oldObject.metadata.namespace + {{ end }}' {{ .key }}=true'
{{- end }}
