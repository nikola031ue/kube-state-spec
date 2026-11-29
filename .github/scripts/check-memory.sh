#!/usr/bin/env bash
# Memory budget of the monitoring (spec 006 SC-011): every container has a memory limit and the sum
# over all monitoring releases is at most 2,384 MiB (2.5 GB).
#   check-memory.sh           renders every release whose targetNamespace is "monitoring"
#   check-memory.sh --stdin   checks a manifest stream
# Counts also the containers prometheus-operator makes at run time: from the Prometheus and
# Alertmanager objects, and one config reloader per copy of each (operator argument). An unknown
# limit is an error, never 0. Requires helm, yq v4 and jq.
set -euo pipefail
MAX_MIB="${MAX_MIB:-2384}"

FILTER='
  def mib: if . == null then null else tostring
    | if test("^[0-9]+Mi$") then (rtrimstr("Mi") | tonumber)
      elif test("^[0-9]+Gi$") then (rtrimstr("Gi") | tonumber * 1024)
      else null end end;
  def entry($who; $limit; $n): {who: $who, mib: ($limit | mib), n: $n};
  (map(select(.kind == "Deployment") | .spec.template.spec.containers[].args[]?
       | select(startswith("--config-reloader-memory-limit=")) | split("=")[1]) | first) as $reloader
  | [ .[] | . as $o
      | if .kind == "Deployment" or .kind == "StatefulSet" then
          .spec.template.spec.containers[]
          | entry("\($o.kind)/\($o.metadata.name)/\(.name)"; .resources.limits.memory; ($o.spec.replicas // 1))
        elif .kind == "DaemonSet" or .kind == "Job" then
          .spec.template.spec.containers[]
          | entry("\($o.kind)/\($o.metadata.name)/\(.name)"; .resources.limits.memory; 1)
        elif .kind == "Pod" then
          .spec.containers[] | entry("Pod/\($o.metadata.name)/\(.name)"; .resources.limits.memory; 1)
        elif .kind == "Prometheus" or .kind == "Alertmanager" then
          entry("\(.kind)/\(.metadata.name)"; .spec.resources.limits.memory; (.spec.replicas // 1)),
          entry("\(.kind)/\(.metadata.name)/config-reloader"; $reloader; (.spec.replicas // 1))
        else empty end ]'

manifests() {
  if [[ "${1-}" == --stdin ]]; then cat; return; fi
  # shellcheck source=lib.sh
  source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
  local h dir
  for h in clusters/*/*/helm.yaml; do
    [[ "$(yq_doc "$h" HelmRelease .spec.targetNamespace)" == monitoring ]] || continue
    dir="$(dirname "$h")"
    echo "---"
    helm template "$(yq_doc "$h" HelmRelease .spec.releaseName)" "$(yq_doc "$h" OCIRepository .spec.url)" \
      --version "$(yq_doc "$h" OCIRepository .spec.ref.tag)" -n monitoring -f "$dir/values.yaml"
  done
}

json="$(manifests "$@" | yq eval-all -o=json -I=0 '.' - | jq -s 'map(select(. != null))' | jq "$FILTER")"
[[ "$(jq length <<<"$json")" -gt 0 ]] || { echo "ERROR: no containers found" >&2; exit 1; }
jq -r '.[] | "\(.mib // "NO LIMIT") MiB x \(.n)  \(.who)"' <<<"$json"
if [[ "$(jq '[.[] | select(.mib == null)] | length' <<<"$json")" -gt 0 ]]; then
  echo "ERROR: a container has no memory limit in Mi or Gi" >&2
  exit 1
fi
sum="$(jq '[.[] | .mib * .n] | add' <<<"$json")"
echo "sum: $sum MiB, at most $MAX_MIB MiB"
if (( sum > MAX_MIB )); then echo "ERROR: over the memory budget" >&2; exit 1; fi
