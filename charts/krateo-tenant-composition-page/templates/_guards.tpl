{{/*
Render guard. The values schema states only what is true of a sparse spec: form has its default in
values.yaml, so the schema does not require it (the CRD validates the raw custom resource, before
values.yaml is merged in). What must exist after merging is checked here, on merged values.
*/}}
{{- define "krateo-tenant-composition-page.guard" -}}
{{- $v := .Values -}}
{{- if not (kindIs "map" $v.form) }}{{ fail "krateo-tenant-composition-page: form is missing or empty after merging with values.yaml; set form" }}{{ end -}}
{{- if not (kindIs "bool" $v.form.alphabeticalOrder) }}{{ fail "krateo-tenant-composition-page: form.alphabeticalOrder is missing or empty after merging with values.yaml; set form.alphabeticalOrder to true or false" }}{{ end -}}
{{- end -}}
