#!/usr/bin/env bash
# Traces (spec 006 FR-021, FR-023, FR-024, Phase 5). CI only: it expects the kind cluster of the job
# "e2e" after bring-up.sh. Every "nothing found" and "refused" has a control.
set -euo pipefail
fail() { echo "ERROR: $*" >&2; kubectl -n monitoring logs sts/tempo --tail=40 >&2 || true; exit 1; }
same() { echo "$1: $2 (expected $3)"; [[ "$2" == "$3" ]] || fail "$1"; }
kubectl -n monitoring rollout status sts/tempo --timeout=240s
forward() {
  [[ -z "${pf-}" ]] || kill "$pf" 2>/dev/null || true
  kubectl -n monitoring port-forward svc/tempo 23200:3200 24318:4318 >/dev/null 2>&1 & pf=$!
  for _ in $(seq 60); do curl -sf -o /dev/null http://127.0.0.1:23200/ready && return; sleep 1; done
  fail "Tempo is not ready"
}
forward

span() { # trace service shop status(0 ok, 2 error) ms -> OTLP JSON
  local t; t="$(date +%s)"
  jq -nc --arg t "$1" --arg s "$2" --arg shop "$3" --argjson st "$4" --arg a "${t}000000000" --arg b "$(( t * 1000 + $5 ))000000" \
    '{resourceSpans: [{resource: {attributes: [{key: "service.name", value: {stringValue: $s}}, {key: "shop", value: {stringValue: $shop}}]},
      scopeSpans: [{spans: [{traceId: $t, spanId: "0123456789abcdef", name: "ci", kind: 2, startTimeUnixNano: $a, endTimeUnixNano: $b, status: {code: $st}}]}]}]}'
}
send() { curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:24318/v1/traces; }
found() { curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:23200/api/traces/$1"; }
search() { # TraceQL -> trace ids
  curl -s --get http://127.0.0.1:23200/api/search --data-urlencode "q=$1" --data-urlencode limit=100 \
    --data-urlencode "start=$(( $(date +%s) - 3600 ))" --data-urlencode "end=$(( $(date +%s) + 60 ))" | jq -r '[.traces[]?.traceID] | sort | join(" ")'
}
until_search() { # what query expected ids
  local got=""
  for _ in $(seq 45); do got="$(search "$2" || true)"; [[ "$got" == "$3" ]] && break; sleep 2; done
  same "$1" "$got" "$3"
}

# --- Searchable by service, shop, duration and failure (FR-024).
A=a1111111111111111111111111111111; B=b2222222222222222222222222222222; C=c3333333333333333333333333333333
same "a trace is accepted" "$(span $A shop sabcdefgh2 0 20 | send)" 200
same "a slow one is accepted" "$(span $B shop sabcdefgh3 0 900 | send)" 200
same "a failed one is accepted" "$(span $C ci-hub sabcdefgh2 2 20 | send)" 200
until_search "by service" '{resource.service.name="ci-hub"}' "$C"
until_search "by shop" '{resource.shop="sabcdefgh2"}' "$A $C"
until_search "by duration" '{resource.service.name="shop" && duration>500ms}' "$B"
until_search "by failure" '{resource.shop="sabcdefgh2" && status=error}' "$C"
same "by id" "$(found $A)" 200
same "another id" "$(found ffffffffffffffffffffffffffffffff)" 404

# --- Who may send and who may read: shop and ShopHub pods may send, nobody else; only this namespace reads.
probe() { # namespace labels port[/path] [host] -> code, "refused" (no connection) or "open" (not HTTP)
  local pod="probe-$RANDOM$RANDOM" out
  kubectl -n "$1" run "$pod" --labels="$2" --image=curlimages/curl:8.16.0 --restart=Never -- \
    sh -c "curl -s -o /dev/null -m 6 -w '%{http_code}' -H 'Content-Type: application/json' -d '{\"resourceSpans\":[]}' http://${4-tempo}.monitoring.svc.cluster.local:$3; echo \" \$?\"" >/dev/null
  kubectl -n "$1" wait "pod/$pod" --for=jsonpath='{.status.phase}'=Succeeded --timeout=90s >/dev/null
  out="$(kubectl -n "$1" logs "$pod")"; kubectl -n "$1" delete pod "$pod" --wait=false >/dev/null
  case "$out" in "000 7" | "000 28") echo refused;; 000*) echo open;; *) echo "${out%% *}";; esac
}
same "a shop sends" "$(probe shops app.kubernetes.io/name=shop 4318/v1/traces)" 200
same "ShopHub sends" "$(probe shophub app.kubernetes.io/name=shophub,ci=probe 4318/v1/traces)" 200
same "another pod in shops sends" "$(probe shops ci=probe 4318/v1/traces)" refused
same "another pod in shophub sends" "$(probe shophub ci=probe 4318/v1/traces)" refused
same "a pod elsewhere sends" "$(probe default app.kubernetes.io/name=shop 4318/v1/traces)" refused
same "a shop reads" "$(probe shops app.kubernetes.io/name=shop 3200/ready)" refused
same "a shop reaches Prometheus" "$(probe shops app.kubernetes.io/name=shop 9090/api/v1/query?query=1 kps-prometheus)" refused
same "this namespace reaches Prometheus (control)" "$(probe monitoring ci=probe 9090/api/v1/query?query=1 kps-prometheus)" 200
same "this namespace reads (control)" "$(probe monitoring ci=probe 3200/ready)" 200
for p in 4317 14268 9411; do same "port $p is closed, also here" "$(probe monitoring ci=probe $p/)" refused; done

