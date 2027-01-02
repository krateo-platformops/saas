# krateo-secret-stores

Renders External Secrets Operator (ESO) `ClusterSecretStore` objects (`external-secrets.io/v1`)
from values, so a secret store is declared as a pinned component instead of being applied
by hand. It refuses to render until `stores` has an entry: with `stores` empty (the default)
`helm template` and `helm install` fail rather than succeed with nothing. To turn the component off,
disable its feature or leave the chart uninstalled; do not empty `stores`.

The chart is provider-neutral. It knows no list of providers: each store carries a generic
`provider` block, an object with **exactly one key, the ESO provider name**, whose value is
passed through verbatim to the store's `spec.provider`. Anything ESO's `ClusterSecretStore`
CRD accepts for that provider works, with no chart change. The chart ships no provider in its
defaults and assumes no ambient credentials: what a store authenticates with is whatever you
declare in the block.

## Values

| Field | Required | Notes |
|---|---|---|
| `stores[].name` | yes | ClusterSecretStore name (DNS subdomain), unique across `stores` |
| `stores[].provider` | yes | object with exactly one key (the ESO provider name, for example `vault`, `ovh`, `gcpsm`, `aws`) whose value is a non-empty object, passed to `spec.provider` unchanged |
| `stores[].providerAccess` | no | only for the `kubernetes` provider: renders the protected namespace and its narrow rights. See `providerAccess` below |
| `externalSecrets[]` | no | top level: ExternalSecrets rendered from the same list that feeds the store's conditions and the Role. See `externalSecrets` below |
| `externalSecretsController.name`, `.namespace` | no | the ServiceAccount External Secrets' controller runs as (default `external-secrets` in `krateo-system`). See "A token for the store's own account" below |
| `stores[].conditions` | **yes** | at least one condition, passed to `spec.conditions`; each is `namespaces`, `namespaceRegexes` or `namespaceSelector`, none empty. See below |

A store accepts no other keys than those above and `providerAccess` (below). Refusals at render time: empty `stores`, a `provider` that is not
an object or has zero or several keys, an empty provider value, an unknown store key, a duplicate
name, the removed shape (below) and inline credentials (below).

## Examples

Each of these is a CI golden (`tests/golden/`), rendered and validated against the ESO 2.15.0 CRD.

Google Secret Manager (Workload Identity, no key material):

```yaml
stores:
  - name: gcp-secret-manager
    conditions: [{namespaces: [team-a]}]
    provider:
      gcpsm:
        projectID: my-project
        auth:
          workloadIdentity:
            serviceAccountRef: {name: external-secrets, namespace: external-secrets}
            clusterLocation: europe-west1-b
            clusterName: my-cluster
```

OVHcloud Secret Manager (OKMS), token or mTLS by Secret reference:

```yaml
stores:
  - name: ovh-secret-manager
    conditions: [{namespaces: [team-a]}]
    provider:
      ovh:
        server: https://eu-west-rbx.okms.example
        okmsid: 00000000-0000-0000-0000-000000000000
        auth:
          token:
            tokenSecretRef: {name: ovh-token, key: token, namespace: external-secrets}
```

Vault API, which also serves OpenBao:

```yaml
stores:
  - name: openbao
    conditions: [{namespaceRegexes: ["^team-.*$"]}]
    provider:
      vault:
        server: https://openbao.example.internal:8200
        path: secret
        version: v2
        auth:
          appRole:
            path: approle
            roleId: 00000000-0000-0000-0000-000000000000
            secretRef: {name: openbao-approle, key: secret-id, namespace: external-secrets}
```

AWS Secrets Manager (service account token, no key material): see `tests/golden/aws.values.yaml`.

The Secrets referenced are created out of band; this chart does not manage them. A `ClusterSecretStore`
reference must name its `namespace`. An `ExternalSecret` then uses a store with
`secretStoreRef: {kind: ClusterSecretStore, name: <name>}`.

## A token for the store's own account

