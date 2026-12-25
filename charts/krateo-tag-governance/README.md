# krateo-tag-governance

Tag governance mechanism: author tag policies from the portal, list non-compliance,
remediate or delegate. Kyverno only (never OPA).

## What it renders

1. **Tag-policy Form**: generates a Kyverno `ValidatingPolicy`
   (`policies.kyverno.io/v1`) from form input. Each rule type becomes a CEL validation:
   - `required-tags`: every listed tag key is present and non-empty;
   - `allowed-values`: a tag key holds one of the listed values;
   - `value-pattern`: a tag key's value matches a regex. An absent or empty tag passes this rule
     (`required-tags` owns presence); the pattern is RE2, unanchored unless it carries `^` and `$`,
     and at most 128 characters (the CEL cost bound, shared with `naming-pattern`). A value that
     does not match fails the policy and shows in the non-compliance list like any other rule.
   - `naming-pattern`: resource names match a regex.

   **Which fields each rule type needs.** `required-tags` uses `tags`; `allowed-values` uses `tagKey` and
   `allowedValues`; `value-pattern` uses `tagKey` and `pattern`; `naming-pattern` uses `pattern`. Without a
   `message`, the violation message names the keys (for example `cost-center tag is missing`).

   **Not checked yet.** Kyverno reports a policy's results only after its first background scan (about an hour
   for existing resources). Until a ready policy has at least one result, the page says "Not checked yet" and
   names the policies, instead of "No violations". A policy whose scope matches no resource stays in that state.

   `action: Audit | Enforce` maps to `validationActions: [Audit] | [Deny]`, with
   background evaluation on.
   - **Scope:** where the policy applies, a field of the form (`scope`), recorded on the policy as
     `krateo.io/tag-scope`: `all` (every namespace, the default, and what a policy without the field means: its
     rendering is unchanged), `tenants` (only namespaces carrying the tenant label, `governance.scope.tenantLabel`,
     default `krateo.io/tenant=true`) or `chosen` (a list of namespaces the person picks from the namespaces that carry
     the tenant label, read as that person). It is rendered as `matchConstraints.namespaceSelector` of the
     ValidatingPolicy: a Namespace object is judged by its own labels and a Deployment by the namespace it is in, so
     "every customer area carries `cost-center`" does not report `krateo-system`, `kyverno` or `cert-manager`.
     `tests/e2e-scope-kind.sh` proves this on Kyverno 3.9.2, including a planted policy with the scope ignored.
     An empty list for `chosen` is refused by the form.
   - **Requirement level:** `severity` is `required` (the default) or `recommended`, recorded as
     `krateo.io/tag-severity` and as the Kyverno severity annotation (`high` or `low`). Before this field a policy
     was mandatory or not only through its action; now the list shows Required or Recommended per policy and per
     violation. A recommended policy never denies: its action is always Audit, whatever is chosen.
   - **Governed kinds:** the form offers the kinds in `governance.kinds`, each with
     its API group, version and plural. A ValidatingPolicy resource rule needs all
     three, so a free-text Kind is not enough.
   - **Kyverno must be able to read every governed kind.** Kyverno reports only on
     kinds its reports-controller can read. It is bound to the built-in `view`
     ClusterRole (deployments, pods, namespaces, statefulsets, ...), so the defaults
     work. A kind outside `view` (for example `podtemplates` or a custom resource)
     needs a grant in the **Kyverno install**:
     `reportsController.rbac.clusterRole.extraResources` in
     `policies/kyverno/kyverno-values.yaml`. Following the platform rule, this chart
     never ships grants for Kyverno's controllers. Without the grant the policy stays
     `ready: false` ("missing permissions") and reports nothing. Check with
     `kubectl auth can-i list <resource> --as=system:serviceaccount:kyverno:kyverno-reports-controller -A`.
   - **Remediation targets must be governed kinds.** Every entry in
     `governance.remediation.targets` must also be in `governance.kinds`, or the
     render fails: an ungoverned kind can never have a violation to remediate.
   - **No version is configured for remediation.** A target names `group`, `kind` and the plural
     `resource`, and the schema refuses an `apiVersion`. The PATCH goes to the apiVersion the failing
     PolicyReport result carries for the offending object (`resourceApiVersion`), the object's own
     served version, so a blueprint version bump needs no change here. A governed kind may likewise
     name its group with a wildcard version (`composition.krateo.io/*`), which the policy matches
     for every served version.
   - **No expression injection:** user input reaches CEL only through jq `tojson`, as
     a quoted string or list literal. A quote in a tag or pattern cannot break or
     extend the expression.
   - **Kyverno version:** requires Kyverno 1.19 or later (chart 3.9.2, see
     `policies/kyverno`). The legacy `kyverno.io/v1` ClusterPolicy is deprecated
     there.
