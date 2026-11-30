#!/usr/bin/env bash
# Retention (spec 006 FR-021): Prometheus, Loki and Tempo, with the images and settings kube-state
# renders, delete old data and keep newer data, with a few minutes of retention; Loki also with its real
# 24 h and lines that are 26 and 22 hours old. Requires helm, yq, jq, docker and curl.
#   e2e-retention.sh [loki|prometheus|tempo]...    default: all three
#   KEEP_FOREVER=1   the stores delete nothing: the test must fail (its own control)
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dir="$(mktemp -d)"; chmod 755 "$dir"
trap 'docker rm -f ret-loki ret-prometheus ret-tempo >/dev/null 2>&1 || true; rm -rf "$dir" 2>/dev/null || true' EXIT
fail() { echo "ERROR: $*" >&2; docker logs "ret-${store:-x}" 2>&1 | grep -v "query=" | tail -60 >&2 || true; exit 1; }
render() { # release
  local h="clusters/local/$1/helm.yaml"
  helm template "$1" "$(yq_doc "$h" OCIRepository .spec.url)" --version "$(yq_doc "$h" OCIRepository .spec.ref.tag)" \
    -n monitoring -f "clusters/local/$1/values.yaml" 2>/dev/null
}
same() { echo "$1: $2 (expected $3)"; [[ "$2" == "$3" ]] || fail "$1"; }
url() { echo "http://$(docker port "ret-$1" "$2/tcp" | head -1)"; }
eventually() { # what seconds command...
  local what="$1" end=$((SECONDS + $2)); shift 2
  until "$@"; do (( SECONDS < end )) || fail "not within the time: $what"; sleep 2; done
  echo "ok: $what (at ${SECONDS} s)"
}
not() { ! "$@"; }