Many providers let a store sign in as a Kubernetes ServiceAccount: `auth.serviceAccount` of the `kubernetes` provider, `serviceAccountRef` of the
others (AWS, Google Cloud, Azure, Vault, OpenBao, ...). External Secrets then asks Kubernetes for a short-lived token of that account. For each
such account the chart grants External Secrets a token for the store's own account: in the account's namespace, a Role `<release>-<account>-token`
(`create` on `serviceaccounts/token`, `resourceNames` = that account only) and a RoleBinding of the same name to External Secrets' controller.
Stores of one release that share an account share the pair. A store that signs in with a Secret needs none and gets none.

- **The controller's account** is `externalSecretsController` (`name`, `namespace`). The default, `external-secrets` in `krateo-system`, is where
  the platform installer puts External Secrets. Installed another way it is usually `external-secrets` in the namespace `external-secrets`; read
  it with `kubectl get deployments -A -l app.kubernetes.io/name=external-secrets -o custom-columns=NS:.metadata.namespace,SA:.spec.template.spec.serviceAccountName`.
- **Two releases may name the same account.** Each has its own pair, because the release's name is in it, so deleting one release takes nothing from the
  other. That holds for the token alone: an account the chart makes itself (`providerAccess`) belongs to one release, so put the stores that use it there.
- **If the controller's account is another one** and the value isn't set, nothing changes while that setting of External Secrets is `true` (its default).
  With `false`, a store that signs in with a ServiceAccount is not Ready.
- It works with either setting of External Secrets' chart value `rbac.serviceAccountTokenCreate`. Before you set that to `false`, check that every
  store with a ServiceAccount has such a Role, also the stores made outside this chart.
- **The account's namespace must exist** when the chart is installed (with `providerAccess` the chart makes it).
- **An account without a `namespace`** is, for a `ClusterSecretStore`, the account of that name in each ExternalSecret's own namespace. The chart
  doesn't know those namespaces and renders nothing for it: name the namespace, or make the Role there yourself.

## `providerAccess`: the protected namespace for the `kubernetes` provider

The External Secrets `kubernetes` provider reads Secrets from one namespace. A store of that provider may carry
`providerAccess`, and the chart then also renders what the provider needs, so the whole store is declared in one place:

| Field | Required | Notes |
|---|---|---|
| `stores[].providerAccess.secretNames` | yes, unless `externalSecrets` supply the names | the Secret names the account may read: a non-empty list of Secret names, unique, lower-case letters, digits, `-` and `.`; no slash, no wildcard |
| `stores[].providerAccess.manageNamespace` | no | create the namespace too (`true` when omitted); `false` when something else creates it |
| `stores[].providerAccess.namespaceLabels` | no | labels on the namespace, merged over `pod-security.kubernetes.io/enforce: restricted` |

It renders the Namespace (`provider.kubernetes.remoteNamespace`), the ServiceAccount named in
`provider.kubernetes.auth.serviceAccount` (no token mounted), a Role `<serviceaccount>-read` that allows **only `get`** on the
listed Secret names, and a RoleBinding. (The Role `<release>-<serviceaccount>-token` comes with the store itself, see above.) Nothing cluster-scoped is rendered. Without `providerAccess` none of it is rendered, and
the option is off by default. The service account's namespace must equal `remoteNamespace`. A store without a
`kubernetes` provider, an empty or duplicate list, a name with a slash or `*`, a missing `remoteNamespace` or service account, or
two stores on one namespace are refused at render and by the schema, each with a test.

```yaml
stores:
  - name: app-secrets
    conditions: [{namespaces: [app-system]}]
    provider:
      kubernetes:
        remoteNamespace: protected-secrets
        server:
          caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt, namespace: protected-secrets}
        auth:
          serviceAccount: {name: eso-protected, namespace: protected-secrets}
    providerAccess:
      secretNames: [example-bucket-s3, example-app-key]
```

