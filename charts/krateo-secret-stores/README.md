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

## `providerAccess`: the protected namespace for the `kubernetes` provider

The External Secrets `kubernetes` provider reads Secrets from one namespace. A store of that provider may carry
`providerAccess`, and the chart then also renders what the provider needs, so the whole store is declared in one place:

| Field | Required | Notes |
|---|---|---|
| `stores[].providerAccess.secretNames` | yes | the Secret names the account may read: a non-empty list of Secret names, unique, lower-case letters, digits, `-` and `.`; no slash, no wildcard |
| `stores[].providerAccess.manageNamespace` | no | create the namespace too (`true` when omitted); `false` when something else creates it |
| `stores[].providerAccess.namespaceLabels` | no | labels on the namespace, merged over `pod-security.kubernetes.io/enforce: restricted` |

It renders the Namespace (`provider.kubernetes.remoteNamespace`), the ServiceAccount named in
`provider.kubernetes.auth.serviceAccount` (no token mounted), a Role `<serviceaccount>-read` that allows **only `get`** on the
listed Secret names, and a RoleBinding. Nothing cluster-scoped is rendered. Without `providerAccess` none of it is rendered, and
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

## `namespacedStores`: one namespace reads a few named Secrets of another

A `ClusterSecretStore` serves the namespaces its `conditions` name, and widening those conditions opens every entry the store can read. When a
single other namespace needs a few named Secrets (for example a scratch namespace of a backup restore check that needs one read-only storage key),
declare it here instead. Default: empty, nothing rendered. Each item:

```yaml
namespacedStores:
  - namespace: restore-check-scratch      # where the SecretStore and its ServiceAccount live: the ONLY namespace that can use the store
    name: reader-store                    # SecretStore name
    remoteNamespace: platform-secrets     # whose Secrets are read
    entries: [example-reader-key]         # exactly these Secret names, get only
    # serviceAccountName: reader-store    # optional, the store's name when omitted
```

Per item the chart renders, and nothing cluster-scoped: a `ServiceAccount` in `namespace` (no token mounted; External Secrets asks for one), the
`SecretStore` (`external-secrets.io/v1`, provider `kubernetes`, signing in as that account) in `namespace`, and in `remoteNamespace` a `Role` with
`get` on exactly `entries` plus a `RoleBinding` to that account. No existing right becomes wider; a `ClusterSecretStore` and `providerAccess` are
not touched. Refused at render: empty or missing `entries` (an empty list would grant nothing), a wildcard, a slash, a duplicate entry, a missing
`namespace`, `name` or `remoteNamespace`, an unknown key, the same store twice.

- `namespace` must exist when the release is applied; the chart does not create it (so it cannot clash with whatever owns it).
- External Secrets' controller must be allowed to create tokens for the account (`serviceaccounts/token`). Its default install is.
- It is provider-neutral on the consumer side: whoever uses another secret manager declares their own `SecretStore`; consumers only take
  `storeRef {name, kind}`. This chart does not create Vault or OpenBao roles or policies: for those, grant the store exactly the entries it needs.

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

## Tests

`tests/e2e-namespaced-store.sh`: `namespacedStores` on a disposable kind cluster with External Secrets 2.15.0. The listed entry reaches an
ExternalSecret in the store's namespace and equals the source; controls: another entry of the same remote namespace is refused and creates
no Secret, an ExternalSecret in another namespace cannot use the store, and access reviews show the account reads exactly the listed entry
(not another, not a list, nothing in its own namespace) and a same-named account in another namespace has no right.

`tests/e2e-crd-roundtrip.sh` (CI job `chart-crd-roundtrip-secret-stores`): the chart can be installed as a Krateo
composition, where the values travel through a CRD generated from `values.schema.json`. The job generates that CRD
with core-provider's own generator, applies it on kind, and requires deep `ovh`, `vault` and `aws` provider blocks to
read back identical, and the removed shape, two providers, an empty provider and a scalar provider value to be refused.

`tests/e2e-provider-access.py` (CI job `chart-e2e-secret-stores-provider-access`): the chart installed as a composition under
core-provider with External Secrets on kind. Arms: first install; adoption of hand-applied objects with a Secret in the namespace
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