2. **Compliance RESTAction + Table** — flattens failed results from Kyverno
   `PolicyReports` / `ClusterPolicyReports` (tag policies selected by name prefix) into a
   non-compliance list.
   The violation table carries the policy's Scope and Requirement, shows a Namespace under its own name, and has
   two filters above it (scope and namespace, a Filters widget sharing the table's prefix; the filter options for
   scope are the English words the cells carry). Known limit: the cell words (All namespaces, Tenants only,
   Chosen tenants, Required, Recommended) are English in every language, because the filter matches the cell's
   text; only the filter option labels are translated.
3. **Remediation Forms (act)** — merge-patch the tags (labels) of a non-compliant
   resource picked from the compliance list. One Form is rendered per entry of
   `governance.remediation.targets` (named
   `<release>-tag-remediation-form-<resource>`), because a snowplow Form can only
   act on one `(group, resource)` pair — see the resolution rules below.
4. **Delegation Form (delegate + notify)** — emits a Kubernetes Event
   (`reason: TagRemediationDelegated`) against the resource; the alerting pipeline /
   Autopilot picks it up for in-portal + email notification.
   The Alert that counts these Events carries `spec.severity: Medium` (a delegated
   remediation needs a look within a day), so the incident it opens has a severity.
   `tests/test_portal.py` fails if any rendered Alert lacks a valid severity.

## Admin grants

The portal submits every form as the signed-in user, so that user needs the verb the
form writes. The chart ships exactly those verbs, as ClusterRoles bound to
`rbac.groups` (default `admins`), and nothing else:

| Form | Grant |
|---|---|
| Tag policy | `create` `validatingpolicies.policies.kyverno.io` |
| Delegation | `create` `events` |
| Remediation | `patch` on each resource in `governance.remediation.targets` (by default Deployments). `patch` on namespaces is a separate ClusterRole, only with the Namespace guard, see below |

No wildcards, no read/update/delete. The grants are cluster-scoped, so list platform
administrator groups only: `system:*` groups and `*` are refused at render time, and
tenants are never bound. `rbac.enabled=false` renders none of it.

### Namespace guard and the one namespaces grant

This chart grants nobody `patch` on namespaces unless the Namespace guard is on: `governance.namespaceGuard.enabled`
(for example to rename a tenant) or `governance.remediation.namespaces.enabled` (Apply tag on a Namespace
violation), both `false` by default. When on, the grant is ONE ClusterRole, `<release>-tag-namespace-patcher`, bound to
the guard groups (`governance.namespaceGuard.groups`, default `rbac.groups`), and it comes with two admission policies: a native
`ValidatingAdmissionPolicy` and its binding, `<release>-namespace-guard-native`
(`templates/policy.namespace-guard-native.yaml`, `failurePolicy: Fail`, every namespace), and a Kyverno `ValidatingPolicy`,
`<release>-namespace-tag-guard` (`templates/policy.namespace-guard.yaml`) with the finer tag rule. The grant is rendered only once
the native policy and its binding exist in the cluster: the first install creates the policy and prints a note in NOTES.txt, and one more
`helm upgrade` adds the grant: it is rendered by the first render after `governance.namespaceGuard.enforceAfterSeconds`. Where core-provider renders the chart, that is its next pass (60 s by default), not while the definition is paused, scaled to zero, or on a different interval. A renderer that may not read the two policy kinds fails with an error (no grant). A tool that renders without a cluster (Argo CD, `helm template`) renders no grant unless `governance.namespaceGuard.assumeEnforced` is true: whoever sets it makes sure themselves that the rule is in force before the grant. A policy binding has no readiness signal in the API; measured on a kind cluster with one API server it is enforced 0.85 to 1.04 s after it exists, and with three control-plane nodes, each asked directly, 0.4 to 0.92 s (six runs, longest 0.92 s). So the grant waits until the younger of the policy and the binding is `governance.namespaceGuard.enforceAfterSeconds` (default 10, a tenfold margin) old. A managed control plane may run more API servers than that, each with its own delay: raise the value if yours is slow. Reason: `patch` on
namespaces also lets the holder change `pod-security.kubernetes.io/*` labels, the tenant label
(`governance.scope.tenantLabel`) and the isolation labels, and RBAC cannot limit a patch to one label. Listing a
Namespace by hand in `governance.remediation.targets` is refused: the grant never ships without the guard.