**The keys always stay; the rights go with the option.** `helm.sh/resource-policy: keep` is written in the template on the
Namespace and on nothing else, and no value turns it off, because deleting the namespace deletes every Secret in it. The
ServiceAccount, Role and RoleBinding carry no keep on purpose: deleting the release or removing `providerAccess` ends the access,
as whoever does it expects, and putting the option back (or reinstalling) brings it back within seconds, with the Secrets
unchanged. A test fails if the namespace lacks the annotation or if one of the other three has it. The ClusterSecretStore carries
no keep either. Copies that a store already synced into other namespaces stay there, with their last value, but are not
refreshed any more once the access is gone (CI checks this). With `manageNamespace: false` nothing carries keep: the namespace
is then somebody else's to protect.

`providerAccess` stays set once a store uses it: taking it out removes the store's access (the three objects above are deleted and the store fails at its next refresh).

**Adding a name** means adding it to `secretNames` and rolling the values: the Role changes, with no restart, and a store that
lacked the name can read it as soon as the Role has it. Removing a name removes the right the same way.

**Taking over objects applied by hand.** If the namespace, service account, Role and RoleBinding already exist with the same
names, the composition controller adopts them: no object is deleted or recreated (same UIDs), a Secret in the namespace is
untouched, and Helm ownership is set. **A keep annotation that the existing ServiceAccount, Role or RoleBinding already carries (applied by
hand, or by an earlier version) is NOT removed by Helm** (measured): the template renders none, so there is nothing to change. With it
still there, removing the option or deleting the release leaves the rights behind. Remove it by hand before relying on the option:
`kubectl -n <namespace> annotate serviceaccount/<name> role/<name>-read rolebinding/<name>-read helm.sh/resource-policy-` (CI job `chart-e2e-secret-stores-provider-access`, which also
checks that deleting the composition and removing the option keep the namespace and its Secrets and remove the access, and that
reinstalling brings the access back). Objects the chart does not render are not touched: in particular, the provider needs **no ClusterRole**. A
ClusterRole and ClusterRoleBinding that only let the service account review its own rights are not needed (the store stays
Ready without them), the chart does not render them, and if they were applied by hand they may be deleted afterwards.

**Changing `remoteNamespace` later leaves the old namespace behind**, with its Secrets, because the namespace is kept; the
ServiceAccount, Role and RoleBinding in it are removed. Nothing reads from it any more. Before the change, copy the Secrets to the new namespace; afterwards,
check that nothing refers to the old one and delete it by hand.

## `externalSecrets`: keep a Secret up to date from a store entry

One entry per Secret. From it the chart renders the ExternalSecret, **adds the entry's namespace to the store's conditions** (as one more
condition; ESO ORs them) and, for a `kubernetes` store, **adds the entry's `key` to the Role** of `providerAccess`, so the three cannot drift
apart: a name that is in the entry is readable, a namespace that is in the entry is allowed, and removing the entry removes all three.
Empty (the default) renders byte for byte what the chart rendered before.

| Field | Required | Notes |
|---|---|---|
| `externalSecrets[].name` | yes | name of the ExternalSecret and of the Secret it keeps up to date |
| `externalSecrets[].namespace` | yes | namespace of both; it must exist (the chart does not create it) |
| `externalSecrets[].store` | when 2 or more stores | a store in `stores`; may be left out with exactly one |
| `externalSecrets[].key` | yes | the remote entry; for a `kubernetes` store the name of a Secret in `remoteNamespace` |
| `externalSecrets[].fields` | yes | non-empty list; each remote field becomes a key of the Secret with the same name |
| `externalSecrets[].refreshInterval` | no | default `1h`: a rotation of the source reaches the Secret within that time |

```yaml
externalSecrets:
  - {name: example-token, namespace: app-system, key: example-token-entry, fields: [api-token]}
  - {name: example-token, namespace: team-a,     key: example-token-entry, fields: [api-token]}   # the same entry in a second namespace
```