# --- Prometheus measures it (the alert TargetDown needs that).
kubectl -n monitoring port-forward svc/kps-prometheus 29090:9090 >/dev/null 2>&1 &
sleep 2
for q in 'up{job="tempo"} == 1' 'process_resident_memory_bytes{job="tempo"}'; do
  for i in $(seq 60); do
    n="$(curl -s --get http://127.0.0.1:29090/api/v1/query --data-urlencode "query=$q" | jq '.data.result | length')"
    [[ "$n" == 1 ]] && break
    [[ "$i" -lt 60 ]] || fail "$q: $n results"
    sleep 2
  done
done
echo "Prometheus measures Tempo"

# --- Grafana: the data source, and the link from a log entry.
kubectl -n monitoring port-forward svc/monitoring-grafana 23000:80 >/dev/null 2>&1 &
sleep 3
kubectl -n monitoring get secret monitoring-grafana -o jsonpath='{.data.admin-password}' | base64 -d > "$RUNNER_TEMP/gpw"
g() { curl -s -u "admin:$(cat "$RUNNER_TEMP/gpw")" "$@"; }
same "Grafana reaches Tempo" "$(g -o /dev/null -w '%{http_code}' http://127.0.0.1:23000/api/datasources/proxy/uid/tempo/api/traces/$A)" 200
link="$(g http://127.0.0.1:23000/api/datasources/uid/loki | jq -c '.jsonData.derivedFields')"
echo "link: $link"
jq -e 'length == 1 and .[0].datasourceUid == "tempo" and .[0].url == "${__value.raw}"' <<<"$link" >/dev/null || fail "the link from a log entry"
re="$(jq -r '.[0].matcherRegex' <<<"$link")"
same "the link takes the trace id of an entry" "$(sed -nE "s/.*$re.*/\1/p" <<<"info: Shop.Api.X[7] hello trace=$A")" "$A"
back="$(g http://127.0.0.1:23000/api/datasources/uid/tempo | jq -c '.jsonData.tracesToLogsV2')"
jq -e '.datasourceUid == "loki" and .customQuery and (.query | contains("${__trace.traceId}"))' <<<"$back" >/dev/null || fail "the way back: $back"
rm "$RUNNER_TEMP/gpw"

