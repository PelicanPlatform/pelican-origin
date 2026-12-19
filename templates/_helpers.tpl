{{/*
Expand the name of the chart.
*/}}
{{- define "pelican-origin.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
Truncated so that the longest suffix we add ("-pelican-config") still fits in
the 63 characters some Kubernetes name fields allow.
*/}}
{{- define "pelican-origin.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 48 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 48 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 48 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "pelican-origin.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "pelican-origin.labels" -}}
helm.sh/chart: {{ include "pelican-origin.chart" . }}
{{ include "pelican-origin.selectorLabels" . }}
pelicanplatform.org/federation: {{ include "pelican-origin.sanitizedFederationUrl" . | quote }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "pelican-origin.selectorLabels" -}}
app.kubernetes.io/name: {{ include "pelican-origin.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Sanitize federation discovery URL for use as a label value: strip the scheme,
replace anything a label cannot hold, and trim to a valid length and ending.
*/}}
{{- define "pelican-origin.sanitizedFederationUrl" -}}
{{- $stripped := regexReplaceAll "^[^:]+://" .Values.federation.discoveryUrl "" -}}
{{- regexReplaceAll "[^A-Za-z0-9._-]" $stripped "_" | trunc 63 | trimAll "._-" -}}
{{- end }}

{{/*
TLS Secret name - either from cert-manager Certificate or an existing Secret
*/}}
{{- define "pelican-origin.tlsSecretName" -}}
{{- .Values.tls.existingSecret | default (printf "%s-tls" (include "pelican-origin.fullname" .)) }}
{{- end }}

{{/*
Return "true" if the storage type is served by XRootD on server.originPort.
The other types are served by Pelican itself, on server.webPort.
*/}}
{{- define "pelican-origin.usesXrootd" -}}
{{- if has .Values.origin.storageType (list "posix" "s3" "https" "globus" "xroot") -}}
true
{{- end -}}
{{- end }}

{{/*
Return "true" when a PVC should be rendered by this chart.

- If the PVC does not exist yet, render it.
- If the PVC already exists and is managed by this same Helm release, render it
  so upgrades can continue to manage metadata.
- Otherwise, skip rendering to avoid creation/adoption conflicts.
*/}}
{{- define "pelican-origin.shouldRenderPvc" -}}
{{- $release := .root.Release -}}
{{- $existing := lookup "v1" "PersistentVolumeClaim" $release.Namespace .pvcName -}}
{{- if not $existing -}}
true
{{- else -}}
{{- $annotations := default (dict) $existing.metadata.annotations -}}
{{- $labels := default (dict) $existing.metadata.labels -}}
{{- if and
  (eq (index $annotations "meta.helm.sh/release-name" | default "") $release.Name)
  (eq (index $annotations "meta.helm.sh/release-namespace" | default "") $release.Namespace)
  (eq (index $labels "app.kubernetes.io/managed-by" | default "") "Helm") -}}
true
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Render a PVC.  Arguments: root, suffix (appended to the full name), and pvc (the
values block with existingClaim, storageClass, size, and optionally accessMode).
*/}}
{{- define "pelican-origin.pvc" -}}
{{- $pvcName := printf "%s-%s" (include "pelican-origin.fullname" .root) .suffix -}}
{{- if and (not .pvc.existingClaim) (include "pelican-origin.shouldRenderPvc" (dict "root" .root "pvcName" $pvcName)) -}}
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: {{ $pvcName }}
  annotations:
    helm.sh/resource-policy: keep
  labels:
    {{- include "pelican-origin.labels" .root | nindent 4 }}
spec:
  storageClassName: {{ .pvc.storageClass | quote }}
  accessModes:
    - {{ .pvc.accessMode | default "ReadWriteOnce" }}
  resources:
    requests:
      storage: {{ .pvc.size }}
{{- end }}
{{- end }}

{{/*
Validate required values and conditional requirements.
*/}}
{{- define "pelican-origin.validateRequiredValues" -}}
{{- range $name := list "serverHostname" "sitename" }}
  {{- if not (index $.Values $name) }}
    {{- fail (printf "%s must be nonempty" $name) }}
  {{- end }}
{{- end }}
{{- if contains "/" .Values.serverHostname }}
  {{- fail "serverHostname must be a bare hostname, not a URL" }}
{{- end }}

{{- /* Storage backend */ -}}
{{- $storageTypes := list "posix" "posixv2" "s3" "s3v2" "https" "httpsv2" "globus" "globusv2" "ssh" "pstore" "xroot" }}
{{- $storageType := .Values.origin.storageType }}
{{- if not (has $storageType $storageTypes) }}
  {{- fail (printf "origin.storageType must be one of: %s" (join ", " $storageTypes)) }}
{{- end }}
{{- if and (eq $storageType "s3") (not .Values.origin.s3.serviceUrl) }}
  {{- fail "origin.s3.serviceUrl must be nonempty when origin.storageType is \"s3\"" }}
{{- end }}
{{- if and .Values.origin.multiuser (not (has $storageType (list "posix" "posixv2"))) }}
  {{- fail "origin.multiuser requires origin.storageType to be \"posix\" or \"posixv2\"" }}
{{- end }}

