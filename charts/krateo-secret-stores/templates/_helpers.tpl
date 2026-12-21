{{/* Chart name and version label value */}}
{{- define "secret-stores.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Common labels */}}
{{- define "secret-stores.labels" -}}
helm.sh/chart: {{ include "secret-stores.chart" . }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: krateo-saas
{{- end }}

{{/*
Refuse literal credentials in a store's provider block. ESO providers take secret REFERENCES (objects such as
tokenSecretRef: {name, key, namespace}); a literal secret in values would end up in the release record and in the
ClusterSecretStore object. Rules, applied recursively to everything under spec.provider:
  - a key ending in "Ref" must hold an object (a reference), never a scalar;
  - a scalar under a credential-named key (password, secret, token, apiKey, privateKey, accessKey, credential, jwt,
    bearer, passphrase; `value` is judged by its parent key) is refused, except below a *Ref object;
  - any string that looks like credential material (PEM block, JWT, well-known token prefixes) is refused anywhere.
This is a name and shape heuristic, not a proof: see the README for what it cannot catch.
Arguments: dict "store" <name> "path" <string> "key" <string> "parent" <string> "node" <any> "inRef" <bool>
*/}}
{{- define "secret-stores.scan" -}}
{{- $a := . -}}
{{- $node := $a.node -}}
{{- if kindIs "map" $node -}}
  {{- range $k, $v := $node -}}
    {{- $isRef := hasSuffix "Ref" $k -}}
    {{- if and $isRef (not (kindIs "map" $v)) -}}
      {{- fail (printf "krateo-secret-stores: store %q: %s.%s must be a secret reference (an object such as {name, key, namespace}), not a literal value. Create the Secret out of band and reference it." $a.store $a.path $k) -}}
    {{- end -}}
    {{- include "secret-stores.scan" (dict "store" $a.store "path" (printf "%s.%s" $a.path $k) "key" $k "parent" $a.key "node" $v "inRef" (or $a.inRef $isRef)) -}}
  {{- end -}}
{{- else if kindIs "slice" $node -}}
  {{- range $i, $v := $node -}}
    {{- include "secret-stores.scan" (dict "store" $a.store "path" (printf "%s[%d]" $a.path $i) "key" $a.key "parent" $a.parent "node" $v "inRef" $a.inRef) -}}
  {{- end -}}
{{- else if kindIs "string" $node -}}
  {{- $name := ternary $a.parent $a.key (eq $a.key "value") | lower -}}
  {{- if and $node (not $a.inRef) (regexMatch "password|passwd|passphrase|secret|token|apikey|privatekey|accesskey|credential|jwt|bearer" $name) -}}
    {{- fail (printf "krateo-secret-stores: store %q: %s looks like an inline credential (a string under a credential-named key). Provider blocks take secret references, e.g. a *SecretRef: {name, key, namespace}; put the value in a Secret out of band." $a.store $a.path) -}}
  {{- end -}}
  {{- if regexMatch "-----BEGIN [A-Z ]*-----|^eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.|^(hvs|hvb|hvr)\\.[A-Za-z0-9_-]{16,}|^(AKIA|ASIA)[0-9A-Z]{16}$|^(ghp|gho|ghs|glpat)[_-][A-Za-z0-9_-]{16,}|^sk-[A-Za-z0-9_-]{20,}" $node -}}
    {{- fail (printf "krateo-secret-stores: store %q: %s holds what looks like credential material (PEM block, JWT or well-known token prefix). Provider blocks take secret references only." $a.store $a.path) -}}
  {{- end -}}
{{- end -}}
{{- end }}
