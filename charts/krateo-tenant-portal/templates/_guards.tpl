{{/*
Render guard. The values schema states only what is true of a sparse spec: every key below has its
default in values.yaml, so the schema does not require it (the CRD validates the raw custom resource,
before values.yaml is merged in). What must exist after merging is checked here, on merged values.
*/}}
{{- define "krateo-tenant-portal.guard" -}}
{{- $v := .Values -}}
{{- if not (kindIs "map" $v.blueprint) }}{{ fail "krateo-tenant-portal: blueprint is missing or empty after merging with values.yaml; set blueprint" }}{{ end -}}
{{- if not $v.blueprint.version }}{{ fail "krateo-tenant-portal: blueprint.version is missing or empty after merging with values.yaml; set blueprint.version" }}{{ end -}}
{{- if not (kindIs "bool" $v.blueprint.hasPage) }}{{ fail "krateo-tenant-portal: blueprint.hasPage is missing or empty after merging with values.yaml; set blueprint.hasPage to true or false" }}{{ end -}}
{{- if not (kindIs "map" $v.form) }}{{ fail "krateo-tenant-portal: form is missing or empty after merging with values.yaml; set form" }}{{ end -}}
{{- if not (kindIs "bool" $v.form.alphabeticalOrder) }}{{ fail "krateo-tenant-portal: form.alphabeticalOrder is missing or empty after merging with values.yaml; set form.alphabeticalOrder to true or false" }}{{ end -}}
{{- if not (kindIs "map" $v.panel) }}{{ fail "krateo-tenant-portal: panel is missing or empty after merging with values.yaml; set panel" }}{{ end -}}
{{- if not $v.panel.title }}{{ fail "krateo-tenant-portal: panel.title is missing or empty after merging with values.yaml; set panel.title" }}{{ end -}}
{{- if not (kindIs "map" $v.panel.icon) }}{{ fail "krateo-tenant-portal: panel.icon is missing or empty after merging with values.yaml; set panel.icon" }}{{ end -}}
{{- if not $v.panel.icon.name }}{{ fail "krateo-tenant-portal: panel.icon.name is missing or empty after merging with values.yaml; set panel.icon.name" }}{{ end -}}
{{- end -}}
