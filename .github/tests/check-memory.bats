#!/usr/bin/env bats
# check-memory.sh on small manifest streams.

CHECK="$BATS_TEST_DIRNAME/../scripts/check-memory.sh"

deploy() { # name replicas limit-line [args]
  cat <<EOF
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1}
spec:
  replicas: $2
  template:
    spec:
      containers:
        - name: c
          args: [${4-}]
          resources: {$3}
EOF
}

object() { # kind replicas limit-line
  printf -- '---\napiVersion: monitoring.coreos.com/v1\nkind: %s\nmetadata: {name: x}\nspec: {replicas: %s, resources: {%s}}\n' "$1" "$2" "$3"
}

RELOADER='"--config-reloader-memory-limit=32Mi"'

@test "sums limits times replicas" {
  run bash -c "$(declare -f deploy); deploy a 2 'limits: {memory: 100Mi}' | bash '$CHECK' --stdin"
  [ "$status" -eq 0 ]
  [[ "$output" == *"sum: 200 MiB"* ]]
}

@test "Gi counts as 1024 Mi" {
  run bash -c "$(declare -f deploy); deploy a 1 'limits: {memory: 2Gi}' | bash '$CHECK' --stdin"
  [[ "$output" == *"sum: 2048 MiB"* ]]
}

@test "exactly the budget passes, one more fails" {
  run bash -c "$(declare -f deploy); deploy a 1 'limits: {memory: 2384Mi}' | bash '$CHECK' --stdin"
  [ "$status" -eq 0 ]
  run bash -c "$(declare -f deploy); deploy a 1 'limits: {memory: 2385Mi}' | bash '$CHECK' --stdin"
  [ "$status" -ne 0 ]
  [[ "$output" == *"over the memory budget"* ]]
}

@test "a container without a limit fails" {
  run bash -c "$(declare -f deploy); deploy a 1 'requests: {memory: 10Mi}' | bash '$CHECK' --stdin"
  [ "$status" -ne 0 ]
  [[ "$output" == *"NO LIMIT"* ]]
}

@test "a limit in an unknown unit fails" {
  run bash -c "$(declare -f deploy); deploy a 1 'limits: {memory: 100M}' | bash '$CHECK' --stdin"
  [ "$status" -ne 0 ]
}

@test "a DaemonSet counts" {
  run bash -c "$(declare -f deploy); deploy a 1 'limits: {memory: 48Mi}' | sed 's/Deployment/DaemonSet/' | bash '$CHECK' --stdin"
  [[ "$output" == *"sum: 48 MiB"* ]]
}

@test "Prometheus and Alertmanager count with a reloader each" {
  run bash -c "$(declare -f deploy object); { deploy op 1 'limits: {memory: 64Mi}' '$RELOADER'; object Prometheus 1 'limits: {memory: 512Mi}'; object Alertmanager 1 'limits: {memory: 64Mi}'; } | bash '$CHECK' --stdin"
  [ "$status" -eq 0 ]
  [[ "$output" == *"sum: 704 MiB"* ]]
}

@test "two Prometheus copies count twice, reloader included" {
  run bash -c "$(declare -f deploy object); { deploy op 1 'limits: {memory: 64Mi}' '$RELOADER'; object Prometheus 2 'limits: {memory: 100Mi}'; } | bash '$CHECK' --stdin"
  [[ "$output" == *"sum: 328 MiB"* ]]
}

@test "a Prometheus without a limit, or an unknown reloader limit, fails" {
  run bash -c "$(declare -f deploy object); { deploy op 1 'limits: {memory: 64Mi}' '$RELOADER'; object Prometheus 1 ''; } | bash '$CHECK' --stdin"
  [ "$status" -ne 0 ]
  run bash -c "$(declare -f deploy object); { deploy op 1 'limits: {memory: 64Mi}'; object Prometheus 1 'limits: {memory: 100Mi}'; } | bash '$CHECK' --stdin"
  [ "$status" -ne 0 ]
}

@test "an empty stream fails" {
  run bash -c "echo '' | bash '$CHECK' --stdin"
  [ "$status" -ne 0 ]
}
