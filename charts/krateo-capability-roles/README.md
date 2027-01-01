# krateo-capability-roles

Mechanism chart for the capability catalog + role model. CRD-free, native RBAC only.

## Where the page lives

Every portal object (the Capabilities & roles page, the create pages, widgets, forms, tables, RESTActions)
renders into `portal.namespace` (default `krateo-capabilities`), which the chart creates, and never into the
portal shell's namespace: the shell's Role there lets every signed-in tenant read widgets and RESTActions. A Role
and RoleBinding in `portal.namespace` grant `portal.readerGroups` (default `[admins]`) get/list on the widgets and get
on RESTActions; the sidebar lists only the page roots the caller may list, so a group not listed never sees the
entry. `tenants` (configurable: `portal.tenantGroups`, set it to the exact strings the token carries, for example `/tenants`), `system:*`, `*` and `""` are refused. A group that is not a legal object name (a full path such as `/acme/dev`) is named `<sanitised>-<8 hex of its sha256>` in the Role and RoleBinding names (helper `krateo-capability-roles.groupName`); the subject keeps the group verbatim. A legal name such as `admins` is used unchanged. The RoleBinding and custom-role request writes, the
catalog grants and the policies are unchanged. Changing `portal.namespace` after install orphans the old one.
`tests/test_page_placement.py` checks the render; `tests/e2e-page-rbac.sh` proves the denial and the allow with
SubjectAccessReviews on kind.

## What it renders

1. **Capability ClusterRoles** — one per entry in `capabilities`:
   - labels: `krateo.io/capability: "true"`, `krateo.io/capability-id: <id>`, and one
     `rbac.krateo.io/aggregate-to-<role>: "true"` per `aggregateTo` entry
   - annotations: `krateo.io/title`, `krateo.io/enforcement` (`rbac|abac|acr|cross-org`),
     `krateo.io/requires-acr` (optional),
     `krateo.io/title-key` (optional, from `titleKey`): the translation key of the title, `app.capabilities.titles.<name>`.
     The title stays the literal fallback; the catalog table shows the key's text in the person's language when the portal has it.
     No `titleKey`, no annotation. The same optional `titleKey` exists on `aggregationRoles.roles[]` (the built-in roles default to
     `app.capabilities.titles.role-<name>`, except `org-admin`, which is `role-organization-admin`) and `tenantReader.titleKey`. A custom role's row keeps its joined "title · name" text.
2. **Predefined aggregating ClusterRoles** (`aggregationRoles.roles`) — each carries an
   `aggregationRule` selecting `rbac.krateo.io/aggregate-to-<name>=true`. Installing any
   service chart that ships capability ClusterRoles self-extends these roles: the
   apiserver aggregates the rules automatically, no CMP-core change.
3. **snowplow composer** (`composer.enabled`):
   - `RESTAction` capability catalog — lists labeled ClusterRoles with their metadata
   - `Table` — catalog view (title / capability / required ACR / aggregation targets)
   - `Form` role grant — emits a `RoleBinding` binding a User/Group/ServiceAccount to a
     predefined role, an existing custom role, or single capability in a target namespace
   - Admin page (`composer.page.enabled`, on by default), built like the portal's Dashboard and
     Compositions pages and listed in the sidebar at `/settings/capabilities` under
     **Administration** through the portal's `krateo.io/nav-*` annotations:
     - header actions: Ask Agentiko, **Grant a role**;
     - four tiles (capabilities, predefined roles, custom roles, grants);
     - a **Grants** card (the RoleBindings the grant form made, label
       `krateo.io/capability-grant=true`) with subject-kind chips, a Summary / Full list
       switch and **Revoke** on each row;
     - a **Custom roles** card (ClusterRoles labelled `krateo.io/custom-role=true`), read-only;
     - the **Capabilities** table and **Capabilities by role** bars, then a one-line summary at
       the foot.

     The grant form is a page of its own, route-only (it carries `krateo.io/nav-path` and
     nothing else, so it gets no sidebar entry): `/settings/capabilities/grants/new`. Cancel and a
     successful submit return to `/settings/capabilities`. The sidebar is resolved as the
     signed-in user, so the page shows only for identities that can read Flexes in the
     release namespace: platform admins, never tenants. `tests/test_page.py` (CI) checks that
     every ref resolves to a widget the chart renders.

     Every on-screen text carries a catalog key (`app.capabilities.*`, frontend
     `ui/src/i18n/en.json` and `it.json`), pinned by `tests/test_keys.py`. The success toast
     is built from the response (the role, the namespace) and stay English until the frontend
     ships parameterised keys (TODO in the grant form).

## Check a grant (`composer.check`)