loki_run() { # retention
  local u now
  K="$1" yq '.limits_config.retention_period = strenv(K)' "$dir/loki.yaml" > "$dir/loki-run.yaml"
  [[ -z "${KEEP_FOREVER-}" ]] || yq -i '.limits_config.retention_period = "0s"' "$dir/loki-run.yaml"
  chmod 644 "$dir"/*.yaml; mkdir -m 777 "$dir/data-$1"
  docker run -d --name ret-loki -p 127.0.0.1:0:3100 -v "$dir/loki-run.yaml:/c.yaml:ro" -v "$dir/data-$1:/var/loki" \
    -v "$dir/runtime-config.yaml:/etc/loki/runtime-config/runtime-config.yaml:ro" "$img" -config.file=/c.yaml >/dev/null
  u="$(url loki 3100)"
  eventually "Loki is ready" 90 curl -sf -o /dev/null "$u/ready"
  [[ -n "${KEEP_FOREVER-}" ]] || same "retention in force" "$(curl -s "$u/config" | yq '.limits_config.retention_period')" "$2"
  now="$(date +%s)"
  push() { # name age in seconds
    curl -sf -H 'Content-Type: application/json' "$u/loki/api/v1/push" \
      --data "{\"streams\":[{\"stream\":{\"line\":\"$1\"},\"values\":[[\"$(( $(date +%s) - $2 ))000000000\",\"line $1\"]]}]}" || fail "push of $1"
  }
  has() {
    curl -s --get "$u/loki/api/v1/query_range" --data-urlencode "query={line=\"$1\"}" --data-urlencode "start=$((now - 28 * 3600))000000000" \
      --data-urlencode "end=$(date +%s)000000000" | jq -e '.data.result | length > 0' >/dev/null 2>&1
  }
  data="$dir/data-$1"
  chunks() { sudo find "$data/chunks/fake" -type f | wc -l; }
  fewer() { [[ "$(chunks)" -lt "$1" ]]; }
  push old "$3"; [[ -z "$4" ]] || push kept "$4"
  curl -sf -X POST "$u/flush" || fail "flush"      # older than 3 h: only the disk is asked
  eventually "the old line is there before" 40 has old
  # Loki writes its index out every 15 minutes, or when it stops.
  docker restart -t 60 ret-loki >/dev/null
  u="$(url loki 3100)"
  eventually "Loki is ready again" 90 curl -sf -o /dev/null "$u/ready"
  eventually "the old line is there after the restart" 60 has old
  [[ -z "$4" ]] || eventually "the younger line is there too" 30 has kept
  # A deleted line can still come from the memory of the process that read it: the files decide, then a
  # new process is asked.
  local before; before="$(chunks)"
  same "chunk files before" "$before" "$([[ -n "$4" ]] && echo 2 || echo 1)"
  eventually "the old line's chunk file is deleted" 900 fewer "$before"
  same "chunk files after" "$(chunks)" "$([[ -n "$4" ]] && echo 1 || echo 0)"
  docker restart -t 60 ret-loki >/dev/null
  u="$(url loki 3100)"
  eventually "Loki is ready" 90 curl -sf -o /dev/null "$u/ready"
  if [[ -z "$4" ]]; then push kept 0; fi
  eventually "the younger line is kept" 40 has kept
  # Recent lines are also in the write-ahead log, which the restart replays: there only the files count.
  [[ -z "$4" ]] || eventually "the old line is not found any more" 5 not has old
  docker rm -f ret-loki >/dev/null
}

loki() {
  store=loki; local m img cfg
  m="$(render loki)"
  img="$(yq -N 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].image' <<<"$m" | grep -v '^null$' | head -1)"
  cfg="$(yq -N 'select(.kind == "ConfigMap" and .metadata.name == "loki") | .data."config.yaml"' <<<"$m")"
  same "loki retention" "$(yq .limits_config.retention_period <<<"$cfg")" 24h
  same "loki deletes" "$(yq .compactor.retention_enabled <<<"$cfg")" true
  # One container instead of a cluster and shorter waiting times.
  yq 'del(.memberlist) | .common.ring.kvstore.store = "inmemory" | .common.ring.instance_addr = "127.0.0.1"
      | .common.compactor_grpc_address = "127.0.0.1:9095" | .compactor.compaction_interval = "20s" | .compactor.retention_delete_delay = "5s"
      | .limits_config.reject_old_samples_max_age = "168h"' <<<"$cfg" > "$dir/loki.yaml"
  echo '{}' > "$dir/runtime-config.yaml"
  echo "--- the real 24 h: a line of 26 h ago goes, one of 22 h ago stays"
  loki_run 24h 1d 93600 79200
  echo "--- a few minutes"
  loki_run 5m 5m 0 ""
}

prometheus() {
  store=prometheus; local m img u first
  m="$(render monitoring)"
  img="$(yq -N 'select(.kind == "Prometheus") | .spec.image' <<<"$m" | grep -v '^null$' | head -1)"
  same "prometheus retention" "$(yq -N 'select(.kind == "Prometheus") | .spec.retention' <<<"$m" | grep -v '^null$' | head -1)" 1d
  printf 'global: {scrape_interval: 1s}\nscrape_configs: [{job_name: self, static_configs: [{targets: ["localhost:9090"]}]}]\n' > "$dir/prom.yaml"
  chmod 644 "$dir"/*
  local keep=3m; [[ -z "${KEEP_FOREVER-}" ]] || keep=10d
  # Blocks of 1 minute instead of 2 hours, so that there are blocks to delete within minutes.
  docker run -d --name ret-prometheus -p 127.0.0.1:0:9090 -v "$dir/prom.yaml:/p.yaml:ro" "$img" --config.file=/p.yaml \
    --storage.tsdb.path=/prometheus --storage.tsdb.retention.time="$keep" --storage.tsdb.min-block-duration=1m --storage.tsdb.max-block-duration=1m >/dev/null
  u="$(url prometheus 9090)"
  samples() { curl -s --get "$u/api/v1/query" --data-urlencode "query=count_over_time(up[30s])" --data-urlencode "time=$1" | jq -r '.data.result[0].value[1] // "0"'; }
  some() { [[ "$(samples "$1")" -gt 0 ]]; }
  first=$(( $(date +%s) + 40 ))
  eventually "the first samples are there before" 90 some "$first"
  eventually "the first samples are deleted" 720 not some "$first"
  # Newer ones, within the retention, are still there.
  same "samples of a minute ago are kept" "$(some "$(( $(date +%s) - 60 ))" && echo yes || echo no)" yes
  docker rm -f ret-prometheus >/dev/null
}

tempo() {
  store=tempo; local m img cfg u now
  m="$(render tempo)"
  img="$(yq -N 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].image' <<<"$m" | grep -v '^null$' | head -1)"
  cfg="$(yq -N 'select(.kind == "ConfigMap") | .data."tempo.yaml"' <<<"$m" | grep -v '^null$')"
  same "tempo retention" "$(yq .backend_scheduler.provider.compaction.compaction.block_retention <<<"$cfg")" 24h
  same "tempo worker's retention" "$(yq .backend_worker.compaction.block_retention <<<"$cfg")" 24h
  local keep=4m; [[ -z "${KEEP_FOREVER-}" ]] || keep=240h
  K="$keep" yq '.backend_scheduler.provider.compaction.compaction.block_retention = strenv(K) | .backend_worker.compaction.block_retention = strenv(K)
      | .backend_scheduler.provider.retention.interval = "10s" | .backend_scheduler.provider.compaction.compaction.compacted_block_retention = "10s"
      | .backend_worker.compaction.compacted_block_retention = "10s" | .live_store.complete_block_timeout = "30s"
      | .storage.trace.blocklist_poll = "5s" | del(.memberlist)' <<<"$cfg" > "$dir/tempo.yaml"
  printf 'overrides: {}\n' > "$dir/overrides.yaml"
  chmod 644 "$dir"/*
  docker run -d --name ret-tempo -p 127.0.0.1:0:3200 -p 127.0.0.1:0:4318 -v "$dir/tempo.yaml:/c.yaml:ro" -v "$dir/overrides.yaml:/conf/overrides.yaml:ro" \
    --tmpfs /var/tempo:mode=1777 "$img" -config.file=/c.yaml ${TEMPO_ARGS-} >/dev/null
  u="$(url tempo 3200)"
  eventually "Tempo is ready" 120 curl -sf -o /dev/null "$u/ready"
  [[ -z "${SHOW_CONFIG-}" ]] || curl -s "$u/status/config"
  send() { # trace id
    now="$(date +%s)"
    curl -sf -o /dev/null -H 'Content-Type: application/json' "$(url tempo 4318)/v1/traces" --data "{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":\"ci\"}}]},\"scopeSpans\":[{\"spans\":[{\"traceId\":\"$1\",\"spanId\":\"0123456789abcdef\",\"name\":\"ci\",\"kind\":2,\"startTimeUnixNano\":\"${now}000000000\",\"endTimeUnixNano\":\"${now}500000000\"}]}]}]}"
  }
  has() { [[ "$(curl -s -o /dev/null -w '%{http_code}' "$u/api/traces/$1")" == 200 ]]; }
  local old=11111111111111111111111111111111 new=22222222222222222222222222222222
  eventually "the first trace is accepted" 30 send "$old"
  eventually "the first trace is there before" 60 has "$old"
  eventually "the first trace is deleted" 1200 not has "$old"
  eventually "a new trace is accepted" 30 send "$new"
  eventually "a new trace is kept" 60 has "$new"
  docker rm -f ret-tempo >/dev/null
}

for s in "${@:-loki prometheus tempo}"; do for t in $s; do echo "=== $t"; "$t"; done; done
echo "retention OK"
