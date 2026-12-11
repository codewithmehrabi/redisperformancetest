#!/usr/bin/env bash
# Measures how long writes fail when the Redis master dies, i.e. what your apps actually feel.
# Run against the caching-bench copy (see redis-memtier-job.yaml). Compare: 60000ms (old) vs 10000ms (new)
# down-after-milliseconds. Repeat 3x per setting: delete pod, then drain a node.
set -euo pipefail
NS=${NS:-caching-bench}
IMG=$(kubectl -n "$NS" get sts redis-node -o jsonpath='{.spec.template.spec.containers[?(@.name=="redis")].image}')

kubectl -n "$NS" delete pod failover-probe --ignore-not-found
kubectl -n "$NS" run failover-probe --image="$IMG" --restart=Never --command -- bash -c '
while true; do
  M=$(timeout 1 redis-cli -h redis -p 26379 sentinel get-master-addr-by-name npsmaster 2>/dev/null | head -1)
  out=$(timeout 1 redis-cli -h "${M:-none}" -p 6379 incr failover:counter 2>&1) || true
  if [[ "$out" =~ ^[0-9]+$ ]]; then echo "$(date +%s.%N) ok  $M"; else echo "$(date +%s.%N) ERR ${M:-none} $(echo $out)"; fi
  sleep 0.1
done'
kubectl -n "$NS" wait --for=condition=Ready pod/failover-probe --timeout=60s
sleep 10

MASTER=$(kubectl -n "$NS" exec redis-node-0 -c sentinel -- redis-cli -p 26379 sentinel get-master-addr-by-name npsmaster | head -1)
POD=${MASTER%%.*}
echo "killing master pod $POD at $(date +%s)"
kubectl -n "$NS" delete pod "$POD" --wait=false
sleep 120

kubectl -n "$NS" logs failover-probe > failover-probe.log
echo "== write outage windows (seconds):"
awk '$2=="ERR" && !inerr {start=$1; inerr=1}
     $2=="ok"  &&  inerr {printf "outage %.1fs (from %s)\n", $1-start, start; inerr=0}
     END {if (inerr) print "STILL FAILING at end of test"}' failover-probe.log
echo "== new master: $(kubectl -n "$NS" exec redis-node-0 -c sentinel -- redis-cli -p 26379 sentinel get-master-addr-by-name npsmaster | head -1)"
kubectl -n "$NS" delete pod failover-probe --wait=false
