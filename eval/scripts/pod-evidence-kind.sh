#!/usr/bin/env bash
# Online acceptance test on the disposable cluster created by CI.
set -euo pipefail
test "$(kubectl config current-context)" = kind-moonmedic-rollout
out=${1:?pass an evidence directory}
mkdir -p "$out"
ns=moonmedic-evidence-rbac
kubectl create namespace "$ns"
k=(kubectl -n "$ns")
image=$(docker exec moonmedic-rollout-control-plane crictl images -o json |
  jq -er '[.images[].repoTags[]? | select(test("/pause:[0-9]"))][0]')
"${k[@]}" create deployment healthy --image="$image" --replicas=2
"${k[@]}" rollout status deployment/healthy --timeout=180s

capture_healthy() {
  local label=$1
  "${k[@]}" get deployment healthy -o json >"$out/$label-deployment.json"
  "${k[@]}" get replicasets -l app=healthy -o json >"$out/$label-replicasets.json"
  "${k[@]}" get pods -l app=healthy -o json >"$out/$label-pods.json"
  jq -e '.status.readyReplicas == 2 and .status.availableReplicas == 2' "$out/$label-deployment.json" >/dev/null
  jq -e --slurpfile dep "$out/$label-deployment.json" '
    (.items | length) == 1 and .items[0].status.readyReplicas == 2 and
    any(.items[0].metadata.ownerReferences[]; .uid == $dep[0].metadata.uid and .controller)
  ' "$out/$label-replicasets.json" >/dev/null
  jq -e --slurpfile rs "$out/$label-replicasets.json" '
    (.items | length) == 2 and all(.items[];
      any(.metadata.ownerReferences[]; .uid == $rs[0].items[0].metadata.uid and .controller) and
      any(.status.conditions[]; .type == "Ready" and .status == "True"))
  ' "$out/$label-pods.json" >/dev/null
}
capture_healthy before

for denied in replicasets pods; do
  seen=pods
  [[ $denied == pods ]] && seen=replicasets
  "${k[@]}" create serviceaccount "without-$denied"
  "${k[@]}" create role "without-$denied" --verb=get --resource=deployments.apps
  # Separate roles preserve a Deployment GET while only allowing the selected LISTs.
  "${k[@]}" create role "list-without-$denied" --verb=list --resource="$seen,events,resourcequotas,limitranges"
  for prefix in "" list-; do
    "${k[@]}" create rolebinding "${prefix}without-$denied" \
      --role="${prefix}without-$denied" --serviceaccount="$ns:without-$denied"
  done
done

proxy=
stop_proxy() {
  if [[ -n $proxy ]]; then
    kill "$proxy" 2>/dev/null || true
    wait "$proxy" 2>/dev/null || true
    proxy=
  fi
}
trap stop_proxy EXIT
start_proxy() {
  local port=$1 ready_path=$2
  shift 2
  kubectl "$@" proxy --address=127.0.0.1 --port="$port" >"$out/proxy-$port.log" 2>&1 &
  proxy=$!
  export MOONMEDIC_SERVER="http://127.0.0.1:$port"
  for _ in {1..30}; do
    if curl -fsS "$MOONMEDIC_SERVER$ready_path" >/dev/null 2>&1; then
      return 0
    fi
    kill -0 "$proxy"
    sleep 1
  done
  return 1
}
unset MOONMEDIC_TOKEN MOONMEDIC_CA_FILE MOONMEDIC_LLM_BASE_URL MOONMEDIC_LLM_MODEL
cli=(moon run cmd/main --)
if [[ -n ${MOONMEDIC_BIN:-} ]]; then
  test -x "$MOONMEDIC_BIN"
  cli=("$MOONMEDIC_BIN")
fi
diagnose() {
  "${cli[@]}" --deployment "$ns" "$1" --json
}
assert_healthy() {
  jq -e '(.findings | length) == 0 and .target_kind == "Deployment" and .phase == "Deployment"' "$1" >/dev/null
}

deployment_path="/apis/apps/v1/namespaces/$ns/deployments/healthy"
start_proxy 8011 "$deployment_path"
diagnose healthy >"$out/before-diagnosis.json"
assert_healthy "$out/before-diagnosis.json"
stop_proxy

