#!/usr/bin/env bash
# Render tests for the pattern. Needs helm, yq and git.
#
# Renders the chain the way it runs. The operator renders the Validated Patterns clustergroup chart with
# this repository's values files and the global.* parameters it injects. Every Application clustergroup
# emits is then rendered with that Application's own value files and parameters. The three AutoShift
# policy charts delivered by the clustergroup must render exactly as the autoshift chart would render
# them, which is what keeps this pattern AutoShift's own install rather than a copy of it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
pass() { echo "  ok    $*"; }
fail() { echo "  FAIL  $*"; FAILURES=$((FAILURES + 1)); }
app() { yq "select(.kind == \"Application\" and .metadata.name == \"$2\")" "$1"; }
POLICIES="policy-foundation cluster-config-maps openshift-gitops"

# The parameters the patterns-operator injects into the clustergroup chart (argo.go).
OPERATOR_PARAMS=(
  --set global.vpArgoNamespace=vp-gitops
  --set global.repoURL=https://git.example.com/autoshift-pattern.git
  --set global.targetRevision=main
  --set global.namespace=openshift-operators
  --set global.clusterPlatform=AWS
  --set global.clusterVersion=4.22
  --set global.localClusterName=local-cluster
)

CG_VERSION="$(yq '.main.multiSourceConfig.clusterGroupChartVersion' values-global.yaml)"
helm pull clustergroup --repo https://charts.validatedpatterns.io --version "$CG_VERSION" --untar -d "$WORK/cg" >/dev/null 2>&1
VERSION="$(yq 'explode(.) | .clusterGroup.applications.autoshift.chartVersion' values-hub.yaml)"
helm pull oci://quay.io/autoshift/autoshift --version "$VERSION" --untar -d "$WORK/oci" >/dev/null 2>&1
for p in $POLICIES; do
  helm pull "oci://quay.io/autoshift/policies/$p" --version "$VERSION" --untar -d "$WORK/oci" >/dev/null 2>&1
done
git -c advice.detachedHead=false clone -q --depth 1 --branch "v$VERSION" https://github.com/auto-shift/autoshiftv2.git "$WORK/git"

# Arguments that reproduce what Argo CD applies for one Application: its value files (missing ones are
# ignored, as the Application says), then its parameters.
argo_args() {
  local a="$1" src
  src="$(echo "$a" | yq '(.spec.sources // [.spec.source]) | .[-1]')"
  ARGS=()
  for f in $(echo "$src" | yq '.helm.valueFiles[]'); do
    f="${f#\$patternref}"; f="${f#/}"
    [ -f "$f" ] && ARGS+=(-f "$f")
  done
  # A site in git mode edits its values files; the test layers the git-mode file on top instead.
  ARGS+=(${MODE_FILES[@]+"${MODE_FILES[@]}"})
  while IFS=$'\t' read -r name value; do
    ARGS+=(--set-string "$name=$value")
  done < <(echo "$src" | yq -r '(.helm.parameters // [])[] | [.name, .value] | @tsv')
}

