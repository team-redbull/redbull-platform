{{- /* Emit "true" or nothing: a bare `and` returns the string "false", which every Helm `if` reads as truthy. */ -}}
{{- define "serverScan.composeMongoUri" -}}
{{- if and .Values.mongodb.enabled (not .Values.mongodb.auth.existingSecret) -}}true{{- end -}}
{{- end -}}

{{- define "serverScan.composeRedisUri" -}}
{{- if and .Values.redis.enabled (not .Values.redis.auth.existingSecret) -}}true{{- end -}}
{{- end -}}

{{- define "serverScan.mongoSecret" -}}
{{- if include "serverScan.composeMongoUri" . -}}
{{ .Release.Name }}-bundled-db
{{- else -}}
{{ .Values.db.secretName }}
{{- end -}}
{{- end -}}

{{- define "serverScan.redisSecret" -}}
{{- if include "serverScan.composeRedisUri" . -}}
{{ .Release.Name }}-bundled-db
{{- else -}}
{{ .Values.db.secretName }}
{{- end -}}
{{- end -}}

{{- /* The API and both prune CronJobs. The prunes need the cursor secret too, or Settings refuses to start. */ -}}
{{- define "serverScan.dbEnv" -}}
- name: INVENTORY_MONGO_URI
  valueFrom:
    secretKeyRef:
      name: {{ include "serverScan.mongoSecret" . }}
      key: mongo-uri
- name: INVENTORY_REDIS_URI
  valueFrom:
    secretKeyRef:
      name: {{ include "serverScan.redisSecret" . }}
      key: redis-uri
{{- if or .Values.backend.cursorSecret .Values.backend.existingCursorSecret }}
- name: INVENTORY_CURSOR_SECRET
  valueFrom:
    secretKeyRef:
      name: {{ .Values.backend.existingCursorSecret | default (printf "%s-cursor-secret" .Release.Name) }}
      key: cursor-secret
{{- end }}
{{- include "serverScan.warrantyEnv" . | nindent 0 }}
{{- end -}}

{{- /* Blank tag means the chart's appVersion. Never `latest` — see deploy/README.md. */ -}}
{{- define "serverScan.apiImage" -}}
{{ .Values.backend.image.repository }}:{{ .Values.backend.image.tag | default .Chart.AppVersion }}
{{- end -}}

{{- define "serverScan.frontendImage" -}}
{{ .Values.frontend.image.repository }}:{{ .Values.frontend.image.tag | default .Chart.AppVersion }}
{{- end -}}

{{- /*
`GET /servers/available`'s per-manager recheck timeouts, `TYPE:seconds,...`, from `recheck.timeouts`
(ADR-0032). A type the map lacks keeps the shared 15 s default. A values file with no `recheck`
block at all (the platform repo's, until it adds one) gets values.yaml's defaults, not nothing.
*/ -}}
{{- define "serverScan.recheckTimeouts" -}}
{{- $t := dict "UCS_CENTRAL" 240 "INTERSIGHT" 10 -}}
{{- if kindIs "map" .Values.recheck }}{{- $t = .Values.recheck.timeouts | default dict }}{{- end -}}
{{- $parts := list -}}
{{- range $type, $seconds := $t }}{{- $parts = append $parts (printf "%s:%v" $type $seconds) }}{{- end -}}
{{- join "," $parts -}}
{{- end -}}

{{- /* The operator's warranty collection (ADR-0070). Every key is optional: the platform repo's values.yaml may lack `warranty`. No URI = warranty off. */ -}}
{{- define "serverScan.warrantyEnv" -}}
{{- $w := .Values.warranty | default dict -}}
{{- if or $w.mongoUri $w.existingSecret }}
- name: INVENTORY_WARRANTY_MONGO_URI
  valueFrom:
    secretKeyRef:
      name: {{ $w.existingSecret | default (printf "%s-warranty-db" .Release.Name) }}
      key: {{ $w.existingSecretKey | default "mongo-uri" }}
{{- end }}
- name: INVENTORY_WARRANTY_DATABASE
  value: {{ $w.database | default "MongoDB-Nitur" | quote }}