For an UPDATE of a Namespace by a member of the guard groups, the only changes allowed are:

- label keys that a tag policy names, and only when `remediation.namespaces.enabled`. The policy form records its keys
  in the annotation `krateo.io/tag-keys` (required-tags: the listed tags; allowed-values and value-pattern: the tag key;
  naming-pattern: none) and the guard reads them live. Tag policies cannot open platform keys: whatever a tag policy says
  (even an annotation written by hand), these keys are never allowed, compared case-insensitively: any key containing
  `kubernetes.io/` (`pod-security.kubernetes.io/` among them), `k8s.io/` or `krateo.io/`, the tenant label, and
  `governance.namespaceGuard.neverAllowedKeys`. The tag-policy form refuses such a key at once when the policy matches
  Namespaces, with the reason. A tag policy created before the annotation existed names no key until it is saved again. Which keys a tag policy names needs
  Kyverno's `resource.List`, which a native ValidatingAdmissionPolicy does not have: so the native policy refuses the keys above and,
  when `remediation.namespaces.enabled` is on, leaves the choice among the remaining keys to the Kyverno policy;
- the annotations listed in `governance.namespaceGuard.allowedAnnotations`, by exact name, each with an optional RE2
  `pattern` and `message`. The default entry is `krateo.io/display-name` (1 to 64 characters: letters, digits, spaces and
  `. , & ' ’ ( ) / -`, starting with a letter or digit, ending with a letter, digit, dot or `)`). A value is checked only
  when it changed, so an older value never locks its namespace; removing the annotation is allowed; an empty value is
  refused ("remove the annotation instead").

Anything else is refused with a message, and a patch that mixes an allowed and a refused change is refused as a whole.
Service accounts (group `system:serviceaccounts`) and every user outside the guard groups, controllers included, are
not affected. The native policy is evaluated by the API server and applies to every namespace. The groups in `governance.namespaceGuard.groups` (default `rbac.groups`) must match the token's group names exactly, with or without a leading slash: if they do not, neither the grant nor the rule applies. A service account is exempt only when its user name starts with `system:serviceaccount:` AND it carries the group `system:serviceaccounts`. With `remediation.namespaces.enabled` the native rule protects the platform's labels, not every label: it refuses changes to keys containing `kubernetes.io/`, `k8s.io/` or `krateo.io/`, the tenant label and `governance.namespaceGuard.neverAllowedKeys`; other keys pass the native rule, and the finer rule is the Kyverno policy. `managedFields` are not compared (the API server rewrites them on every change); only a reset that empties a non-empty record is refused. Partial rewriting of them remains a known limit.
The Kyverno policy adds the finer tag rule
and is admission-only.

It guards the group, not the grant. Where members of the guard groups already hold wider rights on namespaces through
another binding (a cluster-admin binding, for example), the guard holds them to the same rule on UPDATE; the chart takes no
existing right away from anyone, so check the platform's own bindings for that group before switching it on.
`tests/e2e-scope-kind.sh` step G proves the Kyverno policy on Kyverno 3.9.2 with controls (the tag passes; pod-security, the tenant label,
other annotations and a forbidden key named by a tag policy are refused; a service account and a user outside the groups
pass; without the guard policy the same pod-security patch is accepted; the display-name cases; rename-only mode).

## Where the page lives