**Fixed, no option:** `creationPolicy: Orphan` and `deletionPolicy: Retain`. Measured on External Secrets 2.15.0:

| creationPolicy | a Secret of that name exists | the ExternalSecret is deleted or re-created | no Secret yet |
|---|---|---|---|
| Owner | taken over (ownerReference added), extra keys removed | the Secret is **deleted** (about a second without it on a re-create) | created |
| **Orphan** | **taken over in place: same uid, same value, no owner, extra keys removed** | **the Secret stays** | **created, no owner** |
| Merge | the listed keys are written, extra keys kept | stays | **not created** |
| None | never written | stays | not created |

So an existing hand-made Secret is taken over without being deleted first and without a gap, and taking the entry out of the values never
removes the Secret: the way back is to delete the entry, after which a hand edit sticks. With `deletionPolicy: Retain` a store entry that
disappears leaves the Secret in place and the ExternalSecret reports an error. **A takeover writes the store's value over the Secret's**: put the
same value in the store first. **A consumer that reads the Secret as an environment variable sees a rotation only after its pod restarts**; a
mounted file follows by itself.

Refused at render (and by the schema where it can), each with a test: two entries for one target (they would fight), an empty `fields`, a
duplicate field, an unknown store, no `store` when several are declared, an unknown key (`creationPolicy` is not a setting), a bad
`refreshInterval`, a `kubernetes` store without `providerAccess` (the Role could not be extended, and the ExternalSecret would fail at run
time), and, for a `kubernetes` store, a `key` with a slash (that provider reads a Secret by name, so such a key never syncs). Other providers
pass the key through unchanged and need no Role.

**One writer per Secret.** If another chart renders an ExternalSecret for the same Secret (some components do, for their own credentials),
declare it in only one of the two places: two ExternalSecrets with one target overwrite each other.

## `secretReaders`: another namespace's ServiceAccount reads a few named Secrets

A `ClusterSecretStore` serves the namespaces its `conditions` name, and widening those conditions opens every entry the store can read. When a
single other namespace needs a few named Secrets (for example the scratch namespace of a backup restore check, which needs one read-only storage
key), grant exactly those here. Default: empty, nothing rendered. Each item:

```yaml
secretReaders:
  - namespace: restore-check-scratch      # the namespace of the ServiceAccount that reads (it need not exist yet)
    serviceAccount: reader-store          # that ServiceAccount's name (it need not exist yet)
    remoteNamespace: platform-secrets     # whose Secrets are read: where the Role and RoleBinding are made
    entries: [example-reader-key]         # exactly these Secret names, get only
```

Per item the chart renders in `remoteNamespace`, and nothing else and nothing cluster-scoped, a `Role` with `get` on exactly `entries` and a
`RoleBinding` to that account. **No SecretStore, ServiceAccount or Namespace is made here**: the consumer makes its own (restore-check does,
in its scratch namespace), so this chart never depends on, or fails because of, a namespace it does not own, and the platform's own store
keeps reconciling whatever happens to the consumer. A binding to an account that does not exist yet is valid; the rights apply when it appears.
No existing right becomes wider; a `ClusterSecretStore` and `providerAccess` are not touched. Refused at render: empty or missing `entries` (an
empty list would grant nothing), a wildcard, a slash, a duplicate entry, a missing `namespace`, `serviceAccount` or `remoteNamespace`, an unknown
key, the same reader twice.

- External Secrets signs in as that account with a token, so whoever makes the account also grants External Secrets a token for it, in the
  account's namespace (a Role as in "A token for the store's own account"). This chart renders none for it: the account isn't its own.
- It applies to the `kubernetes` provider. For another secret manager (Vault, OpenBao, a cloud manager) nothing is rendered: the operator grants
  the consumer's store exactly the entries it needs, in that manager. Consumers only take `storeRef {name, kind}`.

## Conditions are required

