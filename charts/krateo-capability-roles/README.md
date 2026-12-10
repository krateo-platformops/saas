# krateo-capability-roles

Mechanism chart for the capability catalog + role model. CRD-free, native RBAC only.

## What it renders

1. **Capability ClusterRoles** — one per entry in `capabilities`:
   - labels: `krateo.io/capability: "true"`, `krateo.io/capability-id: <id>`, and one
     `rbac.krateo.io/aggregate-to-<role>: "true"` per `aggregateTo` entry
   - annotations: `krateo.io/title`, `krateo.io/enforcement` (`rbac|abac|acr|cross-org`),
     `krateo.io/requires-acr` (optional)
2. **Predefined aggregating ClusterRoles** (`aggregationRoles.roles`) — each carries an
   `aggregationRule` selecting `rbac.krateo.io/aggregate-to-<name>=true`. Installing any
   service chart that ships capability ClusterRoles self-extends these roles: the
   apiserver aggregates the rules automatically, no CMP-core change.
3. **snowplow composer** (`composer.enabled`):
   - `RESTAction` capability catalog — lists labeled ClusterRoles with their metadata
   - `Table` — catalog view (title / capability / required ACR / aggregation targets)
   - `Form` custom-role composer — emits a ClusterRole whose `aggregationRule` selects the
     chosen `krateo.io/capability-id` labels (compose from capabilities, never raw verbs)
   - `Form` role grant — emits a `RoleBinding` binding a User/Group/ServiceAccount to a
     predefined role, custom role, or single capability in a target namespace
   - Admin page (`composer.page.enabled`, on by default), built like the portal's Dashboard and
     Compositions pages and listed in the sidebar at `/settings/capabilities` under
     **Administration** through the portal's `krateo.io/nav-*` annotations:
     - header actions: Ask Agentiko, **Create custom role**, **Grant a role**;
     - four tiles (capabilities, predefined roles, custom roles, grants);
     - a **Grants** card (the RoleBindings the grant form made, label
       `krateo.io/capability-grant=true`) with subject-kind chips, a Summary / Full list
       switch and **Revoke** on each row;
     - a **Custom roles** card (ClusterRoles labelled `krateo.io/custom-role=true`) with
       **Delete**, offered only on a role with no grants;
     - the **Capabilities** table, **Capabilities by role** bars and **Recent role changes**
       (see below), then a one-line summary at the foot.

     The two forms are pages of their own, route-only (they carry `krateo.io/nav-path` and
     nothing else, so they get no sidebar entry): `/settings/capabilities/grants/new` (Grant a
     role) and `/settings/capabilities/roles/new` (Create a custom role). Cancel and a
     successful submit return to `/settings/capabilities`. The sidebar is resolved as the
     signed-in user, so the page shows only for identities that can read Flexes in the
     release namespace: platform admins, never tenants. `tests/test_page.py` (CI) checks that
     every ref resolves to a widget the chart renders.

     Every on-screen text carries a catalog key (`app.capabilities.*`, frontend
     `ui/src/i18n/en.json` and `it.json`), pinned by `tests/test_keys.py`. The two success toasts
     are built from the response (the role, the namespace) and stay English until the frontend
     ships parameterised keys (TODO in both forms).

     **Recent role changes** reads the portal's audit RESTAction named by
     `composer.page.recentChanges.apiRef` (the audit-page chart's `audit-recent-role-changes`
     in its `namespace`, default `krateo-audit`), which owns the ClickHouse query and the
     access rule, so no audit SQL is copied here. It is OFF by default (`composer.page.recentChanges.enabled`) until the audit RESTAction
     and the snowplow per-ref extras it needs are released; a follow-up wires and enables it.

## snowplow ref-resolution rules (verified)

The composer widgets follow rules verified in the snowplow and frontend codebases:

1. **First id match wins.** A rest action's `resourceRefId` is resolved against
   `status.resourcesRefs` with `Array.find` (frontend `src/utils/utils.ts`,
   `getResourceRef`). The role-grant form therefore binds exactly ONE static
   `rolebindings` POST ref instead of iterating one ref per namespace under a
   shared id (only the first was ever used).
2. **The payload drives `name`/`namespace` at submit.** For actions with a form
   payload, the frontend rewrites the `/call` URL's `name` and `namespace` query
   params from `payload.metadata` (frontend `src/hooks/useHandleActions.ts`,
   `updateNameNamespace`) — the RoleBinding lands in the namespace selected in
   the form; the ref's namespace is only a resolve-time placeholder.