port=8012
for denied in replicasets pods; do
  identity="system:serviceaccount:$ns:without-$denied"
  denied_path="/apis/apps/v1/namespaces/$ns/replicasets"
  allowed_path="/api/v1/namespaces/$ns/pods"
  if [[ $denied == pods ]]; then
    allowed_path=$denied_path
    denied_path="/api/v1/namespaces/$ns/pods"
  fi
  start_proxy "$port" "$deployment_path" --as="$identity"
  code=$(curl -sS -o "$out/without-$denied-denied.json" -w '%{http_code}' "$MOONMEDIC_SERVER$denied_path")
  test "$code" = 403
  curl -fsS "$MOONMEDIC_SERVER$allowed_path" >"$out/without-$denied-allowed.json"
  jq -e '(.items | length) > 0' "$out/without-$denied-allowed.json" >/dev/null
  diagnose healthy >"$out/without-$denied-diagnosis.json"
  jq -e --arg denied "$denied" '
    all(.findings[]; .rule_id != "workload_no_pods" and .layer != "projection") and
    any(.findings[]; .rule_id == "insufficient_evidence" and
      any(.evidence_refs[]; .field_path == ("data_status." + $denied) and (.observed_value | contains("HTTP 403"))) and
      any(.evidence_refs[]; .field_path == "status.readyReplicas" and .observed_value == "2"))
  ' "$out/without-$denied-diagnosis.json" >/dev/null
  "${cli[@]}" --deployment "$ns" healthy >"$out/without-$denied-report.md"
  grep -Fq '归属 Pod 总数无法确定' "$out/without-$denied-report.md"
  ! grep -Fq '[workload_no_pods]' "$out/without-$denied-report.md" || exit 1
  stop_proxy
  port=$((port + 1))
done

"${k[@]}" create serviceaccount without-deployment
"${k[@]}" create role without-deployment --verb=list --resource=pods,replicasets.apps
"${k[@]}" create rolebinding without-deployment \
  --role=without-deployment --serviceaccount="$ns:without-deployment"
pods_path="/api/v1/namespaces/$ns/pods?labelSelector=app%3Dhealthy"
start_proxy "$port" "$pods_path" --as="system:serviceaccount:$ns:without-deployment"
code=$(curl -sS -o "$out/without-deployment-denied.json" -w '%{http_code}' "$MOONMEDIC_SERVER$deployment_path")
test "$code" = 403
curl -fsS "$MOONMEDIC_SERVER$pods_path" >"$out/without-deployment-allowed.json"
jq -e '(.items | length) == 2 and all(.items[];
  any(.status.conditions[]; .type == "Ready" and .status == "True"))' \
  "$out/without-deployment-allowed.json" >/dev/null
code=0
diagnose healthy >"$out/without-deployment-diagnosis.json" || code=$?
printf '%s\n' "$code" >"$out/without-deployment-exit-code.txt"
test "$code" = 1
jq -e '
  .target_kind == "Deployment" and .phase == "Unknown" and
  (.findings | map(.rule_id)) == ["insufficient_evidence"] and
  any(.findings[0].evidence_refs[];
    .resource_kind == "Deployment" and .object_name == "healthy" and
    .field_path == "GET" and (.observed_value | contains("HTTP 403")))
' "$out/without-deployment-diagnosis.json" >/dev/null
stop_proxy

start_proxy 8011 "$deployment_path"
capture_healthy after
diagnose healthy >"$out/after-diagnosis.json"
assert_healthy "$out/after-diagnosis.json"
jq -er '.metadata.uid' "$out/before-deployment.json" >"$out/deployment-uid.txt"
test "$(jq -er '.metadata.uid' "$out/after-deployment.json")" = "$(cat "$out/deployment-uid.txt")"

"${k[@]}" create quota slots --hard=pods=2
"${k[@]}" wait --for=jsonpath='{.status.used.pods}'=2 quota/slots --timeout=90s
"${k[@]}" create deployment zero --image="$image" --replicas=1
for _ in {1..40}; do
  "${k[@]}" get replicasets -l app=zero -o json >"$out/zero-replicasets.json"
  if jq -e 'any(.items[].status.conditions[]?;
    .reason == "FailedCreate" and (.message | contains("exceeded quota"))
  )' "$out/zero-replicasets.json" >/dev/null; then
    break
  fi
  sleep 2
done
"${k[@]}" get deployment zero -o json >"$out/zero-deployment.json"
"${k[@]}" get pods -l app=zero -o json >"$out/zero-pods.json"
"${k[@]}" get quota slots -o json >"$out/zero-quota.json"
jq -e '(.items | length) == 0' "$out/zero-pods.json" >/dev/null
diagnose zero >"$out/zero-diagnosis.json"
jq -e '
  all(.findings[]; .rule_id != "insufficient_evidence") and
  any(.findings[]; .rule_id == "workload_no_pods") and
  any(.findings[]; .rule_id == "quota_exceeded")
' "$out/zero-diagnosis.json" >/dev/null
