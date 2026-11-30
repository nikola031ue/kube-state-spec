#!/usr/bin/env bash
# Logs and traffic through the real entry point, Alloy and Loki (spec 006 Phase 4). CI only: it
# expects the kind cluster of the job "e2e" after bring-up.sh. Every "nothing found" has a control.
set -euo pipefail

ID=sabcdefgh2          # looks like a shop's id
OTHER=sabcdefgh3       # a second one: its requests must not be counted
HOST="$ID.shops.localhost"
SECRET="ci-secret-$RANDOM$RANDOM"
MARK="ci-mark-$RANDOM$RANDOM"

fail() { echo "ERROR: $*" >&2; kubectl -n monitoring logs ds/alloy --tail=30 >&2 || true; exit 1; }
kubectl -n monitoring rollout status sts/loki --timeout=240s
kubectl -n monitoring rollout status ds/alloy --timeout=180s
kubectl -n monitoring port-forward svc/loki 13100:3100 >/dev/null 2>&1 &
kubectl -n traefik port-forward svc/traefik 29443:443 29080:80 >/dev/null 2>&1 &
sleep 3
lq() { curl -s --fail-with-body --get http://127.0.0.1:13100/loki/api/v1/query --data-urlencode "query=$1"; }
val() { lq "$1" | jq -r '.data.result[0].value[1] // "none"'; }
# until QUERY equals VALUE
expect() {
  local got=""
  for _ in $(seq 45); do got="$(val "$2" || true)"; [ "$got" = "$3" ] && break; sleep 2; done
  echo "$1: $got (expected $3)"
  [ "$got" = "$3" ] || fail "$1"
}
lines() { lq "$1" >/dev/null; curl -s --fail-with-body --get http://127.0.0.1:13100/loki/api/v1/query_range \
  --data-urlencode "query=$1" --data-urlencode limit=1000 | jq -r '.data.result[].values[][1]'; }

# --- A known server behind the entry point, copied for two "shops". The status is in the path.
server() {
  kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata: {name: $1-conf, namespace: shops}
data:
  default.conf: |
    server {
      listen 8080;
      location / { default_type text/plain; return 200 "0123456789"; }
      location /s301 { return 301 /; }
      location /s304 { return 304; }
      location /s400 { return 400; }
      location /s404 { return 404; }
      location /s500 { return 500; }
    }
    server {
      listen 8082;
      default_type text/plain;
      location /metrics { return 200 'http_request_duration_seconds_count{code="200",method="GET",endpoint="/api/items"} 3\n'; }
    }
---
apiVersion: v1
kind: Pod
metadata: {name: $1-web, namespace: shops, labels: {app.kubernetes.io/name: shop, shophub.io/shop: $1, ci: $1}}
spec:
  containers:
    - name: web
      image: nginx:1.29.3-alpine
      ports: [{name: metrics, containerPort: 8082}]
      volumeMounts: [{name: conf, mountPath: /etc/nginx/conf.d}]
  volumes: [{name: conf, configMap: {name: $1-conf}}]
---
apiVersion: v1
kind: Service
metadata: {name: $1, namespace: shops}
spec: {selector: {ci: $1}, ports: [{port: 80, targetPort: 8080}]}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: $1, namespace: shops}
spec:
  ingressClassName: traefik
  rules: [{host: $1.shops.localhost, http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: $1, port: {number: 80}}}}]}}]
EOF
}
server "$ID"; server "$OTHER"
kubectl -n shops wait pod "$ID-web" "$OTHER-web" --for=condition=Ready --timeout=120s