3. **Cluster-scoped writes omit `namespace`.** Since snowplow#156, `/call` serves
   cluster-scoped objects when the `namespace` query param is absent. It resolves
   the resource's scope and drops the `namespaces/<ns>` path segment
   (`internal/handlers/call.go`, `validateRequest`). A namespaced resource without a
   namespace is still rejected.

The custom-role composer emits a `ClusterRole` (cluster-scoped), which rule 3 serves. The
frontend leaves `namespace` out of a cluster-scoped write (frontend#528).

## Catalog admin grants (`catalog`)

The catalog RESTAction and the role-grant form run as the signed-in user, so a platform
admin needs two grants the chart now renders by default, both bound to `catalog.adminGroups`
(default `admins`):

- **read**: `get, list, watch` on `clusterroles`. RBAC cannot filter by label, so this is every
  ClusterRole, read-only. Without it the catalog table and the Role dropdown are empty.
- **bind**: `bind` on exactly the ClusterRoles this chart renders (`resourceNames`, computed
  from `capabilities`, `capabilityRoles.namePrefix` and `aggregationRoles`), plus
  `catalog.extraBindableRoles`. Creating a RoleBinding to a ClusterRole otherwise fails
  Kubernetes' escalation check for anyone who does not hold every permission in the role.
  `escalate` is never granted, and `bind` is never granted on an arbitrary ClusterRole.

Custom roles made by the custom-role composer are named `<aggregationRoles.namePrefix><name>`
and are not known to the chart: list the ones admins may grant in `catalog.extraBindableRoles`.

The groups are cluster-scoped grants, so list platform administrators only, never a tenant
group. `system:*`, `*` and empty names are refused at render time. `catalog.enabled=false`
renders neither grant. `tests/test_catalog_admin.py` checks the rendered rules and refusals;
step 12 of `tests/e2e-kind.sh` proves them on a live cluster with the grants off as the control.

## Manage grants (`catalog.manage`)

The Grants list, **Revoke**, the custom-role form and **Delete** need more than the catalog
grants above, which stay exactly as they are. With `catalog.manage.enabled` (off by default) the
chart renders three ClusterRoles bound to `catalog.adminGroups` (same validation) and a guard:

| Object | Rules |
|---|---|
| `<release>-grants-read` | `get`, `list`, `watch` on `rolebindings`, cluster-wide |
| `<release>-grants-revoke` | `delete` on `rolebindings`, cluster-wide |
| `<release>-custom-roles` | `create`, `delete` on `clusterroles` (see the blocker below) |

Never granted: `update`, `patch`, `deletecollection`, `escalate`, a wildcard, or any new `bind`.

**What RBAC cannot do.** Kubernetes RBAC scopes a verb by resource, namespace and exact
`resourceNames`, never by label or name prefix. `grants-read` shows an admin every RoleBinding
(read-only, as `catalog-read` does for ClusterRoles); `grants-revoke` is a plain delete on
RoleBindings, which the platform already grants its admin group, so there is no guard on it (a guard
would add no security and only remove a capability). The page lists only labelled grants.

**Custom roles: a known blocker.** The apiserver refuses any ClusterRole create or update that sets
`aggregationRule` unless the caller may `escalate`, and refuses explicit `rules` the caller does not
already hold. This chart never grants `escalate`, so an admin cannot create a custom role through
`custom-roles`; step 13 of `tests/e2e-kind.sh` asserts both refusals. How the page creates custom roles
is under review; until then the Create custom role form is not usable by a group without escalate.

**The guard.** A `ValidatingAdmissionPolicy` (`admissionregistration.k8s.io/v1`, GA in
Kubernetes 1.30) and its binding (`Deny`) apply only to callers in `catalog.adminGroups`: a ClusterRole
may be deleted only if its name starts with `aggregationRoles.namePrefix` AND it is labelled
`krateo.io/custom-role=true` (the predefined roles share the prefix, so the label tells them apart), and
created only as the form builds it (prefix, label, aggregationRule, no raw rules).

What the guard is not. The apiserver sees the same user whether the request came from the portal or from
`kubectl`, so it limits those groups' creates and deletes of ClusterRoles **everywhere**, not only from
this page. It is a seatbelt, not a boundary against cluster-admin: whoever can delete the policy can lift it.

**Granting a custom role.** `catalog-bind` names only the roles this chart renders plus
`catalog.extraBindableRoles`. A freshly created custom role is not among them, so granting it works
only for an admin who already holds every permission in it (Kubernetes' escalation check), or once
its name is listed in `catalog.extraBindableRoles`.

The chart does not itself grant `create` on RoleBindings (the role-grant form's write); the platform
assembly does, as before.

`tests/test_catalog_manage.py` checks the rendered rules, subjects, refusals and the policy's
expressions. Step 13 of `tests/e2e-kind.sh` proves them against a live apiserver with controls: manage
off (nothing allowed), tenant groups (nothing allowed), and the policy binding removed (so the
ClusterRole delete narrowing is shown to be the policy's).

## Tenant reader (`tenantReader`)

Tenants need to read the resources their compositions manage. The portal's
composition Relations graph fetches them as the tenant. A tenant must never see
Secrets, and must never hold a cluster-scoped grant. With `tenantReader.enabled`
(the default) the chart renders:

| Object | Purpose |
|---|---|
| ClusterRole `krateo-role-tenant-reader` | Aggregating, empty by itself. It absorbs every ClusterRole labeled `rbac.krateo.io/aggregate-to-tenant-reader: "true"`. |
| GeneratingPolicy `krateo-tenant-reader-binding` | `policies.kyverno.io/v1`. In every Namespace labeled `krateo.io/tenant: "true"` it creates the RoleBinding `krateo-tenant-reader` for `User:<krateo.io/tenant-user>`. It applies to existing tenants too (`generateExisting`), recreates the binding every time it is deleted (`synchronize`), and sees namespaces that Kyverno's background controller creates or updates, as tenant onboarding does (`skipBackgroundRequests: false`; Kyverno's default skips them). |
| ValidatingPolicy `krateo-tenant-reader-guard` | `policies.kyverno.io/v1`, `Deny`. Rejects any ClusterRole aggregated into the tenant reader unless it only grants `get`/`list`/`watch`. Secrets, wildcard resources or API groups, `nonResourceURLs` and nested aggregation are all rejected. Background evaluation reports existing ClusterRoles too. |

Both policies use the `policies.kyverno.io/v1` API. The legacy `kyverno.io/v1`
ClusterPolicy is deprecated from Kyverno 1.19 and is being removed (kyverno#17493).

**Prerequisite: Kyverno 3.9.2 with the platform values.** The Kyverno install must
carry [`policies/kyverno/kyverno-values.yaml`](../../policies/kyverno/kyverno-values.yaml)
before this chart is installed. It grants Kyverno's admission, background and reports
controllers what these two policies need. That includes `bind` on the tenant reader
role by name, so the background controller never holds the aggregated permissions
itself.

These grants live with the Kyverno install, not in this chart. Kyverno checks its own
permissions when a policy is created. Grants shipped next to the policies reach
Kyverno's roles through RBAC aggregation, which is asynchronous, so in a single
release the binding policy is rejected (`kyverno-admission-controller requires
permissions get for resource …/RoleBinding`). Without the prerequisite the install
fails with that message. To upgrade an existing Kyverno, see
[`policies/kyverno/upgrade`](../../policies/kyverno/upgrade/README.md).

**Granting tenants read on your kinds.** A chart that creates resources in tenant
namespaces declares a read-only capability that joins the tenant reader. No change
to this chart or to the policy is needed:

```yaml
capabilities:
  - id: selfservice-resources-read
    title: Read self-service resources
    aggregateTo: [tenant-reader]
    rules:
      - apiGroups: [""]
        resources: [services]
        verbs: [get, list, watch]
      - apiGroups: [gateway.networking.k8s.io]
        resources: [gateways, httproutes]
        verbs: [get, list, watch]
```

A tenant user can read those kinds only in their own namespace. They cannot
read them in other tenants' namespaces or cluster-wide, and they can never read
Secrets.

**Why a separate policy.** The tenant onboarding policy (`tenant-namespace-on-login`)
must not be edited. Its legacy generate rules are immutable, and deleting that policy
deletes every tenant namespace it generated. Deleting or uninstalling
`krateo-tenant-reader-binding` only removes the RoleBindings it generated.

**Changing names later.** Changing `bindingName`, `roleName`, `tenantNamespaceLabel` or
`tenantUserLabel` on a live install is not covered by the tests. Uninstall and
reinstall the chart instead; that only recreates the tenant RoleBindings.

**Proof.** Proven end to end on kind against Kyverno chart 3.9.2 (v1.19.2) installed
with the platform values. The run covers:
- bindings for tenants that existed before the chart and tenants created after it;
- a tenant onboarded by Kyverno (`policies/kyverno/tenant-onboarding.yaml` creating the
  namespace from a `<user>-clientconfig` Secret), bound with no other namespace update;
- the access boundary, checked by impersonating the tenant user;
- extending tenant access by aggregation alone;
- all seven guard rejections, and the guard ignoring unrelated ClusterRoles;
- re-creation after repeated deletion;
- an uninstall that touches only its own RoleBindings.

`tests/test_tenant_reader.sh` runs the rendered policies through `kyverno test`
(CLI v1.19.2) in CI, and it fails when the guard or the binding is weakened, or when the
binding stops evaluating the background controller's requests.

## Tenant role (`tenantAdmin`)

Every tenant user is, by default, **`tenant-admin` of their own namespace**: the catalog role
`krateo-role-tenant-admin`, bound with a RoleBinding in that namespace (never a
ClusterRoleBinding). An admin can give one user another of the catalog's roles by listing
them in the ConfigMap `krateo-system/tenant-roles`:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: tenant-roles
  namespace: krateo-system
data:
  acme: auditor        # acme's namespace binding becomes krateo-tenant-auditor
  globex: read-only
```

| Object | What it does |
|---|---|
| GeneratingPolicy `tenant-admin-binding` | In each tenant namespace (label `tenantReader.tenantNamespaceLabel=true`, user from `tenantReader.tenantUserLabel`), one RoleBinding to `<aggregationRoles.namePrefix><role>`: the user's entry in the ConfigMap, else `tenantAdmin.defaultRole`. Binding names are per role (`krateo-tenant-admin`, `krateo-tenant-auditor`, ...) because a RoleBinding's roleRef cannot change. A role change creates the new binding first, then removes the old one. An entry that names no catalog role binds nothing (the user keeps only the tenant reader binding). A **machine** is bound nothing: an identity whose `<user>-clientconfig` carries an `authn.krateo.io/strategy` listed in `tenantAdmin.machineIdentities.strategies` (`serviceaccount`, `self`). |
| ValidatingPolicy `tenant-roles-guard` | `Deny`: each entry of the ConfigMap names one of the catalog's roles under a lowercase user name, and there is no `binaryData`. Background evaluation reports an existing bad entry. |
| MutatingPolicy `tenant-roles-resync` | A ConfigMap edit is not an event of the tenant namespaces, so this touches every tenant namespace (annotation `krateo.io/tenant-roles-sync`), and the binding is re-evaluated at once. |

Change a tenant's role in the ConfigMap, never by deleting the binding: `synchronize` brings it
back. Kyverno's background controller needs `bind` on each role it may bind, plus `update` on
namespaces and `get` on the ConfigMap and on the clientconfig Secrets: `policies/kyverno/kyverno-values.yaml`. Like the tenant
reader policies, these never touch the tenant onboarding policy (`tenant-namespace-on-login`),
whose generate rules are immutable and whose deletion deletes every tenant namespace.

Onboarding owns the tenant namespace's metadata and removes the resync annotation at the user's next
sign-in. That is harmless: the annotation only wakes the binding up, nothing puts it back until the
ConfigMap changes again, and the bindings stay (checked on a cluster with Kyverno 3.9.2 and the legacy
onboarding policy: no rewriting over idle minutes, and a later role change still takes effect).

Tests: `tests/test_tenant_admin.sh` (rendered structure, the guard, and the default binding). A
role change through the ConfigMap and the machine rule need a cluster and are verified on a live
install.

## Tier split

This chart ships only the generic mechanism. Concrete capability entries belong to each
service's chart (its `values.schema.json` contract), and the actual predefined-role
bundles/names are assembly configuration overriding `aggregationRoles.roles`. The
defaults here are reference examples.

## Usage (reference example)

```yaml
capabilities:
  - id: example-logs-read
    title: Read workload logs
    enforcement: rbac
    aggregateTo: [operator, read-only]
    rules:
      - apiGroups: [""]
        resources: ["pods/log"]
        verbs: ["get", "list"]
```