- name: INVENTORY_WARRANTY_COLLECTION
  value: {{ $w.collection | default "warranty-excel-new" | quote }}
- name: INVENTORY_WARRANTY_EXPIRING_DAYS
  value: {{ ternary $w.expiringDays 90 (hasKey $w "expiringDays") | quote }}
{{- end -}}

{{- /* The aci-map CronJob's live-editable knobs as JSON, variable name -> value. One place for the ConfigMap and the CronJob env. A key absent from the platform repo's values falls back to the built-in default. */}}
{{- define "serverScan.aciTuning" -}}
{{- $aci := .Values.aci | default dict -}}
{{- $waits := ternary $aci.rateLimitWaitsSeconds (list 70 300 600) (hasKey $aci "rateLimitWaitsSeconds") -}}
{{- dict
  "INVENTORY_ACI_CACHED_SERVER_CONCURRENCY" (ternary $aci.cachedServerConcurrency 4 (hasKey $aci "cachedServerConcurrency") | toString)
  "INVENTORY_ACI_INTERFACE_CONCURRENCY" (ternary $aci.interfaceConcurrency 4 (hasKey $aci "interfaceConcurrency") | toString)
  "INVENTORY_ACI_RATE_LIMIT_WAITS_SECONDS" (join "," ($waits | toStrings))
  "INVENTORY_ACI_PORT_ERROR_GRACE_SECONDS" (ternary $aci.portErrorGraceSeconds 1800 (hasKey $aci "portErrorGraceSeconds") | toString)
  "INVENTORY_ACI_WRITE_ATTEMPTS" (ternary $aci.writeAttempts 3 (hasKey $aci "writeAttempts") | toString)
  "INVENTORY_ACI_CREDENTIAL_RELOAD_SECONDS" (ternary $aci.credentialReloadSeconds 60 (hasKey $aci "credentialReloadSeconds") | toString)
  "INVENTORY_ACI_MAX_BAD_LOGINS" (ternary $aci.maxBadLogins 3 (hasKey $aci "maxBadLogins") | toString)
  "INVENTORY_ACI_BCS_TIMEOUT_SECONDS" (ternary $aci.bcsTimeoutSeconds 30 (hasKey $aci "bcsTimeoutSeconds") | toString)
  | toJson -}}
{{- end }}

{{- /* INVENTORY_NETWORK_IMPORTS as JSON, from networkHandoff.import.networks (docs/adr/0079). Fails the render on what the importer would refuse. Every key is read tolerantly: the platform repo's values.yaml may lack `networkHandoff`. */}}
{{- define "serverScan.networkImports" -}}
{{- $nh := .Values.networkHandoff | default dict -}}
{{- $imp := $nh.import | default dict -}}
{{- $own := $nh.name | default "" | toString -}}
{{- $dir := "/var/run/secrets/server-scan/network-imports" -}}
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
{{- if and $n.caKey (not $n.tokenSecret) -}}
{{- fail (printf "networkHandoff.import.networks[%d] (%s): caKey is read from tokenSecret, which is empty." $i $name) -}}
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
  "token_file" (ternary (printf "%s/%s/token" $dir $name) "" (not (empty $n.tokenSecret)))
  "ca_file" (ternary (printf "%s/%s/ca.crt" $dir $name) "" (not (empty $n.caKey)))
  "insecure_skip_tls_verify" (ternary $n.insecureSkipTlsVerify false (hasKey $n "insecureSkipTlsVerify"))
  "network_label" ($n.networkLabel | default "network" | toString)
  "max_age_seconds" (ternary $n.maxAgeSeconds 900 (hasKey $n "maxAgeSeconds") | int)
-}}
{{- if hasKey $n "timeoutSeconds" -}}
{{- $_ := set $entry "timeout_seconds" ($n.timeoutSeconds | float64) -}}
{{- end -}}
{{- $out = append $out $entry -}}
{{- end -}}
{{- toJson $out -}}
{{- end -}}
