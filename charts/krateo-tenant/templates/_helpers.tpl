{{/*
Expand the name of the chart.
*/}}
{{- define "krateo-tenant.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
*/}}
{{- define "krateo-tenant.fullname" -}}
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

{{/*
Common labels
*/}}
{{- define "krateo-tenant.labels" -}}
helm.sh/chart: {{ include "krateo-tenant.name" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: krateo-saas
krateo.io/tenant-name: {{ .Values.tenantName }}
krateo.io/tenant-plan: {{ .Values.plan }}
{{- end }}

{{/*
Render guard. The values schema states only what is true of a sparse spec: these keys have their
default in values.yaml, so the schema does not require them (the CRD validates the raw custom
resource, before values.yaml is merged in). What must exist after merging is checked here.
*/}}
{{- define "krateo-tenant.guard" -}}
{{- $v := .Values -}}
{{- if not $v.plan }}{{ fail "krateo-tenant: plan is missing or empty after merging with values.yaml; set plan" }}{{ end -}}
{{- if not $v.authMethod }}{{ fail "krateo-tenant: authMethod is missing or empty after merging with values.yaml; set authMethod" }}{{ end -}}
{{- if not $v.krateoVersion }}{{ fail "krateo-tenant: krateoVersion is missing or empty after merging with values.yaml; set krateoVersion" }}{{ end -}}
{{- if not (and (kindIs "map" $v.features) $v.features) }}{{ fail "krateo-tenant: features is missing or empty after merging with values.yaml; set features" }}{{ end -}}
{{- end -}}
