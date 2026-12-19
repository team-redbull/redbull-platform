{{- define "segments-manager.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "segments-manager.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "segments-manager.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "segments-manager.labels" -}}
helm.sh/chart: {{ include "segments-manager.chart" . }}
{{ include "segments-manager.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "segments-manager.selectorLabels" -}}
app.kubernetes.io/name: {{ include "segments-manager.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- /* The API container's env, shared by the Deployment and the network-import CronJob, whose settings fail fast without the same values. */}}
{{- define "segments-manager.env" -}}
- name: SITE_NETWORKS
  valueFrom:
    configMapKeyRef:
      name: {{ include "segments-manager.fullname" . }}
      key: SITE_NETWORKS
- name: SERVER_PORT
  valueFrom:
    configMapKeyRef:
      name: {{ include "segments-manager.fullname" . }}
      key: SERVER_PORT
- name: MONGODB_DB_NAME
  valueFrom:
    configMapKeyRef:
      name: {{ include "segments-manager.fullname" . }}
      key: MONGODB_DB_NAME
- name: MONGODB_LAYER3_COLLECTION
  valueFrom:
    configMapKeyRef:
      name: {{ include "segments-manager.fullname" . }}
      key: MONGODB_LAYER3_COLLECTION
- name: MONGODB_LAYER2_COLLECTION
  valueFrom:
    configMapKeyRef:
      name: {{ include "segments-manager.fullname" . }}
      key: MONGODB_LAYER2_COLLECTION
# Served as the OpenAPI info.version and in /api/health, so a client
# can tell which build a schema came from.
- name: APP_VERSION
  value: {{ .Values.image.tag | quote }}
- name: MONGODB_URL
  valueFrom:
    secretKeyRef:
      name: {{ if .Values.mongodb.existingSecret }}{{ .Values.mongodb.existingSecret }}{{ else }}{{ include "segments-manager.fullname" . }}-mongodb{{ end }}
      key: {{ if .Values.mongodb.existingSecret }}{{ .Values.mongodb.existingSecretKey | default "mongodb-url" }}{{ else }}mongodb-url{{ end }}
- name: API_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ required "auth.existingSecret is required: create the API-token Secret out-of-band and name it here" .Values.auth.existingSecret }}
      key: {{ .Values.auth.existingSecretKey | default "api-token" }}
{{- range $key := include "segments-manager.networkConfigKeys" . | fromJsonArray }}
- name: {{ $key }}
  valueFrom:
    configMapKeyRef:
      name: {{ include "segments-manager.fullname" $ }}
      key: {{ $key }}
{{- end }}
{{- end }}

{{- /* The ConfigMap's network handoff settings as {key: value}, only those configured, so a values file without `networkHandoff` renders as before. */}}
{{- define "segments-manager.networkConfig" -}}
{{- $nh := .Values.networkHandoff | default dict -}}
{{- $export := $nh.export | default dict -}}
{{- $imp := $nh.import | default dict -}}
{{- $name := $nh.name | default "" | toString -}}
{{- $out := dict -}}
{{- if $name -}}
{{- if or (gt (len $name) 63) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $name)) -}}
{{- fail (printf "networkHandoff.name %q must be lowercase letters, digits and inner hyphens, at most 63 characters." $name) -}}
{{- end -}}
{{- $_ := set $out "NETWORK_NAME" $name -}}
{{- end -}}
{{- if $export.enabled -}}
{{- $_ := set $out "NETWORK_EXPORT_ENABLED" "true" -}}
{{- end -}}
{{- if $imp.enabled -}}
{{- $stale := ternary $imp.staleAfterSeconds 1800 (hasKey $imp "staleAfterSeconds") | int -}}
{{- if le $stale 0 -}}
{{- fail "networkHandoff.import.staleAfterSeconds must be a positive number of seconds." -}}
{{- end -}}
{{- $_ := set $out "NETWORK_IMPORT_STALE_AFTER_SECONDS" ($stale | toString) -}}
{{- end -}}
{{- $out | toJson -}}
{{- end }}

{{- define "segments-manager.networkConfigKeys" -}}
{{- include "segments-manager.networkConfig" . | fromJson | keys | sortAlpha | toJson -}}
{{- end }}

{{- /* A `{name, key}` reference to a Secret or ConfigMap key, checked; prints the key, `default` when unset. Args: list $ref $path $default. */}}
{{- define "segments-manager.keyRef" -}}
{{- $ref := index . 0 -}}
{{- $path := index . 1 -}}
{{- if not (kindIs "map" $ref) -}}
{{- fail (printf "%s must be a map {name, key}, got %q." $path (toString $ref)) -}}
{{- end -}}
{{- if not $ref.name -}}
{{- fail (printf "%s has no `name`." $path) -}}
{{- end -}}
{{- $ref.key | default (index . 2) -}}
{{- end }}

{{- /* NETWORK_IMPORTS as JSON, from networkHandoff.import.networks; fails the render on what the importer would refuse. */}}
{{- define "segments-manager.networkImports" -}}
{{- $nh := .Values.networkHandoff | default dict -}}
{{- $imp := $nh.import | default dict -}}
{{- $own := $nh.name | default "" | toString -}}
{{- $dir := include "segments-manager.networkImportsDir" . -}}
{{- $seen := list -}}
{{- $out := list -}}
{{- range $i, $n := $imp.networks | default list -}}
{{- $name := $n.network | default "" | toString -}}
{{- if not $name -}}
{{- fail (printf "networkHandoff.import.networks[%d] has no `network` name." $i) -}}
{{- end -}}
{{- if or (gt (len $name) 63) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $name)) -}}
{{- fail (printf "networkHandoff.import.networks[%d].network %q must be lowercase letters, digits and inner hyphens, at most 63 characters: it becomes a path segment." $i $name) -}}
{{- end -}}
{{- if has $name $seen -}}
{{- fail (printf "networkHandoff.import.networks lists %q twice." $name) -}}
{{- end -}}
{{- if eq $name $own -}}
{{- fail (printf "networkHandoff.import.networks imports %q, which is networkHandoff.name, this install's own network." $name) -}}
{{- end -}}
{{- if not $n.url -}}
{{- fail (printf "networkHandoff.import.networks[%d] (%s) has no `url`." $i $name) -}}
{{- end -}}
{{- $mode := $n.mode | default "thanos" | toString -}}
{{- if not (has $mode (list "thanos" "direct")) -}}
{{- fail (printf "networkHandoff.import.networks[%d] (%s): mode must be \"thanos\" or \"direct\", got %q." $i $name $mode) -}}
{{- end -}}
{{- if and (hasKey $n "maxAgeSeconds") (lt ($n.maxAgeSeconds | int) 60) -}}
{{- fail (printf "networkHandoff.import.networks[%d] (%s): maxAgeSeconds must be at least 60, and should cover several bridge scrapes." $i $name) -}}
{{- end -}}
{{- if and (hasKey $n "timeoutSeconds") (le ($n.timeoutSeconds | float64) 0.0) -}}
{{- fail (printf "networkHandoff.import.networks[%d] (%s): timeoutSeconds must be positive." $i $name) -}}
{{- end -}}
{{- if not (regexMatch "^[a-zA-Z_][a-zA-Z0-9_]*$" ($n.networkLabel | default "network" | toString)) -}}
{{- fail (printf "networkHandoff.import.networks[%d] (%s): networkLabel must be a Prometheus label name." $i $name) -}}
{{- end -}}
{{- $seen = append $seen $name -}}
{{- $entry := dict
  "network" $name
  "url" ($n.url | toString)
  "mode" $mode
  "insecure_skip_tls_verify" (ternary $n.insecureSkipTlsVerify false (hasKey $n "insecureSkipTlsVerify"))
  "network_label" ($n.networkLabel | default "network" | toString)
  "max_age_seconds" (ternary $n.maxAgeSeconds 900 (hasKey $n "maxAgeSeconds") | int)
-}}
{{- if $n.tokenSecret -}}
{{- $_ := include "segments-manager.keyRef" (list $n.tokenSecret (printf "networkHandoff.import.networks[%d].tokenSecret" $i) "token") -}}
{{- $_ := set $entry "token_file" (printf "%s/%s/token" $dir $name) -}}
{{- end -}}
{{- if $n.caConfigMap -}}
{{- $_ := include "segments-manager.keyRef" (list $n.caConfigMap (printf "networkHandoff.import.networks[%d].caConfigMap" $i) "service-ca.crt") -}}
{{- $_ := set $entry "ca_file" (printf "%s/%s/ca.crt" $dir $name) -}}
{{- end -}}
{{- if hasKey $n "timeoutSeconds" -}}
{{- $_ := set $entry "timeout_seconds" ($n.timeoutSeconds | float64) -}}
{{- end -}}
{{- $out = append $out $entry -}}
{{- end -}}
{{- $out | toJson -}}
{{- end }}

{{- define "segments-manager.networkImportsDir" -}}
/var/run/secrets/segments-manager/network-imports
{{- end }}
