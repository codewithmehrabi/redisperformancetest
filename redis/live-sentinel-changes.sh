#!/usr/bin/env bash
# Applies the Redis/Sentinel tuning LIVE (no restart) and safely scales 5 -> 3 nodes.
# Run from a machine with kubectl access. Review each step; it stops on the first error.
set -euo pipefail
NS=caching
MASTER_SET=npsmaster
REPLICAS_AFTER=3

sentinel() { kubectl -n "$NS" exec redis-node-0 -c sentinel -- redis-cli -p 26379 "$@"; }
redis_on() { local pod=$1; shift; kubectl -n "$NS" exec "$pod" -c redis -- redis-cli -p 6379 "$@"; }

echo "== current master"
MASTER=$(sentinel sentinel get-master-addr-by-name "$MASTER_SET" | head -1)
echo "$MASTER"

echo "== 1. live redis settings on every node (persisted by the helm values on next restart)"
for pod in $(kubectl -n "$NS" get pods -l app.kubernetes.io/name=redis,app.kubernetes.io/component=node -o name | cut -d/ -f2); do
  echo "-- $pod"
  redis_on "$pod" config set maxmemory 4800mb
  redis_on "$pod" config set maxmemory-policy noeviction
  redis_on "$pod" config set repl-backlog-size 256mb
  redis_on "$pod" config set min-replicas-to-write 1
  redis_on "$pod" config set min-replicas-max-lag 10
  redis_on "$pod" config set client-output-buffer-limit "replica 1073741824 536870912 120"
  redis_on "$pod" config set latency-monitor-threshold 50
done

echo "== 2. live sentinel settings on every sentinel"
for pod in $(kubectl -n "$NS" get pods -l app.kubernetes.io/name=redis,app.kubernetes.io/component=node -o name | cut -d/ -f2); do
  kubectl -n "$NS" exec "$pod" -c sentinel -- redis-cli -p 26379 sentinel set "$MASTER_SET" down-after-milliseconds 10000
  kubectl -n "$NS" exec "$pod" -c sentinel -- redis-cli -p 26379 sentinel set "$MASTER_SET" failover-timeout 60000
done

echo "== 3. scale-down safety: the master must be one of redis-node-0..$((REPLICAS_AFTER-1))"
case "$MASTER" in
  redis-node-[0-$((REPLICAS_AFTER-1))].*) echo "master is safe: $MASTER" ;;
  *) echo "master $MASTER would be removed by scale-down. Fail over first:"
     echo "   kubectl -n $NS exec redis-node-0 -c sentinel -- redis-cli -p 26379 sentinel failover $MASTER_SET"
     echo "and re-run until the master is a low ordinal."; exit 1 ;;
esac

cat <<EOF
== 4. now run the helm upgrade (values-tuned.yaml sets replicaCount: $REPLICAS_AFTER).
   After the extra pods are gone, run this to make sentinels forget them, ONE sentinel at a time, 30s apart:
     for i in \$(seq 0 $((REPLICAS_AFTER-1))); do
       kubectl -n $NS exec redis-node-\$i -c sentinel -- redis-cli -p 26379 sentinel reset $MASTER_SET; sleep 30; done
   Then set quorum 2 (majority of 3):
     for i in \$(seq 0 $((REPLICAS_AFTER-1))); do
       kubectl -n $NS exec redis-node-\$i -c sentinel -- redis-cli -p 26379 sentinel set $MASTER_SET quorum 2; done
   Verify: kubectl -n $NS exec redis-node-0 -c sentinel -- redis-cli -p 26379 sentinel master $MASTER_SET | grep -A1 -E 'num-slaves|num-other-sentinels|quorum'
   Expect num-slaves 2, num-other-sentinels 2, quorum 2.
   PVCs of removed pods are kept (redis-data-redis-node-3/4); delete them yourself once you are happy.
EOF