A secret manager credential may read every secret in its domain (some providers grant per domain, not per secret),
and a `ClusterSecretStore` without conditions can be used from every namespace: anyone who may create an
`ExternalSecret` could read the platform's keys. So every store must say which namespaces may use it, and the
condition must really restrict. ESO ORs the conditions, and within one condition ORs `namespaces`,
`namespaceRegexes` and `namespaceSelector`, so every part present must restrict on its own:

- no `conditions`, an empty list, an empty condition, an empty `namespaces` or `namespaceRegexes`: refused;
- `namespaces`: a non-empty list of namespace names;
- `namespaceRegexes`: ESO matches a regex anywhere in the name, so each must be anchored (`^...$`) and must not
  match every namespace (`^.*$`, `^.+$` and the like are refused; the check matches the regex against probe names);
- `namespaceSelector`: needs a non-empty `matchLabels` or a `matchExpressions` entry with operator `In` and
  values. An empty selector selects every namespace; `Exists`, `NotIn` and `DoesNotExist` alone select nearly all.

The schema enforces the structural rules (so a custom resource is refused at admission when the chart is installed
as a composition); the template adds the semantic ones and, for a render that skips schema validation, names the
store and says what to write. Limits: a regex such as `^[a-z]` that matches many but not all namespaces, or a
label every namespace carries, is accepted; the check cannot know your cluster's namespaces.

## Inline credentials are refused

ESO providers take secret **references**, never values. Because the chart cannot know every
provider's fields, the refusal is a shape-and-name check over everything under `spec.provider`:

- a key ending in `Ref` must hold an object (a reference such as `{name, key, namespace}`), never a string;
- a non-empty string under a credential-named key (`password`, `secret`, `token`, `apiKey`, `privateKey`,
  `accessKey`, `credential`, `jwt`, `bearer`, `passphrase`; for a `value` key, its parent's name counts)
  is refused, except inside a `*Ref` object;
- a string that looks like credential material (PEM block, JWT, `hvs.`/`hvb.`/`hvr.` Vault tokens, AWS access key
  IDs, GitHub and GitLab tokens, `sk-` keys) is refused anywhere.

This is a heuristic, not a proof. It does **not** catch: a literal secret under a key with an unremarkable
name; high-entropy strings without a known prefix; secret material split across fields; a secret stored in a
Secret that the reference points at (that is the point of references). It can also refuse a legitimate value
that happens to match, for example a non-secret field named like a credential; use the provider's reference
form instead. Review store values like any other secret-adjacent change. The chart cannot stop a provider
using ambient identity (a node or pod identity) if the block you declare asks for it.

## Breaking changes

- `stores[].conditions` is now required (see above). Existing stores without it must add one before upgrading, for
  example `conditions: [{namespaces: [external-secrets]}]` (the namespaces whose `ExternalSecret`s use the store).
- The provider-specific shape is removed (next section).

## Migration from the provider-specific shape (breaking)

Earlier versions selected the provider with a string and a sibling block. That shape is removed. It is not
ignored: the values schema refuses it, in Helm and in the custom resource definition generated from it, with
`/stores/0/provider: got string, want object` (Helm) or the equivalent admission error. The provider block moves
under `provider`.

Old (`gcpsm` or `ovh`):

```yaml
stores:
  - name: gcp-secret-manager
    conditions: [{namespaces: [team-a]}]   # new: required
    provider: gcpsm
    gcpsm:
      projectID: my-project
      auth:
        workloadIdentity:
          serviceAccountRef: {name: external-secrets, namespace: external-secrets}
          clusterLocation: europe-west1-b
          clusterName: my-cluster
```

New:

```yaml
stores:
  - name: gcp-secret-manager
    conditions: [{namespaces: [team-a]}]
    provider:
      gcpsm:
        projectID: my-project
        auth:
          workloadIdentity:
            serviceAccountRef: {name: external-secrets, namespace: external-secrets}
            clusterLocation: europe-west1-b
            clusterName: my-cluster
```

The rendered `ClusterSecretStore` is semantically identical to the old one (only YAML key order and quoting
differ), so no store is recreated or changed on upgrade; CI compares the two.

## Going back to 0.16.1

First set External Secrets' chart value `rbac.serviceAccountTokenCreate` to `true`, then install the older chart. The Role and the
RoleBinding go with it.

## Tests

`tests/e2e-account-token.sh` (CI job `chart-e2e-secret-stores-account-token`, with External Secrets 2.15.0 and 3.0.0): three stores, two of them with
one account in a namespace of its own, go from the published chart to this one and back. With either setting of
`rbac.serviceAccountTokenCreate` the stores are Ready and a changed value arrives; a store whose account has no Role is not Ready without the
general setting and Ready with it; with the previous chart, which renders no Role, the three are not Ready either.

`tests/e2e-external-secrets.sh` (CI job `chart-e2e-secret-stores-external-secrets`): `externalSecrets` on a disposable kind cluster with External Secrets 2.15.0.
A hand-made Secret exists before the chart is installed and is taken over in place (same uid, value unchanged, no ownerReference, never missing
while polled every 0.5 s, a key the entry does not list removed); a Secret that did not exist is created; a second namespace is served; a rotation
of the source reaches the Secrets with the same uid; a namespace the store does not allow gets nothing (control); removing the entries from the
release removes the ExternalSecrets, the Role name and the namespace condition, and leaves the Secrets in place.

`tests/e2e-secret-readers.sh`: `secretReaders` on a disposable kind cluster with External Secrets 2.15.0, together with the consumer's own
SecretStore and ServiceAccount (rendered by the restore-check chart). The Role and RoleBinding are applied BEFORE the account exists; the listed
entry then reaches an ExternalSecret in the consumer's namespace and equals the source; controls: another entry of the same remote namespace
is refused and creates no Secret, an ExternalSecret in another namespace cannot use the store, access reviews show the account reads exactly the
listed entry (not another, not a list, nothing in its own namespace) and a same-named account in another namespace has no right. The platform's
ClusterSecretStore stays Ready when the consumer's objects are removed, and again when the readers are removed from the release.

`tests/e2e-crd-roundtrip.sh` (CI job `chart-crd-roundtrip-secret-stores`): the chart can be installed as a Krateo
composition, where the values travel through a CRD generated from `values.schema.json`. The job generates that CRD
with core-provider's own generator, applies it on kind, and requires deep `ovh`, `vault` and `aws` provider blocks to
read back identical, and the removed shape, two providers, an empty provider and a scalar provider value to be refused.

`tests/e2e-provider-access.py` (CI job `chart-e2e-secret-stores-provider-access`): the chart installed as a composition under
core-provider with External Secrets on kind (`rbac.serviceAccountTokenCreate: false`, so every store works through the Role this chart renders). Arms: first install; adoption of hand-applied objects with a Secret in the namespace
(same UIDs, same rules, Helm owner, keep on the namespace only, the Secret unchanged and read by a store); adding a name (a store that lacked it reads it);
deleting the composition (the namespace and the Secret survive with the same UIDs, the ServiceAccount, Role and RoleBinding and the
ClusterSecretStore are gone, the service account can no longer read, a copy synced earlier stays but is not refreshed, a reinstall brings
the access back); removing and restoring the option (after a keep annotation that the adopted rights already carried has been removed by hand: the test records that Helm leaves it in place, then removes it with kubectl).

`python tests/test_render.py` (needs `helm`, PyYAML, jsonschema): defaults fail; each golden in `tests/golden/`
(`gcpsm`, `ovh`, `vault`, `aws`) matches byte for byte and validates against the real ESO `ClusterSecretStore`
CRD (`helm pull` of the ESO chart 2.15.0, or an unpacked chart in `ESO_CHART_DIR`); the gcpsm render equals the
pre-rework render; the removed shape, provider-shape errors and inline credentials are refused, each paired with
a control and with false-positive controls. To refresh a golden after an intended change, render the matching
`*.values.yaml` and replace the chart version with `CHART_VERSION`.