{{- /* Data volume */ -}}
{{- if not (has .Values.storage.type (list "none" "pvc" "hostPath")) }}
  {{- fail "storage.type must be \"none\", \"pvc\", or \"hostPath\"" }}
{{- end }}
{{- if and (eq .Values.storage.type "hostPath") (not .Values.storage.hostPath.path) }}
  {{- fail "storage.hostPath.path must be nonempty when storage.type is \"hostPath\"" }}
{{- end }}

{{- /* Exports */ -}}
{{- if not .Values.origin.exports }}
  {{- fail "origin.exports must contain at least one export" }}
{{- end }}
{{- $mounts := list }}
{{- if ne .Values.storage.type "none" }}
  {{- $mounts = append $mounts .Values.storage.mountPath }}
{{- end }}
{{- range .Values.extraVolumeMounts }}
  {{- $mounts = append $mounts .mountPath }}
{{- end }}
{{- range $i, $export := .Values.origin.exports }}
  {{- $prefix := $export.FederationPrefix | default "" }}
  {{- if not (hasPrefix "/" $prefix) }}
    {{- fail (printf "origin.exports[%d].FederationPrefix must be set and start with \"/\"" $i) }}
  {{- end }}
  {{- if not $export.Capabilities }}
    {{- fail (printf "origin.exports[%d].Capabilities must be nonempty" $i) }}
  {{- end }}
  {{- /* Data written to a path with no volume behind it is lost when the pod restarts. */ -}}
  {{- if has $storageType (list "posix" "posixv2") }}
    {{- $mounted := false }}
    {{- $storagePrefix := clean ($export.StoragePrefix | default "") }}
    {{- range $mounts }}
      {{- if hasPrefix (printf "%s/" (clean .)) (printf "%s/" $storagePrefix) }}
        {{- $mounted = true }}
      {{- end }}
    {{- end }}
    {{- if not $mounted }}
      {{- fail (printf "origin.exports[%d].StoragePrefix (%q) must be at or below a mounted volume; mount one with storage.type or extraVolumeMounts" $i ($export.StoragePrefix | default "")) }}
    {{- end }}
  {{- end }}
{{- end }}

{{- /* PVCs created by the chart */ -}}
{{- $pvcs := dict "database.persistence" .Values.database.persistence }}
{{- if .Values.logging.persistence.enabled }}
  {{- $_ := set $pvcs "logging.persistence" .Values.logging.persistence }}
{{- end }}
{{- if eq .Values.storage.type "pvc" }}
  {{- $_ := set $pvcs "storage.pvc" .Values.storage.pvc }}
{{- end }}
{{- range $name, $pvc := $pvcs }}
  {{- if not (or $pvc.existingClaim $pvc.storageClass) }}
    {{- fail (printf "%s.storageClass must be nonempty when %s.existingClaim is not set" $name $name) }}
  {{- end }}
{{- end }}

{{- /* Credentials */ -}}
{{- if not .Values.issuerKey.existingSecret }}
  {{- fail "issuerKey.existingSecret must be nonempty" }}
{{- end }}
{{- if not (or .Values.oidc.enabled .Values.webPassword.existingSecret) }}
  {{- fail "set webPassword.existingSecret or oidc.enabled (or both), so that an administrator can log in" }}
{{- end }}
{{- if .Values.oidc.enabled }}
  {{- if not .Values.oidc.existingSecret }}
    {{- fail "oidc.existingSecret must be nonempty when oidc.enabled is true" }}
  {{- end }}
  {{- if not (or .Values.oidc.adminUsers .Values.oidc.adminGroups) }}
    {{- fail "either oidc.adminUsers or oidc.adminGroups (or both) must be nonempty when oidc.enabled is true" }}
  {{- end }}
  {{- range .Values.oidc.adminUsers }}
    {{- if regexMatch "^https?://" . }}
      {{- fail (printf "oidc.adminUsers entry %q is an OIDC subject, which Pelican v7.27 and later ignores; use a Pelican username or oidc.adminGroups" .) }}
    {{- end }}
  {{- end }}
{{- else if or .Values.oidc.adminUsers .Values.oidc.adminGroups }}
  {{- fail "oidc.enabled must be true when oidc.adminUsers or oidc.adminGroups is nonempty" }}
{{- end }}
{{- if and .Values.issuer.enabled (not .Values.oidc.enabled) }}
  {{- fail "oidc.enabled must be true when issuer.enabled is true" }}
{{- end }}
{{- if and .Values.issuer.authorizationTemplates (not .Values.issuer.enabled) }}
  {{- fail "issuer.enabled must be true when issuer.authorizationTemplates is nonempty" }}
{{- end }}

{{- /* TLS */ -}}
{{- if and .Values.tls.certManager.enabled .Values.tls.existingSecret }}
  {{- fail "tls.existingSecret and tls.certManager.enabled cannot both be set; choose exactly one TLS source" }}
{{- end }}
{{- if not (or .Values.tls.certManager.enabled .Values.tls.existingSecret) }}
  {{- fail "tls.existingSecret must be nonempty when tls.certManager.enabled is false" }}
{{- end }}
{{- end }}