Every portal object (the page root, widgets, forms, tables, RESTActions) renders into
`portal.namespace` (default `krateo-tag-governance`), which the chart creates, and never into the portal
shell's namespace: the shell's Role there lets every signed-in tenant read widgets and RESTActions. A Role and
RoleBinding in `portal.namespace` grant `portal.readerGroups` (default `[admins]`) get/list on the widgets and get on
RESTActions; the sidebar lists only the page roots the caller may list, so a group not listed never sees the entry
and a deep link is refused. `tenants` (configurable: `portal.tenantGroups`, set it to the exact strings the token carries, for example `/tenants`), `system:*`, `*` and `""` are refused. A group that is not a legal object name (a full path such as `/acme/dev`) is named `<sanitised>-<8 hex of its sha256>` in the Role and RoleBinding names (helper `krateo-tag-governance.groupName`); the subject keeps the group verbatim. A legal name such as `admins` is used unchanged. The Alert stays in `notifications.alert.namespace`
and the policy, event and patch writes are unchanged. Changing `portal.namespace` after install orphans the old one.
`tests/e2e-page-rbac.sh` proves the denial and the allow with SubjectAccessReviews on kind.

## Tier split

This chart ships only the mechanism (form → policy CRs, reports view, remediation
actions). Concrete tag-policy contents — the mandatory tag keys, allowed values, and
naming rules — are assembly configuration authored through the form.

## snowplow ref-resolution rules (verified)

The form/ref layout follows rules verified in the snowplow and frontend codebases:

1. **First id match wins.** A rest action's `resourceRefId` is resolved against
   `status.resourcesRefs` with `Array.find` (frontend `src/utils/utils.ts`,
   `getResourceRef`). Iterating many targets under one shared ref id is
   non-deterministic from the author's point of view — every form here binds
   exactly one ref per id.
2. **The payload drives `name`/`namespace` at submit.** For actions with a form
   payload, the frontend rewrites the `/call` URL's `name` and `namespace` query
   params from `payload.metadata.name` / `payload.metadata.namespace` (frontend
   `src/hooks/useHandleActions.ts`, `updateNameNamespace`). `resource` and
   `apiVersion` always come from the resolved ref — hence one remediation Form
   per `(group, resource)` pair; the `apiVersion` is the violation's own, filled in per request.
3. **`/call` routes cluster-scoped writes since snowplow #156** (closed
   2026-08-27): with the `namespace` query param omitted, snowplow resolves the
   resource's scope and builds the cluster path. The tag-policy form relies on
   this to POST its `ValidatingPolicy`. The remediation forms still target
   **namespaced** kinds only, by this chart's design: cluster-scoped violations
   stay visible in the compliance table and can be delegated (Events are
   namespaced, so a cluster-scoped target gets its Event in `default`, matching
   core/v1 Event validation).
4. **Plurals are explicit configuration, never inferred.** snowplow resolves the
   Kind *from* the plural resource (`resourcesrefs/resolve.go`, `cache.KindForGVR`);
   a naive `lowercase+s` inference breaks irregular plurals (`Ingress` →
   `ingresses`, `NetworkPolicy` → `networkpolicies`). Each
   `governance.remediation.targets` entry declares its `resource` plural.

### Report format

Kyverno writes **one report per resource**, with the resource identity in the
report's `scope`, and its results omit `resources`. The compliance filter reads
the result's `resources` when present and otherwise falls back to the report's
`scope`, so both report shapes work. Reading `resources` alone produced rows with
an empty kind/name, which also left every remediation form's target list empty.

The same holds on Kyverno 1.19 for ValidatingPolicy results. They are still
`wgpolicyk8s.io` PolicyReports by default, identity in `scope`, and they carry no
`rule`. `tests/test_compliance_filter.py` checks the filter against reports recorded
from Kyverno v1.13.4 (ClusterPolicy) and v1.19.2 (ValidatingPolicy).

## Requirements

- Kyverno 1.19 or later (chart 3.9.2, installed with `policies/kyverno/kyverno-values.yaml`), which serves `policies.kyverno.io/v1` ValidatingPolicy and writes `wgpolicyk8s.io/v1alpha2` PolicyReports.
- A frontend with frontend#528 (1.8.14 or later). Older versions send `namespace=undefined` on the cluster-scoped ValidatingPolicy POST, and it 404s.
- The snowplow authn/authz chain: all reads/writes go through the caller's RBAC.
