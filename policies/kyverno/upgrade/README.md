# Kyverno upgrade: chart 3.3.7 (v1.13.4) to 3.9.2 (v1.19.2)

`e2e.sh` proves the upgrade on a disposable kind cluster against the platform's real
onboarding state, before the upgrade is run on a live cluster.

## What it checks

1. It installs Kyverno 3.3.7 with the live release's values.
2. It applies the live onboarding Kyverno RBAC and the `tenant-namespace-on-login`
   policy.
3. It onboards two tenants through the real trigger, a `<user>-clientconfig` Secret in
   `krateo-system`, and records the UID of every object generated for them.
4. As a baseline, it deletes one generated Role on 1.13 and records whether Kyverno
   recreates it.
5. It runs `helm upgrade` to 3.9.2 with [`../kyverno-values.yaml`](../kyverno-values.yaml)
   **only**: no `--reuse-values`, no carried hook pins.
6. It asserts:
   - the release is `deployed`, every controller runs v1.19.2, and the onboarding
     policy is Ready;
   - every generated tenant object still exists with the **same UID**, so nothing was
     lost or recreated;
   - a login after the upgrade still gets its tenant;
   - deleting a generated Role behaves as it did on 1.13.

## Run

Export the inputs read-only from the cluster being upgraded, then run the test against
a kind cluster:

```sh
helm get values kyverno -n kyverno -o yaml > old-values.yaml
kubectl get clusterrole -o json \
  | jq '[.items[] | select(.metadata.name | test("^kyverno:tenant"))
         | del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
               .metadata.managedFields, .metadata.annotations)]' > onboarding-rbac.json
kubectl get clusterpolicy tenant-namespace-on-login -o json \
  | jq 'del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.generation,
            .metadata.creationTimestamp, .metadata.managedFields, .metadata.annotations)' \
  > onboarding-policy.json

kind create cluster --name kyverno-upgrade --kubeconfig ./kind.kubeconfig
KUBECONFIG=./kind.kubeconfig ./e2e.sh old-values.yaml onboarding-rbac.json onboarding-policy.json
```

## Result for krateo-demo (2026-10-29)

Inputs were exported from krateo-demo. Every check passed:

- the upgrade itself;
- all tenant objects kept their UIDs;
- onboarding works after the upgrade.

**Finding, not caused by the upgrade.** The demo's onboarding policy does not recreate
a deleted generated object on either version, even though its rules set
`synchronize: true`. This is an existing gap in the onboarding policy. It is in scope
for the onboarding policy's migration to `GeneratingPolicy`.

**Measured on krateo-demo (by the installer session, 2026-10-29), which the kind proof
cannot show.** The one removal in the 1.13 to 1.19 range that could affect a live
cluster is `kyverno.io/v1beta1` UpdateRequest, which is no longer served. It cannot
fire on the demo: the CRD's storage version is already `v2` and there are 0 live
UpdateRequests. UpdateRequests are transient, so replaying exported state on kind
cannot reproduce the live set. The two other removals in range are harmless here:
- #12840 (1.15) removed the legacy CLI test schema; our suites already use
  `cli.kyverno.io/v1alpha1`.
- #13273 (1.16) removed duplicate internal webhook paths; Kyverno regenerates its own
  webhook configurations.

## Then, on the live cluster

```sh
helm upgrade kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 \
  -n kyverno -f policies/kyverno/kyverno-values.yaml --wait --timeout 15m
```

`kyverno.io/v1` ClusterPolicy is deprecated in 1.19, but it is still served and
existing policies keep working. Kyverno is removing the legacy API (kyverno#17493).
New policies are written as `policies.kyverno.io/v1` ValidatingPolicy and
GeneratingPolicy.
