# autoshift-pattern

Deploys [AutoShift](https://github.com/auto-shift/autoshiftv2) through the Validated Patterns
operator. AutoShift owns ACM and its own Argo CD, `infra-gitops`, with the PolicyGenerator CMP, so both
OCI and git mode work.

This repository is values plus one small chart that installs ACM once. The clustergroup deploys
AutoShift's own charts at one release; nothing is added to AutoShift and nothing else from the
Validated Patterns framework is used.

## How it works

```text
Validated Patterns operator
  installs the GitOps operator and its cluster-wide Argo CD, vp-gitops
  └─ clustergroup chart (0.9.*)                values-global.yaml + values-hub.yaml
     ├─ acm-bootstrap                          ACM, created once (charts/acm-bootstrap)
     ├─ autoshift-policy-foundation            ┐ AutoShift's own policy charts that create
     ├─ autoshift-cluster-config-maps          │ infra-gitops, AutoShift's Argo CD with the
     ├─ autoshift-openshift-gitops             ┘ PolicyGenerator CMP
     └─ autoshift                              AutoShift's top-level chart
        └─ ApplicationSet in openshift-gitops  every other policy, run by infra-gitops
```

AutoShift's ApplicationSet runs on `infra-gitops`, which AutoShift's `openshift-gitops` policy creates,
and that policy normally comes from the ApplicationSet. A native install breaks that circle with
AutoShift's `openshift-gitops` bootstrap chart, installed with Helm. That cannot work here: the
operator already owns the GitOps Subscription. So the clustergroup delivers the three policy charts the
circle depends on, and the `autoshift` application excludes them through `excludePolicies`, leaving one
owner for each. All three are plain Helm charts, so they render without the CMP, and the tests prove
they render exactly as the `autoshift` chart would render them.

The ordering takes care of itself. `infra-gitops` cannot exist until ACM is up and those three
policies are compliant, so no AutoShift Application syncs before ACM's CRDs exist or before the CMP is
in place. The clustergroup applications retry until then.

### Who owns what

| Object | Owner |
|---|---|
| ACM: Subscription, MultiClusterHub, upgrades | AutoShift's ACM policy. `acm-bootstrap` only creates them, from the hub clusterset's `acm-*` labels, and Argo CD ignores their spec |
| `infra-gitops`, with the CMP, which runs every policy Application | AutoShift's `openshift-gitops` policy, which looks up the CMP images on the running cluster |
| GitOps operator on managed clusters | AutoShift's GitOps OperatorPolicy |
| GitOps operator on the hub | The Validated Patterns operator, from `main.gitops` in `values-global.yaml` |
| `vp-gitops` and the five applications above | The Validated Patterns operator |

The hub's GitOps operator Subscription is the one object AutoShift cannot own. The operator installs
GitOps before anything else runs, rewrites the Subscription's whole spec whenever it drifts, offers no
way to turn that off, and always sets `ARGOCD_CLUSTER_CONFIG_NAMESPACES` to `*`. So the hub clusterset
sets `gitops: 'false'`, an existing AutoShift label, which keeps AutoShift's OperatorPolicy off that
Subscription. AutoShift still creates and owns `infra-gitops` on the hub.

## Install

1. Fork this repository. Edit `values-hub.yaml` with your clustersets, exactly as you would AutoShift's
   `clustersets/*.yaml`.

2. From a clone of your fork:

   ```console
   ./pattern.sh make install
   ```

   Or install the Validated Patterns operator from OperatorHub and create the Pattern yourself:

   ```yaml
   apiVersion: gitops.hybrid-cloud-patterns.io/v1alpha1
   kind: Pattern
   metadata:
     name: autoshift
     namespace: openshift-operators
   spec:
     clusterGroupName: hub
     gitSpec:
       targetRepo: https://github.com/<you>/autoshift-pattern.git
       targetRevision: main
     multiSourceConfig:
       enabled: true
       clusterGroupChartVersion: "0.9.*"
   ```

3. Once ACM is running, add the hub to its self-managed clusterset, as in the AutoShift quickstart.
   Nothing in AutoShift places on the hub until it is in that clusterset:

   ```console
   oc get mch -A -w
   oc label managedcluster local-cluster cluster.open-cluster-management.io/clusterset=hub --overwrite
   ```

## Values that must agree

Because the clustergroup gives the three policy charts these values files directly, two things the
`autoshift` chart would otherwise compute are written out. `scripts/test.sh` fails if either is wrong.

- `autoshift.evaluationInterval` is set explicitly in `values-global.yaml`.
- `hubClusterSets.<hub>.config.gitops.policyGenerator` equals the global `policyGenerator`.

`excludePolicies` must keep `policy-foundation`, `cluster-config-maps` and `openshift-gitops`.

## Git mode

In `values-global.yaml`, replace `autoshiftOciRepo` with `autoshiftGitRepo` and
`autoshiftGitBranchTag`, and set `policyGenerator: true`. In `values-hub.yaml`, set the hub's
`config.gitops.policyGenerator: true` and point the four AutoShift applications at autoshiftv2: the
three policy applications at `policies/stable/<name>`, `autoshift` at `autoshift`, each with
`chartVersion` set to the branch or tag, and remove the `autoshift` application's
`autoshiftOciVersion` override. `tests/values-git.yaml` is exactly that change.

## Upgrading

Change the `autoshiftVersion` anchor in `values-hub.yaml`. Every AutoShift application follows it, and
the policy charts the ApplicationSet deploys follow the `autoshift` application's version.

## Uninstall

`./pattern.sh make uninstall` follows the operator's standard phases and deletes the five
applications. ACM's objects carry `Delete=false` and stay.

## Testing

`scripts/test.sh` needs `helm`, `yq` and `git`. In OCI and in git mode it renders the clustergroup
chart with these values and the operator's parameters, then every application it emits with that
application's own value files and parameters. It fails unless each of the three policy charts renders
exactly as the `autoshift` chart would render it. CI runs it on every pull request.

## Limits

- **One manual step:** the hub's clusterset label, the same as in a native AutoShift install.
- **The hub's GitOps operator version is the Validated Patterns operator's,** set through
  `main.gitops`. AutoShift's `gitops-*` labels apply to managed clusters.
- **The three policy applications' prune and self-heal are fixed** in `values-hub.yaml`. With
  `autoshift.dryRun: true`, set both false there too, as AutoShift does for its own.
