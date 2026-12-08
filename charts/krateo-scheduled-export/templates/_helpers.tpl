{{/* Identity of one export: Kubernetes ServiceAccount name = authn mapping name = Krateo username. */}}
{{- define "export.identity" -}}scheduled-export-{{ .name }}{{- end -}}

{{/* The /export query string, URL-encoded. `namespace` is omitted for cluster-scoped targets. */}}
{{- define "export.query" -}}
{{- $q := list -}}
{{- $q = append $q (printf "apiVersion=%s" (urlquery .target.apiVersion)) -}}
{{- $q = append $q (printf "resource=%s" (urlquery .target.resource)) -}}
{{- $q = append $q (printf "name=%s" (urlquery .target.name)) -}}
{{- with .target.namespace }}{{- $q = append $q (printf "namespace=%s" (urlquery .)) -}}{{- end -}}
{{- $q = append $q (printf "format=%s" (urlquery (.format | default "csv"))) -}}
{{- with .path }}{{- $q = append $q (printf "path=%s" (urlquery .)) -}}{{- end -}}
{{- with .columns -}}
{{- $fields := list -}}{{- range . }}{{- $fields = append $fields .field -}}{{- end -}}
{{- $q = append $q (printf "fields=%s" (urlquery (join "," $fields))) -}}
{{- range . }}{{- with .header }}{{- $q = append $q (printf "header=%s" (urlquery .)) -}}{{- end -}}{{- end -}}
{{- end -}}
{{- if and .title (eq (.format | default "csv") "pdf") }}{{- $q = append $q (printf "title=%s" (urlquery .title)) -}}{{- end -}}
{{- join "&" $q -}}
{{- end -}}

{{/* Fail closed: an empty `exports` list would render nothing at all. */}}
{{- define "export.require" -}}
{{- if not .Values.exports -}}
{{- fail "exports is empty, so krateo-scheduled-export would install nothing. List at least one export, or leave the chart uninstalled." -}}
{{- end -}}
{{- end -}}