check() {
  local mode="$1"; shift
  local extra=("$@")
  MODE_FILES=(${extra[@]+"${extra[@]}"})
  local CG="$WORK/cg-$mode.yaml"
  echo "== $mode mode: clustergroup"
  if helm template autoshift-hub "$WORK/cg/clustergroup" -f values-global.yaml -f values-hub.yaml ${extra[@]+"${extra[@]}"} "${OPERATOR_PARAMS[@]}" > "$CG" 2> "$WORK/err"; then
    pass "renders $(yq '.version' "$WORK/cg/clustergroup/Chart.yaml") with these values, schema included"
  else
    fail "clustergroup: $(cat "$WORK/err")"; return
  fi
  local names; names="$(yq -N 'select(.kind == "Application") | .metadata.name' "$CG" | sort | tr '\n' ' ')"
  [ "$names" = "acm-bootstrap autoshift autoshift-cluster-config-maps autoshift-openshift-gitops autoshift-policy-foundation " ] \
    && pass "emits ACM bootstrap and AutoShift's four charts" || fail "Applications: $names"
  [ -z "$(yq -N 'select(.kind == "ArgoCD") | .metadata.name' "$CG")" ] \
    && pass "creates no Argo CD of its own (singleArgoCD)" || fail "clustergroup renders an ArgoCD"
  [ "$(yq -N 'select(.kind == "Application" and .metadata.name != "autoshift") | .spec.syncPolicy.retry.limit' "$CG" | sort -u)" = -1 ] \
    && pass "bootstrap applications retry until ACM is up" || fail "a bootstrap application has bounded retry"

  # AutoShift's own chart.
  local chart="$WORK/oci/autoshift"; [ "$mode" = git ] && chart="$WORK/git/autoshift"
  argo_args "$(app "$CG" autoshift)"
  local AS="$WORK/as-$mode.yaml"
  if helm template autoshift "$chart" ${ARGS[@]+"${ARGS[@]}"} > "$AS" 2> "$WORK/err"; then
    pass "autoshift chart renders, AutoShift's validators included"
  else
    fail "autoshift chart: $(cat "$WORK/err")"; return
  fi
  [ "$(yq -N 'select(.kind == "ApplicationSet") | .metadata.namespace' "$AS")" = openshift-gitops ] \
    && pass "ApplicationSet in openshift-gitops, run by AutoShift's infra-gitops" || fail "ApplicationSet is not in openshift-gitops"
  [ -z "$(app "$AS" autoshift-cluster-config-maps)" ] && pass "autoshift chart leaves cluster-config-maps to the clustergroup" \
    || fail "autoshift chart still renders cluster-config-maps"
  local gen; gen="$(yq -N 'select(.kind == "ApplicationSet") | .spec.generators[] | (.list.elements[].name // (.git.files[] | select(.exclude) | .path))' "$AS" | tr '\n' ' ')"
  for p in policy-foundation openshift-gitops; do
    if [ "$mode" = oci ]; then
      echo "$gen" | grep -qw -- "$p" && fail "ApplicationSet still generates $p" || pass "ApplicationSet leaves $p to the clustergroup"
    else
      echo "$gen" | grep -q -- "/$p/" && pass "ApplicationSet leaves $p to the clustergroup" || fail "ApplicationSet does not exclude $p"
    fi
  done
  [ "$(app "$AS" autoshift-cluster-labels | yq '.spec.sources[0].helm.valuesObject.hubClusterSets.hub.labels.gitops')" = false ] \
    && pass "hub has gitops: 'false', leaving the operator's Subscription alone" || fail "hub gitops label is not false"

  # Re-enable the three charts to see exactly what the autoshift chart would pass them.
  local REF="$WORK/ref-$mode.yaml"
  helm template autoshift "$chart" ${ARGS[@]+"${ARGS[@]}"} --set 'excludePolicies=null' > "$REF"
  local tpl; tpl="$(yq -N 'select(.kind == "ApplicationSet") | .spec.generators[] | (.list.template // .git.template) | select(.spec.sources[0].helm.valuesObject) | .spec.sources[0].helm.valuesObject' "$REF" | head -n 1000)"
  echo "$tpl" > "$WORK/vo-appset.yaml"
  app "$REF" autoshift-cluster-config-maps | yq '.spec.sources[0].helm.valuesObject' > "$WORK/vo-cluster-config-maps.yaml"
  for p in $POLICIES; do
    local pc="$WORK/oci/$p"; [ "$mode" = git ] && pc="$WORK/git/policies/stable/$p"
    local vo="$WORK/vo-appset.yaml"; [ "$p" = cluster-config-maps ] && vo="$WORK/vo-cluster-config-maps.yaml"
    argo_args "$(app "$CG" "autoshift-$p")"
    if ! helm template "autoshift-$p" "$pc" ${ARGS[@]+"${ARGS[@]}"} > "$WORK/got.yaml" 2> "$WORK/err"; then
      fail "$p: $(cat "$WORK/err")"; continue
    fi
    helm template "autoshift-$p" "$pc" -f "$vo" > "$WORK/want.yaml"
    if diff -q "$WORK/want.yaml" "$WORK/got.yaml" > /dev/null; then
      pass "$p renders exactly as the autoshift chart would render it"
    else
      fail "$p differs from the autoshift chart's render: $(diff "$WORK/want.yaml" "$WORK/got.yaml" | head -8 | tr '\n' ' ')"
    fi
  done

  # ACM, created once.
  argo_args "$(app "$CG" acm-bootstrap)"
  if helm template acm-bootstrap charts/acm-bootstrap ${ARGS[@]+"${ARGS[@]}"} > "$WORK/acm.yaml" 2> "$WORK/err"; then
    local ch; ch="$(yq -N 'select(.kind == "Subscription") | .spec.channel' "$WORK/acm.yaml")"
    [ "$ch" = "$(yq '.hubClusterSets.hub.labels.acm-channel' values-hub.yaml)" ] \
      && pass "ACM installed from the hub's acm-channel ($ch)" || fail "ACM channel $ch"
    [ "$(yq -N 'select(.kind != "Namespace") | .metadata.annotations["argocd.argoproj.io/sync-options"] | test("Delete=false")' "$WORK/acm.yaml" | sort -u)" = true ] \
      && pass "ACM objects survive removal of the application" || fail "an ACM object lacks Delete=false"
  else
    fail "acm-bootstrap: $(cat "$WORK/err")"
  fi
  [ "$(app "$CG" acm-bootstrap | yq '[.spec.ignoreDifferences[].kind] | sort | join(",")')" = "MultiClusterHub,OperatorGroup,Subscription" ] \
    && pass "acm-bootstrap never writes back over AutoShift's ACM policy" || fail "acm-bootstrap ignoreDifferences incomplete"
}

check oci
check git -f tests/values-git.yaml

echo "== consistency"
[ "$(yq '.policyGenerator' values-global.yaml)" = "$(yq '.hubClusterSets.hub.config.gitops.policyGenerator' values-hub.yaml)" ] \
  && pass "policyGenerator agrees with the hub's config.gitops.policyGenerator" || fail "policyGenerator disagrees with the hub config"
if helm template autoshift-hub "$WORK/cg/clustergroup" -f values-global.yaml -f values-hub.yaml "${OPERATOR_PARAMS[@]}" --set global.deletePattern=DeleteChildApps \
  | yq -e 'select(.kind == "Application")' > /dev/null 2>&1; then
  fail "clustergroup keeps its applications while the Pattern is deleted"
else
  pass "applications removed in the DeleteChildApps phase, so uninstall follows the standard flow"
fi

echo
if [ "$FAILURES" -gt 0 ]; then echo "$FAILURES check(s) failed"; exit 1; fi
echo "all checks passed"