`<navPath>/check?ns=<namespace>&grant=<RoleBinding name>` shows who holds a grant, the rules of its role, and what the API server
answers when it is asked about that person, group or service account. The **Check** action of the Grants table leads there; so can a
link from any other page that knows a RoleBinding's namespace and name (a share of one object is a RoleBinding too).

- **What is asked**, one `SubjectAccessReview` each, in the grant's namespace unless said otherwise: every right the role gives
  (expected: allowed); the usual verbs it does not give on the same kinds, and another object of a kind it gives by name (refused);
  the given rights in the whole cluster (refused); the rights in `composer.check.sensitive` that the role does not give (refused).
- **Who asks**: the signed-in person. It needs `create subjectaccessreviews`, which this chart does not grant to anybody. Without it
  nothing is asked and the page says so in a sentence.
- **What an answer means**: `Allowed` and `Refused` are the API server's words. A question without an answer, or a refusal that
  carries an evaluation error, is `Not checked`. The result holds within what was asked: it does not say that there are no other
  rights. A person is asked about by name; the groups of a single sign-on account are not known here, and the page says so.
- **Rules in a special form**: a wildcard is asked as `*`, which only a rule with `*` answers with yes. A rule for named objects is
  asked for those names and for one other. Rules for addresses (`nonResourceURLs`) have no effect through a RoleBinding: listed, not
  asked.
- **Limit**: `composer.check.maxQuestions` (300) questions per opening, shared out evenly when a grant has several holders. A larger role
  is checked in part, and the page says how many of how many were asked; a holder nobody asked about is named as not checked.
- **How long the answers take** (planning values, the slowest of five reads of the answers table, on kind on a 4-CPU test machine, without
  other load): 0.19 s for a role with 16 rules (186 questions); 0.41 to 0.71 s for the Kubernetes roles `view`, `edit` and `admin`, which
  are cut at 300 questions. **The check page is slow for a role with very many rules**: the number of rules counts more than the
  number of questions, and a made-up role with 200 rules, also cut at 300, took 4.5 to 7.8 s on two such machines.
- **No live update of the answers**: they are asked on every read and never stored. **Check again** reads the page again; the browser
  can otherwise reuse an answer for up to 30 seconds. The first line of the answers says when they were given.

**Grant a role** starts with the role: the page shows a picker and one sentence. Picking a role shows its rules, marks the ones that
deserve a second look (wildcards, Secrets, handing out rights, acting as somebody else, starting programs, changing policies), and draws the form
for that role below them. The picker offers only the roles the signed-in person may grant: the page asks the API server `may I bind
this role?` for each (a `SelfSubjectAccessReview`), and says so when there is none. The page spares a refusal; it is no guard: the API
server judges the write. The `<release>-role-grant` form used outside this page (`composer.page.enabled: false`) offers a role only when
it receives `grantrole`.

`tests/test_grant_check.py` runs the page's logic over modelled answers, each rule with its planted fault.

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

Custom roles (ClusterRoles labelled `krateo.io/custom-role=true`, created outside this chart) are not
known to it: list the ones admins may grant in `catalog.extraBindableRoles`.

The groups are cluster-scoped grants, so list platform administrators only, never a tenant
group. `system:*`, `*` and empty names are refused at render time. `catalog.enabled=false`
renders neither grant. `tests/test_catalog_admin.py` checks the rendered rules and refusals;
step 12 of `tests/e2e-kind.sh` proves them on a live cluster with the grants off as the control.

## Manage grants (`catalog.manage`)

The Grants list and **Revoke** need more than the catalog grants above, which stay exactly as they are.
With `catalog.manage.enabled` (off by default) the chart renders two ClusterRoles bound to
`catalog.adminGroups` (same validation):

| Object | Rules |
|---|---|
| `<release>-grants-read` | `get`, `list`, `watch` on `rolebindings`, cluster-wide |
| `<release>-grants-revoke` | `delete` on `rolebindings`, cluster-wide |

Never granted: `update`, `patch`, `deletecollection`, `escalate`, a wildcard, a new `bind`, or any
ClusterRole write.

**What RBAC cannot do.** Kubernetes RBAC scopes a verb by resource, namespace and exact `resourceNames`,
never by label. `grants-read` shows an admin every RoleBinding (read-only, as `catalog-read` does for
ClusterRoles) and `grants-revoke` can delete any RoleBinding. The page lists and revokes only the ones
labelled `krateo.io/capability-grant=true`, but that is display, not enforcement. No admission policy
narrows it: the platform already grants its admin group delete on RoleBindings, so a guard would add no
security and only remove a capability.

**Custom roles are not created from this page's grants.** The apiserver refuses any ClusterRole create or update
that sets `aggregationRule` unless the caller may `escalate` (and refuses explicit `rules` the caller does not
already hold), and this chart never grants `escalate`. See "Custom roles (`customRoles`)" for how they are
made instead; the page shows them read-only.