req() { # times path [curl args]; the address in the log is the port-forward's
  local n="$1" path="$2"; shift 2
  for _ in $(seq "$n"); do
    curl -sk -o /dev/null --resolve "$HOST:29443:127.0.0.1" "$@" "https://$HOST:29443$path"
  done
}
# Until both routes are up. Told apart from the known set by its path.
for h in "$ID" "$OTHER"; do
  for _ in $(seq 60); do
    [ "$(curl -sk -o /dev/null -w '%{http_code}' --resolve "$h.shops.localhost:29443:127.0.0.1" "https://$h.shops.localhost:29443/warmup")" = 200 ] && break
    sleep 1
  done
done

A=(-A "browser-a"); B=(-A 'browser "b" \ quoted')
req 25 "/" "${A[@]}"; req 15 "/?token=$SECRET&x=1" "${B[@]}" -H "Cookie: session=$SECRET" -H "Authorization: Bearer $SECRET" -H "Referer: https://x/$SECRET"
req 6 "/s301" "${A[@]}"; req 4 "/s304" "${A[@]}"
req 4 "/s404/a" "${A[@]}"; req 2 "/s404/b?q=$SECRET" "${A[@]}"; req 1 '/s404/c%22%20d' "${B[@]}"
req 3 "/s400" "${A[@]}" -X POST --data "body=$SECRET"
req 2 "/s500" "${B[@]}"
# Not counted: the other shop, and plain HTTP (only a redirect).
curl -sk -o /dev/null --resolve "$OTHER.shops.localhost:29443:127.0.0.1" "https://$OTHER.shops.localhost:29443/s404/other"
for _ in 1 2 3 4 5; do
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $HOST" http://127.0.0.1:29080/s404/plain)"
  [[ "$code" == 301 || "$code" == 308 ]] || fail "plain HTTP gave $code"
done

# Whole lines only, as in the dashboards: a cut or damaged one can still hold the host.
WHOLE='|~ `^[{]("[A-Za-z_-]+":("([^"\\]|\\.)*"|[0-9]+),?)+[}]$`'
UNREADABLE="(sum(count_over_time({log=\"access\"} ${WHOLE/|~/!~} [1h])) or vector(0)) + (sum(count_over_time({log=\"access\"} $WHOLE | json | __error__!=\"\" [1h])) or vector(0))"
LOG="{log=\"access\"} $WHOLE |= \"$HOST\" | json host=\"RequestHost\", status=\"DownstreamStatus\", path=\"RequestPath\", client=\"ClientHost\", agent=\"[\\\"request_User-Agent\\\"]\", bytes=\"DownstreamContentSize\" | __error__=\"\" | host=\"$HOST\" | path!=\"/warmup\""
expect "all requests" "sum(count_over_time($LOG [1h]))" 62
expect "2xx and 3xx" "sum(count_over_time($LOG | status=~\"[23]..\" [1h]))" 50
expect "4xx and 5xx" "sum(count_over_time($LOG | status=~\"[45]..\" [1h]))" 12
expect "404 on a" "sum(count_over_time($LOG | status=\"404\" | path=\"/s404/a\" [1h]))" 4
expect "404 on b, its query not logged" "sum(count_over_time($LOG | status=\"404\" | path=\"/s404/b\" [1h]))" 2
expect "paths with a 404" "count(sum by (path) (count_over_time($LOG | status=\"404\" [1h])))" 3
expect "visitors" "count(sum by (client, agent) (count_over_time($LOG [1h])))" 2
expect "bytes of the 200s" "sum(sum_over_time($LOG | status=\"200\" | unwrap bytes | __error__=\"\" [1h]))" 400
expect "unreadable lines" "$UNREADABLE" 0
expect "the other shop's 404" "sum(count_over_time({log=\"access\"} |= \"/s404/other\" [1h]))" 1
[ "$(val 'sum(count_over_time({log="access"} |= "/s404/plain" [1h]))')" = none ] || fail "plain HTTP is counted"

# --- What an entry holds: exactly these fields, nothing of the request's secrets.
entry="$(lines "{log=\"access\"} |= \"$HOST\" |= \"/s404/b\"" | head -1)"
echo "an entry: $entry"
[ "$(jq -r 'keys_unsorted | sort | join(" ")' <<<"$entry")" = "ClientHost DownstreamContentSize DownstreamStatus Duration RequestHost RequestMethod RequestPath StartUTC level msg request_User-Agent time" ] \
  || fail "the entry has other fields: $(jq -c keys <<<"$entry")"
kubectl -n traefik logs deploy/traefik --tail=-1 > "$RUNNER_TEMP/traefik.log"
grep -q "/s404/a" "$RUNNER_TEMP/traefik.log" || fail "control: the log is empty"
if grep -qF "$SECRET" "$RUNNER_TEMP/traefik.log"; then fail "the entry point logs a query, header or body"; fi
if grep -qi "safenaming" "$RUNNER_TEMP/traefik.log"; then fail "Traefik still warns about SafeNaming"; fi
kubectl -n traefik get deploy traefik -o json | jq -e '[.spec.template.spec.containers[0].args[] | select(test("kubernetescrd.safenaming=true"; "i"))] | length == 1' >/dev/null || fail "safeNaming is off"

# --- A cut line is seen as unreadable and doesn't break the counts. (An access log line written to the
# log of a pod in Traefik's namespace, the way Traefik's own arrives.)
kubectl -n traefik run cut-line --image=busybox:1.36 --restart=Never -- echo "{\"RequestHost\":\"$HOST\",\"RequestPa"
expect "unreadable lines after a cut one" "$UNREADABLE" 1
expect "all requests still" "sum(count_over_time($LOG [1h]))" 62
kubectl -n traefik delete pod cut-line --wait=false

# --- Labels, also of both kinds of database, and logs that outlive their pod (SC-008).
kubectl apply -f - <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: sabcdefgh4-db, namespace: shops}
spec: {instances: 1, storage: {size: 1Gi}, bootstrap: {initdb: {database: app, owner: app}}}
---
apiVersion: redis.redis.opstreelabs.in/v1beta2
kind: Redis
metadata: {name: sabcdefgh5-redis, namespace: shops}
spec:
  kubernetesConfig: {image: "quay.io/opstree/redis:v7.2.16", imagePullPolicy: IfNotPresent}
  podSecurityContext: {runAsUser: 1000, fsGroup: 1000}
