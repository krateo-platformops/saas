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

{{/*
A ClusterSecretStore without conditions is usable from EVERY namespace, and a secret manager credential may read every
secret in its domain, so anyone able to create an ExternalSecret could read the platform's keys. Conditions are therefore
required, and each one must be restrictive. ESO ORs the conditions, and within one condition ORs namespaces,
namespaceRegexes and namespaceSelector, so every field present must restrict on its own:
  - namespaces: a non-empty list;
  - namespaceRegexes: ESO matches unanchored, so each regex must start with ^ and end with $, and must not match a set of
    probe namespace names all at once (so `^.*$` and the like are refused);
  - namespaceSelector: a non-empty matchLabels, or a matchExpressions entry `In` with values; Exists, NotIn and
    DoesNotExist alone select nearly every namespace.
Arguments: dict "store" <name> "conditions" <list>
*/}}
{{- define "secret-stores.conditions" -}}
{{- $store := .store -}}
{{- if not .conditions -}}
{{- fail (printf "krateo-secret-stores: store %q has no conditions. A store without conditions can be used from every namespace, so anyone who may create an ExternalSecret could read the secrets its credential reaches. Name the namespaces allowed to use it, e.g. conditions: [{namespaces: [team-a]}] or [{namespaceRegexes: [\"^team-.*$\"]}] or [{namespaceSelector: {matchLabels: {team: a}}}]." $store) -}}
{{- end -}}
{{- if not (kindIs "slice" .conditions) -}}
{{- fail (printf "krateo-secret-stores: store %q: conditions must be a list" $store) -}}
{{- end -}}
{{- range $i, $c := .conditions -}}
  {{- $where := printf "store %q conditions[%d]" $store $i -}}
  {{- if not (and (kindIs "map" $c) $c) -}}
  {{- fail (printf "krateo-secret-stores: %s is empty. Every condition must restrict the store: set namespaces, namespaceRegexes or namespaceSelector (conditions are ORed, so one empty condition opens the store to every namespace)." $where) -}}
  {{- end -}}
  {{- range $k, $_ := $c -}}
  {{- if not (has $k (list "namespaces" "namespaceRegexes" "namespaceSelector")) -}}
  {{- fail (printf "krateo-secret-stores: %s: unknown key %q (use namespaces, namespaceRegexes or namespaceSelector)" $where $k) -}}
  {{- end -}}
  {{- end -}}
  {{- if hasKey $c "namespaces" -}}
  {{- if not (and (kindIs "slice" $c.namespaces) $c.namespaces) -}}
  {{- fail (printf "krateo-secret-stores: %s: namespaces is empty. List the namespaces allowed to use the store, e.g. namespaces: [team-a]." $where) -}}
  {{- end -}}
  {{- end -}}
  {{- if hasKey $c "namespaceRegexes" -}}
  {{- if not (and (kindIs "slice" $c.namespaceRegexes) $c.namespaceRegexes) -}}
  {{- fail (printf "krateo-secret-stores: %s: namespaceRegexes is empty. Write anchored patterns, e.g. namespaceRegexes: [\"^team-.*$\"]." $where) -}}
  {{- end -}}
  {{- range $c.namespaceRegexes -}}
  {{- if not (and (hasPrefix "^" .) (hasSuffix "$" .)) -}}
  {{- fail (printf "krateo-secret-stores: %s: regex %q is not anchored. ESO matches regexes anywhere in the namespace name, so write it as ^...$ (for example ^team-.*$)." $where .) -}}
  {{- end -}}
  {{- $re := . -}}
  {{- $all := true -}}
  {{- range (list "default" "kube-system" "a" "external-secrets" "zz9-probe") -}}
  {{- if not (regexMatch $re .) -}}{{- $all = false -}}{{- end -}}
  {{- end -}}
  {{- if $all -}}
  {{- fail (printf "krateo-secret-stores: %s: regex %q matches every namespace, which opens the store to all of them. Write a pattern that names the namespaces, for example ^team-.*$." $where $re) -}}
  {{- end -}}
  {{- end -}}
  {{- end -}}
  {{- if hasKey $c "namespaceSelector" -}}
  {{- $sel := $c.namespaceSelector -}}
  {{- $ok := false -}}
  {{- if kindIs "map" $sel -}}
  {{- if and (kindIs "map" $sel.matchLabels) $sel.matchLabels -}}{{- $ok = true -}}{{- end -}}
  {{- range ($sel.matchExpressions | default list) -}}
  {{- if and (eq .operator "In") .values -}}{{- $ok = true -}}{{- end -}}
  {{- end -}}
  {{- end -}}
  {{- if not $ok -}}
  {{- fail (printf "krateo-secret-stores: %s: namespaceSelector does not restrict. An empty selector selects every namespace, and Exists, NotIn and DoesNotExist alone select nearly all. Write matchLabels (for example {team: a}) or a matchExpressions entry with operator In and values." $where) -}}
  {{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{/*
What `externalSecrets` adds to ONE store: the namespaces its ExternalSecrets live in (they must be allowed by the store's conditions) and the
remote keys they read (they must be listed in the Role of a `kubernetes` store). Returns JSON {"namespaces": [...], "keys": [...]}, both lists
of strings in a stable order. Only reads entries that are objects; the entries themselves are validated in templates/externalsecrets.yaml, and
any failure there aborts the whole render. Arguments: dict "root" <. > "store" <store name>
*/}}
{{- define "secret-stores.esFor" -}}
{{- $one := len .root.Values.stores | eq 1 -}}
{{- $first := "" -}}
{{- if .root.Values.stores -}}{{- $first = (index .root.Values.stores 0).name | default "" -}}{{- end -}}
{{- $ns := list -}}
{{- $keys := list -}}
{{- range (.root.Values.externalSecrets | default list) -}}
  {{- if kindIs "map" . -}}
  {{- $st := .store | default (ternary $first "" $one) -}}
  {{- if eq $st $.store -}}
    {{- if kindIs "string" .namespace -}}{{- $ns = append $ns .namespace -}}{{- end -}}
    {{- if kindIs "string" .key -}}{{- $keys = append $keys .key -}}{{- end -}}
  {{- end -}}
  {{- end -}}
{{- end -}}
{{- dict "namespaces" (uniq (sortAlpha $ns)) "keys" (uniq $keys) | toJson -}}
{{- end }}

{{/*
Collects the ServiceAccounts a provider block authenticates with into the dict `out`, keyed "<namespace>/<name>", so an account used twice is
there once. External Secrets names such an account in one way for every provider: an object {name, namespace, audiences?} under
`serviceAccountRef`, or under `serviceAccount` for the `kubernetes` provider's connection. An object without a namespace is left out.
Arguments: dict "node" <any> "out" <dict, changed in place>
*/}}
{{- define "secret-stores.accounts" -}}
{{- $out := .out -}}
{{- if kindIs "map" .node -}}
  {{- range $k, $v := .node -}}
    {{- if and (has $k (list "serviceAccountRef" "serviceAccount")) (kindIs "map" $v) -}}
      {{- $name := get $v "name" -}}
      {{- $ns := get $v "namespace" -}}
      {{- if and (kindIs "string" $name) (kindIs "string" $ns) $name $ns -}}
        {{- $_ := set $out (printf "%s/%s" $ns $name) (dict "name" $name "namespace" $ns) -}}
      {{- end -}}
    {{- else -}}
      {{- include "secret-stores.accounts" (dict "node" $v "out" $out) -}}
    {{- end -}}
  {{- end -}}
{{- else if kindIs "slice" .node -}}
  {{- range .node -}}
    {{- include "secret-stores.accounts" (dict "node" . "out" $out) -}}
  {{- end -}}
{{- end -}}
{{- end }}