# --- ShopHub, if it already sends (0.5.0): a request is a trace with its database call, and health isn't.
if kubectl -n shophub get deploy shophub -o json | jq -e '[.spec.template.spec.containers[0].env[] | select(.name == "OTEL_EXPORTER_OTLP_ENDPOINT")] | length == 1' >/dev/null; then
  kubectl -n traefik port-forward svc/traefik 25443:443 >/dev/null 2>&1 &
  sleep 3
  ask() { curl -sk -o /dev/null -w '%{http_code}' --resolve shophub.localhost:25443:127.0.0.1 "$@"; }
  jar="$RUNNER_TEMP/jar"
  same "session" "$(ask -c "$jar" https://shophub.localhost:25443/api/session)" 200
  for q in '{resource.service.name="shophub" && span.http.route="/api/session"}' '{resource.service.name="shophub" && kind=client && span.db.system.name="postgresql"}'; do
    for i in $(seq 45); do
      if [[ "$q" == *db.system* ]]; then
        x="$(awk '$6 == "XSRF-TOKEN" {print $7}' "$jar")"
        ask -b "$jar" -H "X-XSRF-TOKEN: $x" -H 'Content-Type: application/json' -d '{"email":"nobody@example.test","password":"not-a-password-1"}' https://shophub.localhost:25443/api/signin >/dev/null
      fi
      [[ -n "$(search "$q")" ]] && break
      [[ "$i" -lt 45 ]] || fail "no trace: $q"
      sleep 2
    done
    echo "found: $q"
  done
  same "health checks are not traced" "$(search '{resource.service.name="shophub" && span.http.route="/healthz"}')" ""
  # A log entry of a request holds the id of its trace.
  id="$(kubectl -n shophub logs deploy/shophub --all-pods=true --tail=-1 2>/dev/null | grep -oE 'trace=[0-9a-f]{32}' | head -1 | cut -d= -f2)"
  [[ -n "$id" ]] || fail "no log entry with a trace id"
  for i in $(seq 30); do [[ "$(found "$id")" == 200 ]] && break; [[ "$i" -lt 30 ]] || fail "the trace of a log entry is not found"; sleep 2; done
  echo "a log entry's trace is found"
elif [[ "$(yq .image.tag clusters/local/shophub/values.yaml)" != 0.[0-4].* ]]; then
  fail "ShopHub 0.5.0 or newer runs without tracing"
fi

# --- A restarted Tempo keeps its traces.
kubectl -n monitoring delete pod tempo-0
kubectl -n monitoring rollout status sts/tempo --timeout=240s
forward
for i in $(seq 45); do [[ "$(found $A)" == 200 ]] && break; [[ "$i" -lt 45 ]] || fail "a restart loses traces"; sleep 2; done
echo "traces survive a restart"

# --- A flood is cut off (FR-021): 1 MB/s, burst 2 MB. 20 MB as fast as possible.
printf 'x%.0s' $(seq 190000) > "$RUNNER_TEMP/pad"     # too long for an argument
span d4444444444444444444444444444444 ci-flood none 0 1 | jq -c --rawfile p "$RUNNER_TEMP/pad" '.resourceSpans[0].scopeSpans[0].spans[0].name = $p' > "$RUNNER_TEMP/flood.json"
ok=0; rejected=0; other=""
started=$SECONDS
for _ in $(seq 100); do
  c="$(send < "$RUNNER_TEMP/flood.json")"
  case "$c" in 200) ok=$((ok + 1));; 429|503) rejected=$((rejected + 1));; *) other="$other $c";; esac
done
took=$((SECONDS - started))
echo "flood of 100 x 190 kB in $took s: $ok accepted, $rejected rejected${other:+, other:$other}"
[[ -z "$other" ]] || fail "unexpected answers"
# At most the burst and 1 MB/s for the time it took.
(( ok * 190000 <= 2000000 + (took + 2) * 1000000 )) || fail "more was accepted than the limit allows"
(( rejected >= 40 )) || fail "the flood was not cut off"
curl -s http://127.0.0.1:23200/metrics | grep '^tempo_discarded_spans_total' | grep -q rate_limited || fail "no span counted as rate limited"
# Afterwards it accepts again.
for i in $(seq 30); do
  [[ "$(span e5555555555555555555555555555555 shop sabcdefgh2 0 20 | send)" == 200 ]] && break
  [[ "$i" -lt 30 ]] || fail "nothing is accepted after the flood"
  sleep 1
done
for i in $(seq 45); do [[ "$(found e5555555555555555555555555555555)" == 200 ]] && break; [[ "$i" -lt 45 ]] || fail "a trace after the flood is not found"; sleep 2; done
echo "traces OK"