EOF
has() { # what selector
  for _ in $(seq 120); do
    if [ "$(lq "sum(count_over_time($2 [1h]))" | jq '.data.result | length')" -gt 0 ]; then echo "found: $1"; return; fi
    sleep 2
  done
  lq 'sum by (namespace, app, shop, container) (count_over_time({namespace=~".+"} [1h]))' | jq -c '.data.result[].metric' >&2
  kubectl -n shops get pods --show-labels >&2
  fail "no log of $1"
}
has "a PostgreSQL database by its shop" '{namespace="shops", app="postgresql", shop="sabcdefgh4"}'
has "a Redis database by its shop" '{namespace="shops", app="redis", shop="sabcdefgh5"}'
has "a shop's copy" "{namespace=\"shops\", app=\"shop\", shop=\"$ID\", container=\"web\"}"
has "the operator" '{namespace="shop-operator-system", app="shop-operator"}'
has "ShopHub" '{namespace="shophub", app="shophub"}'
has "ShopHub's database" '{namespace="shophub", app="postgresql"}'
has "the entry point's own log" '{namespace="traefik", app="traefik", log=""}'
# The last line is written while the pod is being deleted. (Pods are discovered every 5 s: one that is
# deleted before that is not collected.)
kubectl -n shops run "$ID-old" --labels="app.kubernetes.io/name=shop,shophub.io/shop=$ID" --image=busybox:1.36 \
  --restart=Never -- sh -c "trap 'echo $MARK-last; exit 0' TERM; echo $MARK-first; while :; do sleep 1; done"
expect "a copy's line" "sum(count_over_time({shop=\"$ID\"} |= \"$MARK-first\" | pod=\"$ID-old\" [1h]))" 1
kubectl -n shops delete pod "$ID-old" --timeout=60s
expect "the deleted copy's last line" "sum(count_over_time({shop=\"$ID\"} |= \"$MARK-last\" | pod=\"$ID-old\" [1h]))" 1
expect "its first line, after the delete" "sum(count_over_time({shop=\"$ID\"} |= \"$MARK-first\" | pod=\"$ID-old\" [1h]))" 1
# A restarted collector neither repeats nor loses a line. Loki would hide a repeated one, so what it
# sends again is measured: far less than before the restart.
sent() {
  kubectl get --raw "/api/v1/namespaces/monitoring/services/alloy:12345/proxy/metrics" \
    | awk '/^loki_write_sent_entries_total/ {s += $2} END {printf "%d", s}'
}
before="$(sent)"
kubectl -n monitoring rollout restart ds/alloy
kubectl -n monitoring rollout status ds/alloy --timeout=180s
req 1 "/after-restart" "${A[@]}"
expect "a request after the collector's restart" "sum(count_over_time($LOG | path=\"/after-restart\" [1h]))" 1
expect "all requests after the collector's restart" "sum(count_over_time($LOG [1h]))" 63
after="$(sent)"
echo "entries sent: $before before the restart, $after since"
(( before > 300 && after > 0 && after * 3 < before )) || fail "the collector read everything again"
[ "$(val 'sum(count_over_time({namespace="monitoring", app=~"loki|alloy"} [1h]))')" = none ] || fail "Loki or Alloy feeds itself"
for l in filename stream pod; do
  if curl -s http://127.0.0.1:13100/loki/api/v1/labels | jq -e --arg l "$l" '.data | index($l)' >/dev/null; then fail "label $l"; fi