**Granting a custom role.** `catalog-bind` names only the roles this chart renders plus
`catalog.extraBindableRoles`. Generated custom roles are granted through their bind siblings (see Custom roles below).

The chart does not itself grant `create` on RoleBindings (the role-grant form's write); the platform
assembly does, as before.

`tests/test_catalog_manage.py` checks the rendered rules, subjects and refusals. Step 13 of
`tests/e2e-kind.sh` proves them against a live apiserver with controls: manage off (nothing allowed) and a
tenants group (nothing allowed on any verb).

## Custom roles (`customRoles`)

Off by default. A group admin cannot write a custom role: the apiserver refuses any ClusterRole that sets
`aggregationRule` to a caller without `escalate`, and RBAC cannot scope a ClusterRole write by name or
label. So an admin writes a **request**, and Kyverno's background controller, which holds the extra grant,
generates the role.

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: support-lead                      # at most 40 characters, lowercase letters, digits, dashes
  namespace: krateo-custom-roles          # customRoles.namespace
  labels: {krateo.io/custom-role-request: "true"}
data:
  capabilities: '["tickets-open", "compositions-read"]'   # capability ids, 1 to 50
  title: Support lead                                       # optional, at most 80 characters
```

becomes the aggregated ClusterRole `krateo-custom-role-support-lead-<uid8>` (labels
`krateo.io/custom-role=true` and `krateo.io/aggregated-role=true`, an `aggregationRule` with one selector per
id on `krateo.io/capability-id`). `<uid8>` is the first 8 characters of the request's uid. Aggregation stays
live: a capability ClusterRole added later under one of the ids extends the role, and editing the request
(adding or removing an id) updates it.

**The name carries the uid on purpose.** Editing a request keeps the role. Deleting a request and creating
another of the same name makes a NEW role, so the RoleBindings of the old one stay inert instead of
reviving.

**The prefix is distinct from the built-in roles.** `krateo-role-*` (`aggregationRoles.namePrefix`) belongs to
the built-in roles (`auditor`, `operator`, `org-admin`, `read-only`, `tenant-admin`, `tenant-reader`), which
are Helm-managed. Custom roles are `customRoles.namePrefix` (`krateo-custom-role-`). The chart refuses a prefix
that overlaps either built-in prefix, and the generate policy, the admission policy, the cleanup policy and the
page all key on the prefix AND the label, so a request named `tenant-admin` produces
`krateo-custom-role-tenant-admin-<uid8>` and touches nothing built in.

| Object | What it does |
|---|---|
| `Namespace` + `Role`/`RoleBinding` | the request namespace; `catalog.adminGroups` get ConfigMap `get, list, watch, create, update, delete` in it and nowhere else |
| `GeneratingPolicy <release>-custom-roles` | request to role; re-checks every id in CEL and generates nothing for a bad request; **`synchronize` off** (below) |
| `ValidatingPolicy <release>-custom-role-requests` | refuses a bad request at admission: the label, the name, only the keys `capabilities` and `title`, a JSON list of 1 to 50 plain ids, every id one the catalog installs (so no selector, no `aggregate-to-admin`, no `cluster-admin`) |
| the scheduled check (`tenantAccessCleanup`, "The scheduled check" below) | deletes a role and its bind sibling when the request is gone, every 5 minutes: prefix AND label AND no request of that name and uid. Without the check a `DeletingPolicy <release>-custom-roles-gc` does the same on `customRoles.gcSchedule` |
| `ValidatingAdmissionPolicy <release>-custom-roles-controllers` | the two Kyverno controllers may write a ClusterRole only if its name starts with the prefix AND it has the label; on DELETE the old object is read; on UPDATE the label must be on the old and the new object |

**The second exception: the portal's read roles (`customRoles.portalAdminsRead.release`, default `portal`).** The portal
chart's GeneratingPolicy `<release>-admins-read` writes one read ClusterRole per API group through the same background
controller, so the policy above refused all of them (the portal's administrators then could not read a new API group). The
policy now also admits that write, and only when EVERY one of these holds, never on the name alone:

- the requester is Kyverno's **background** controller (the cleanup controller is refused, and the policy never applies to a person);
- the object is a ClusterRole (the policy matches nothing else, and the controllers hold no grant on bindings) and the operation is create, update or delete;
- the name is `<release>-admins-read-api-<version>.<group>` (version `vN`, `vNalphaN` or `vNbetaN`);
- the label `portal.krateo.io/aggregate-to-admins-read` equals `<release>` and the label `portal.krateo.io/admins-read-group` is 32 hex characters;
- the role has exactly ONE rule, with exactly ONE API group, the group in the name (never the core group `""`, never `*`), `resources: ["*"]`, and verbs only from `get`, `list`, `watch`; no other rule key (no `nonResourceURLs`, no `resourceNames`) and no `aggregationRule`;
- on delete the name and labels are read from the old object, on update the old object must already be such a role (an ordinary role cannot be turned into one).

What the policy cannot check: it has no hash function, so it checks that the group label has 32 hex characters, not that it equals
the first 32 hex characters of `sha256(group)` (the portal's own tests pin that). A portal role may still not carry
`rbac.authorization.k8s.io/aggregate-to-*` labels, so it cannot join a built-in role. Who else could use the exception: whoever can
write a Kyverno policy can already make the background controller write roles (the premise above); the exception caps what that
can be to a read of one non-core group, labelled for the portal's aggregation. An empty release switches the exception off.
Proof: `tests/test_custom_roles.py` (render) and `tests/e2e-portal-read.sh` (a real cluster with the portal's policy and
`customRoles` on together, each condition broken once and refused, custom roles unchanged).

**Why `synchronize` is off.** With it on, Kyverno reverts the generated role to its own desired object (which
has no `.rules`) every time the aggregation controller fills `.rules`, and the two write each other in a loop
(measured: about 40 writes a second, `.rules` flipping between empty and filled, written by
`background-controller` and `clusterrole-aggregation-controller` in turn). `useServerSideApply: true` does not
help (the revert is a full update), and no supported option excludes `.rules`. So nothing in Kyverno deletes a
role when its request goes; the scheduled check does, within one period. **Until then, 5 minutes by default, the rights of a
deleted custom role still count** for whoever is bound to it; to end them at once, delete the RoleBinding.
`customRoles.gcSchedule` is accepted and has no effect while the check runs; the install notes say so when it is set.

**What this chart does not grant.** The Kyverno controllers' own grants come from the installer's Kyverno values,
not from here. They are the controllers' aggregated ClusterRoles, extended through the upstream chart's
`rbac.clusterRole.extraResources`. For the installer (the `componentValues.kyverno.kyverno` node is open, so no
schema change is needed there):

```yaml
componentValues:
  kyverno:
    kyverno:
      backgroundController:
        rbac:
          clusterRole:
            extraResources:
              - apiGroups: [rbac.authorization.k8s.io]
                resources: [clusterroles]
                verbs: [get, list, watch, create, update, delete, escalate]
      cleanupController:
        rbac:
          clusterRole:
            extraResources:
              - apiGroups: [rbac.authorization.k8s.io]
                resources: [clusterroles]
                verbs: [get, list, watch, delete]
```

**Helm replaces a list, it does not merge it.** `backgroundController.rbac.clusterRole.extraResources` already
carries entries in `policies/kyverno/kyverno-values.yaml` (the tenant reader's namespaces, rolebindings and `bind`).
If the installer's value for that list is set, the new entry must be ADDED to that list, not written beside it, or
the tenant reader loses its grants. `cleanupController` has no `extraResources` today, and the 3.9.2 chart's
cleanup role already lists ConfigMaps cluster-wide (checked), so it needs only the one entry, and that one only without the
scheduled check (`tenantAccessCleanup.enabled: false`): the `DeletingPolicy` is there only then. Kyverno rejects a
policy whose controller grant is missing at creation, so these must be in place before this chart's policies.

Never `bind`, `patch`, a wildcard. The admission policy narrows both to the prefix and the label. It applies to
every ClusterRole write by those two ServiceAccounts, so no other Kyverno policy may generate or delete a
ClusterRole while it is on (none does today).

**On the page.** With `customRoles.enabled` (and the composer page), Capabilities & roles shows a **Create custom
role** button (the page header and the Custom roles card) that opens `<navPath>/roles/new`. Its form picks a
name, capabilities from the catalog and an optional title, and writes the request ConfigMap above (one
namespace, labelled, `data.capabilities` and `data.title` only). The Custom roles card lists the roles named
`<namePrefix>*` with the label, and offers **Delete** on a role with no grants made here: it deletes the request
ConfigMap, and the confirmation says the role is removed within a few minutes.
With it off, the card is read-only and neither button is rendered. Both write paths are plain namespaced
ConfigMap calls, covered by the Role above and nothing else.

**The premise.** This is safe only while group admins cannot create Kyverno policies: a GeneratingPolicy of their
own would run with the same grant. `tests/test_custom_roles.py` asserts that no role bound to
`catalog.adminGroups` touches a Kyverno policy API group or resource, a wildcard, `escalate`, or a ClusterRole
write, and step 14 of `tests/e2e-kind.sh` asserts it with SubjectAccessReviews and real create attempts for
`GeneratingPolicy`, `MutatingPolicy`, `ValidatingPolicy`, `DeletingPolicy`, `ClusterPolicy` and `Policy`. If a
platform grants admins policy creation, leave `customRoles.enabled` off.

**Granting a custom role.** Each generated role comes with a **bind sibling**, `<role>-bind`: a ClusterRole with exactly
ONE rule (verb `bind` on `clusterroles`, `resourceNames: [<role>]`), labelled `krateo.io/custom-role-bind=true` and
nothing else of ours. The chart owns an aggregated ClusterRole, `<release>-catalog-bind-custom`
(`aggregationRule` on that label only, no rules of its own), bound to `catalog.adminGroups`; the aggregation
controller fills it from the siblings, so an admin may bind exactly the generated custom roles and never a
`krateo-role-*` or `cluster-admin` (SubjectAccessReviews in step 14). `catalog-bind` and `catalog.*` are unchanged.
Why this needs no `bind` for the controller: `bind` is the verb for creating a RoleBinding; creating a ClusterRole
that CONTAINS a bind rule needs the creator to hold it or to have `escalate`, which the background controller has.
The `-bind` suffix cannot be produced by a role name (those end in `-<uid8>`), so no request can name a sibling.

The admission policy pins every write the controllers can make, not only which object. A custom role: no rules of
its own on create (the aggregation controller fills them; an update leaves them as they were or blank, because Kyverno re-applies its own object, which has none, and the aggregation controller refills; it can never set them), an `aggregationRule`
of `matchLabels {krateo.io/capability-id: <id>}` selectors only (no expressions, one key each), and none of the
labels `rbac.authorization.k8s.io/aggregate-to-*`, `krateo.io/capability`, `krateo.io/capability-id`. A bind
sibling: exactly the one rule above, its single resourceName derived from its own name, no `aggregationRule`, and no
label of ours but the bind label. (The policy cannot look up the catalog, so "an id the catalog installs" is
checked by the request's ValidatingPolicy and the GeneratingPolicy's own CEL.)

The cleanup policy deletes a role AND its sibling when no live request produces them, by the same
prefix-and-label rule. If its ConfigMap lookup fails it deletes nothing: Kyverno v1.19.2 collects a condition error
(`pkg/cel/policies/dpol/compiler/policy.go`, `Policy.match`), `Engine.Handle` returns it, and the controller
(`pkg/controllers/deleting/controller.go`) records it and moves on without deleting. Step 14 takes the controller's
`list` on ConfigMaps away for two cycles and shows every role, sibling and an orphaned bait survive, then restores it
and shows the bait goes (the GC was blind, not broken). A failed run is retried with a growing delay (up to many minutes, a Kyverno workqueue backoff), so after a long outage an orphan can linger until the next retry or a restart of the cleanup controller; nothing is ever deleted wrongly in the meantime.

`tests/test_custom_roles.py` checks the rendering, the premise and the refusals; step 14 of
`tests/e2e-kind.sh` proves the behaviour against Kyverno 3.9.2 with the controller grants applied as
test-only objects: the role is generated and aggregates, the planted negatives (an id the catalog does not
install, a selector, a malformed list, an unlabelled ConfigMap, an extra key) are refused, the GeneratingPolicy
CEL alone generates nothing for a bad request, the controllers are narrowed on create, update and delete,
an unlabelled built-in-like role survives a full cleanup cycle, and deleting a request deletes its role.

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

**Access label.** A tenant namespace carrying `identity.krateo.io/access: none` (exact value) gets no generated tenant reader and no generated tenant role binding, and the ones generated earlier are removed; any other value, or no label, leaves access as it was. The bindings are removed because `synchronize` is on for both policies: the policy applies an empty list for that namespace. A policy with `synchronize` off cannot remove what it generated, so there the label only stops new objects.

**The scheduled check (`tenantAccessCleanup`, on by default).** Every 5 minutes (`everyMinutes`) the CronJob `tenant-access-check` looks at the
generated bindings of every tenant namespace and deletes those whose access has ended, by the same rule as above (with
`tenantIdentity.source: person` also a blocked person's). It works while Kyverno does not run. Each run starts fresh, never beside another one,
and ends after `activeDeadlineSeconds` at the latest, so a run that failed has no effect on the next. After a deletion the namespace is
evaluated again, so the binding stays away. It has two more rules, each judged by itself:

- **A changed role.** When the role listed for a user in the ConfigMap of `tenantAdmin` (or the default) is no longer the role of a generated
  binding, that binding is deleted once the binding of the new role is there, so nobody is without a role meanwhile. If the new one will not come
  (source `person` and no active `Person`, or the listed role is the tenant reader), the old one goes at once. Otherwise it stays and is counted as
  `waiting`. A listed role that the chart does not know changes nothing and is counted as `unknownRoles`.
  With `tenantAdmin.groupRoles` the new role is the one the user's groups give, and the ConfigMap is not read. Where the groups are not known (see
  "The role from the user's groups") nothing changes; these namespaces are counted as `unknownGroups` and named, the first 20 of them, in one line.
- **Custom roles whose request is gone** (`customRoles.enabled`). The namespace of the requests must be there and not be ending. Before it touches
  a custom role the check asks the API server, as a dry run, to delete the ClusterRole `krateo-capability-roles:tenant-access-check-probe`, which
  gives nothing and is there only for this. Only the refusal of its own admission policy lets it go on; otherwise no custom role is touched and the
  run fails with `custom-role-policy` in its last line.

**To end a role at once**, without waiting for the new one: check the ConfigMap, take namespace and binding from the line
`krateo.tenant-access.waiting` in the log of the last Job, and delete that binding
(`kubectl -n <namespace> delete rolebinding <name>`). End the user's session as well. The user has no role there until Kyverno makes the new one.


- **What it may do.** Its own ServiceAccount may list namespaces and RoleBindings, and delete RoleBindings of the names this chart generates:
  `krateo-tenant-reader` and `krateo-tenant-` with `admin`, `org-admin`, `operator`, `read-only` or `auditor` (by default). With source
  `person` it may also list the `Person` objects in `peopleNamespace`. The ValidatingAdmissionPolicy `krateo-tenant-access-check` narrows this
  one account further: only a RoleBinding with Kyverno's label of one of our two policies, in a tenant namespace. It may read the one ConfigMap
  that lists the tenants' roles (not with `tenantAdmin.groupRoles`). With `customRoles.enabled` it may also list and delete ClusterRoles, which the same admission policy narrows to the
  prefix AND the label of a custom role, and list the requests in their namespace. It reads no Secret.
- **What cannot be read decides nothing**, and the other rules go on. Without the `Person` objects the access label still counts, and nobody counts as blocked. Without the
  namespaces or the RoleBindings no binding is deleted, without the ConfigMap no role is judged (that there is none means that everybody has the
  default), without the requests no custom role. Each read and each deletion is tried three times. If something is still missing then, the run
  says what in its last line and the Job fails.
- **It deletes only the object it judged** (by uid and resource version). One that was replaced meanwhile is left for the next run.
- **Somebody who comes back while it runs keeps what they have.** It reads the role bindings before the namespaces, so a new binding is never judged
  by an older mark, and it reads the namespace, or the Person, once more right before each deletion that leaves nothing in its place. Such a case counts as `changed`.
- **What can be seen.** One JSON line per deletion (`krateo.tenant-access.deleted`, with the reason `marked`, `blocked`, `role` or `request-gone`),
  one per binding that waits (`krateo.tenant-access.waiting`), one per unknown role (`krateo.tenant-access.unknown-role`), one for all namespaces whose user's groups are not known (`krateo.tenant-access.unknown-groups`) and one per run (`krateo.tenant-access.run`) in
  the Job's log, `kubectl get cronjob tenant-access-check` with the last success, and the annotation `krateo.io/tenant-access-cleanup` (binding
  and uid) on the namespace.
- **Switch the alerts on** (`tenantAccessCleanup.alerts.enabled: true`) where the kind `Alert` is installed and pod logs are collected: one for a run
  with an error, one for no successful run in three periods, one for a changed role that waited in every run of three periods.
- **Kyverno's background controller needs `update` on `namespaces`** (core API group) to have the namespace evaluated again. The platform values,
  `policies/kyverno/kyverno-values.yaml`, give it. Without it the check still deletes, but Kyverno can put a binding back, which the next run
  deletes again.
- **How much it can hold.** A run reads three whole lists into memory; its limit is `memoryLimit` (256Mi). `tests/e2e-tenant-access-load.sh`
  measures a run with 3000 tenant namespaces, 6000 bindings and 3000 `Person` objects: 164 MiB at most and 17 s, on kind on a 4-CPU test
  machine; 128Mi was not enough for it. A run over the limit is killed, and so is one over
  `activeDeadlineSeconds`; the next run is no better off, so raise the value. Such a run has no successful run line, perhaps no line at all:
  the alert for no successful run reports it, not the one for a run with an error.
- When the access starts again, both bindings come back by themselves.
- The image is `docker.io/alpine/k8s`, pinned by digest; `image` takes a copy in another registry.
- `tenantAccessCleanup.enabled: false` removes the check, its account and the admission policy. With `customRoles.enabled` a `DeletingPolicy` then
  removes the custom roles whose request is gone.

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

The namespace of that ConfigMap (`tenantAdmin.rolesConfigMap.namespace`) must exist before the chart is installed, the ConfigMap need not: the
scheduled check gets its right to read it there. Without the namespace helm stops
with `namespaces "krateo-system" not found`.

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

### Who is a person (`tenantIdentity`)

`tenantIdentity.source` says how the binding tells a person from a machine:

- `secret` (default): from the annotation `authn.krateo.io/strategy` on `<user>-clientconfig`, as described above.
- `person`: from authn's `Person` object, and no Secret is read. It needs authn 0.122.0 or later with `people.namespace` set, the same
  namespace in `tenantIdentity.peopleNamespace`.

With `peopleNamespace` set, the chart lets Kyverno's background and reports controllers read `Person` objects: a Role with `get` on `people` in
that one namespace, and no right on Secrets. The namespace must exist before (authn's chart creates it). A ClusterRole with `list` on
RoleBindings lets the same two find the binding a tenant namespace has. If Kyverno's ServiceAccounts have other names, set them in
`customRoles.kyverno`. What the background controller needs to write the bindings is in `policies/kyverno/kyverno-values.yaml`, as before.

With `person`, per tenant namespace, the first line that applies:

| The namespace's user | Tenant role binding | Tenant reader binding |
|---|---|---|
| The namespace carries `identity.krateo.io/access=none`, or the `Person` is `Blocked` | none | none |
| `Person` with state `Active` and principal `human` | yes, with the role the ConfigMap lists | yes |
| No `Person`, another state, or a `Person` whose `spec.username` is not exactly this user | one with the listed role stays; no new one is made | yes |
| The `Person` cannot be read | nothing changes | nothing changes |

The label and the `Person` are only read: neither is ever written from the other. The object is looked up by the name authn gives it:
`person-` and the first 16 lowercase hex characters of the SHA-256 of the exact username.

A missing `Person` is not a statement about the user. authn writes one for people only, so a service never has one, nor has a user of a
sign-in method that authn does not count as a person's. A person can be without one for a while: a write that failed (authn tries again
after 5, 15 and 45 seconds, then about every 5 minutes), a sign-in Secret from an authn before 0.67.0 until the next sign-in, a restore, or
`people.namespace` switched off. The report tells which namespaces that concerns. An `Active` `Person` without a principal counts the same: a
step-up can write one before the sign-in itself is recorded, and authn fills the principal in.

Without an active `Person` the listed role is not given to anybody who does not have it yet. So when the ConfigMap lists another role for such a
user, the old binding goes and the new one comes with the `Person`; until then the user keeps the tenant reader binding only.

**Before switching to `person`**

1. Set `people.namespace` in authn and wait until its log says `people reconcile done`: every person who signed in before has an object then.
2. Set `tenantIdentity.peopleNamespace` and leave `source` at `secret`. The report (`tenant-identity-report`, in the policy reports) then has a
   result for each tenant namespace whose bindings don't fit its user's `Person`, or whose user has none.
3. List the tenant namespaces whose user has no `Person` of exactly that name. The list must be empty, or each line explained (a service, for
   example). A namespace of a service that has a binding keeps it after the switch: remove it first. The command reads namespaces, `Person`
   objects and RoleBindings, no Secret, and prints counts and namespace names:

   ```bash
   # people-check: PEOPLE is authn's people.namespace
   PEOPLE="${PEOPLE:-authn-people}"; T="$(mktemp -d)"
   kubectl get namespaces -l krateo.io/tenant=true -o json > "$T/ns" &&
   kubectl -n "$PEOPLE" get people.person.authn.krateo.io -o json > "$T/people" &&
   kubectl get rolebindings -A -l generate.kyverno.io/policy-name=tenant-admin-binding -o json > "$T/rb" &&
   jq -rn --slurpfile ns "$T/ns" --slurpfile p "$T/people" --slurpfile rb "$T/rb" '
     ($p[0].items | map({key: .spec.username, value: (.status.state // "")}) | from_entries) as $people
     | ($rb[0].items | map({key: .metadata.namespace, value: true}) | from_entries) as $bound
     | [$ns[0].items[] | {name: .metadata.name,
         user: ([.metadata.annotations["krateo.io/tenant-username"], .metadata.labels["krateo.io/tenant-user"]] | map(select(. != null and . != "")) | first // "")}
       | select(.user != "")] as $areas
     | [$areas[] | select(.user as $u | $people | has($u) | not)] as $missing
     | "tenant namespaces: \($areas | length)", "people: \($people | length)",
       (if ($people | length) == 0 then "WARNING: no Person object at all. Wrong namespace, or authn has written none yet: the list below is no finding." else empty end),
       "without a Person: \($missing | length)",
       ($missing[] | "  \(.name)\(if $bound[.name] then "  (has a tenant role binding)" else "" end)")' ||
     echo "NO ANSWER: something could not be read"; rm -rf "$T"
   ```
4. Set `source: person`. Existing bindings keep their UID. Going back to `secret` is the same step the other way.

**What changes with `person`**

- After `identity.krateo.io/access=none` is taken off a namespace, the binding comes back only if its user has an active `Person`. With
  `secret` it always comes back, except for a machine.
- After an unblock the `Person` is `Active` at once if the person had signed in before, so both bindings come back right away, before the
  next sign-in. Somebody who never signed in is not `Active` then, and gets the tenant role binding with the first sign-in. A name that
  authn has retired stays blocked and never gets a binding back.
- A change of the state or the kind of identity touches that user's namespace (`tenant-person-resync`, annotation
  `krateo.io/tenant-person-sync`); another sign-in does not. A change that was missed is made up for when Kyverno's background controller
  evaluates all tenant namespaces again, every hour unless `BACKGROUND_SCAN_INTERVAL` says otherwise.

### The role from the user's groups (`tenantAdmin.groupRoles`)

```yaml
tenantIdentity: {source: person, peopleNamespace: authn-people}
tenantAdmin:
  defaultRole: tenant-admin      # for a user in none of the groups below
  groupRoles:                    # the first entry whose group the user has decides: the administrators' group first
    - {group: /tenant-admins, role: tenant-admin}
    - {group: /operators, role: operator}
    - {group: /auditors, role: auditor}
    - {group: /read-only, role: read-only}
```

The groups are the ones authn issued at the last sign-in (`status.issuedGroups` of the `Person`). This needs authn **0.124.0** or later with
`people.includeGroups: true`. The chart cannot check that version. Empty (the default) leaves everything as described above.

| The user's `Person` | Tenant role |
|---|---|
| `Active`, with a complete list | the first entry that fits, else `defaultRole`. An empty list is complete: `defaultRole` |
| `Active`, without a list, or with `issuedGroupsIncomplete: true` | nothing changes: a binding that is there stays, no new one is made, and the report says so |
| Missing, in another state, of another name, or it cannot be read | nothing changes |
| `Blocked`, or the namespace carries `identity.krateo.io/access=none` | none |

- **The administrators' group stands first**, and the lower roles after it. Rights in Kubernetes add up, and so it is here: who is in the
  administrators' group stays an administrator, whatever group is added. In the other order a further group would take the right to order away. The chart
  does not check the order.
- **The default does not protect anybody.** Somebody who is `tenant-admin` only through `defaultRole` gets the lower role as soon as they are in one of
  the lower groups. Put every administrator into the administrators' group before you set `groupRoles`.
- **Who is in more than one of these groups** is in the report (`tenant-identity-report`), one result for each tenant namespace, also when the order is
  right. This lists the namespaces:

  ```bash
  # in-several-groups
  kubectl get policyreports,clusterpolicyreports -A -o json | jq -r '[.items[] | (.scope.name // "") as $s | .results[]?
    | select(.policy == "tenant-identity-report" and .result == "fail" and (.message | contains("more than one of the groups")))
    | .resources[0].name // $s] | unique[]'
  ```
- **The roles ConfigMap is not read then.** The render fails while it still has entries, and new entries are refused.
- **Who may change these groups decides who gets which role.** Taking somebody out of a group gives them the next entry that fits, or
  `defaultRole`. Let administrators only change the groups named here.
- **A change of the groups takes effect at the user's next sign-in**, then within seconds, for their other sessions too. To take a role away
  at once, in this order: first block the user or end their session at the identity provider, then remove the binding. In the other order a
  new sign-in can bring the binding back.
- **The scheduled check goes by the same groups.** It removes the binding of an earlier role once the one of the present role is there, also while
  Kyverno does not run, and it changes nothing where the groups are not known.
- **After an unblock** the role comes with the next sign-in, because authn drops the list when it blocks. The reader binding comes back at once.
- **Before the switch**, make sure every user has signed in since `people.includeGroups` is on. After it, the report names the users without a list.
- **Way back:** empty `groupRoles`. The ConfigMap and `defaultRole` decide again; fill the ConfigMap right after, since its entries are refused before.

### What the tenant roles may do

The roles get their contents from `capabilities`. `tests/fixtures/tenant-capabilities.yaml` is a tested example with three of them:
`platform-order` (order, change and delete the kinds you name: `tenant-admin`, `org-admin`), `configuration-read` (read those orders: `auditor`,
`read-only`, `operator`) and `members-read` (see the RoleBindings of the namespace: `tenant-admin`, `org-admin`, `auditor`).

- `platform-order` also carries create, update and delete on the same kinds in the API group `access.krateo.io`. No such kind exists; it is a right
  by name that an admission policy can ask for when one of these kinds is written. Without such a policy it has no effect.
- Name each kind. A role granted in another user's namespace gives the same rights there, ordering included.
- An order may be read by everybody who may read its kind, so an order must not hold a password or a token.
- Rights add up: if something else already lets a tenant user order, leaving `platform-order` out of a role takes nothing away.

Tests: `tests/test_tenant_admin.sh` (rendered structure, the guard, and the default binding), `tests/e2e-tenant-identity.sh` and
`tests/e2e-tenant-group-roles.sh` (on kind). A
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