done
curl -s http://127.0.0.1:13100/loki/api/v1/labels | jq -e '.data | index("shop")' >/dev/null || fail "control: no labels"

# --- Rights: the collector lists pods and nothing more; Loki has none.
sa=system:serviceaccount:monitoring:alloy
[ "$(kubectl auth can-i list pods -A --as "$sa")" = yes ]
for r in secrets configmaps nodes; do [ "$(kubectl auth can-i get "$r" -A --as "$sa" 2>/dev/null)" = no ] || fail "alloy can get $r"; done
[ "$(kubectl auth can-i get pods --subresource=log -A --as "$sa")" = no ] || fail "alloy can read logs through the API"
for s in "$sa" system:serviceaccount:monitoring:loki; do [ "$(kubectl auth can-i list secrets -A --as "$s")" = no ] || fail "$s lists secrets"; done

# --- Traefik's metrics: Prometheus only. The public port is the control.
ip="$(kubectl -n traefik get pod -l app.kubernetes.io/name=traefik -o jsonpath='{.items[0].status.podIP}')"
kubectl -n default run probe-traefik --image=busybox:1.36 --restart=Never -- sh -c \
  "nc -z -w 4 $ip 8443 && echo public open; nc -z -w 4 $ip 9100 && echo metrics open || echo metrics refused; nc -z -w 4 $ip 8080 && echo dashboard open || echo dashboard refused"
kubectl -n default wait pod/probe-traefik --for=jsonpath='{.status.phase}'=Succeeded --timeout=60s
out="$(kubectl -n default logs probe-traefik)"; echo "$out"
[ "$out" = $'public open\nmetrics refused\ndashboard refused' ] || fail "Traefik's ports: $out"
kubectl -n default delete pod probe-traefik --wait=false
kubectl -n monitoring port-forward svc/kps-prometheus 39090:9090 >/dev/null 2>&1 &
sleep 2
pq() { curl -s --get http://127.0.0.1:39090/api/v1/query --data-urlencode "query=$1" | jq -r '.data.result | length'; }
for q in 'up{job="traefik"} == 1' 'up{job="loki"} == 1' 'up{job="alloy"} == 1' 'traefik_entrypoint_requests_total' 'loki_write_dropped_entries_total'; do
  for i in $(seq 60); do [ "$(pq "$q")" -gt 0 ] && break; [ "$i" -lt 60 ] || fail "no data: $q"; sleep 2; done
done
# The app's route is the label "route" (charts shophub 0.5.0, shop-operator 0.6.2).
curl -sk -o /dev/null --resolve shophub.localhost:29443:127.0.0.1 https://shophub.localhost:29443/api/session
for q in "http_request_duration_seconds_count{shop=\"$ID\", route=\"/api/items\"} == 3" 'http_request_duration_seconds_count{namespace="shophub", route!=""}'; do
  for i in $(seq 60); do [ "$(pq "$q")" -gt 0 ] && break; [ "$i" -lt 60 ] || fail "no data: $q"; sleep 2; done
  echo "route: $q"
done
[ "$(pq 'http_request_duration_seconds_count{exported_endpoint!=""}')" -eq 0 ] || fail "the label exported_endpoint is still there"
[ "$(pq 'traefik_service_requests_total')" -eq 0 ] || fail "a metric carries Traefik's names"
[ "$(pq 'sum(loki_write_dropped_entries_total) == 0')" -gt 0 ] || fail "log lines were dropped"
kubectl -n shops delete pod "$ID-web" "$OTHER-web" --wait=false
kubectl -n shops delete ingress,service "$ID" "$OTHER"
kubectl -n shops delete configmap "$ID-conf" "$OTHER-conf"
kubectl -n shops delete clusters.postgresql.cnpg.io sabcdefgh4-db --wait=false
kubectl -n shops delete redis.redis.redis.opstreelabs.in sabcdefgh5-redis --wait=false
echo "logs OK"
