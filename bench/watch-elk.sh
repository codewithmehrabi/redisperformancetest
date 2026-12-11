#!/usr/bin/env bash
# Prints one line every INTERVAL seconds while a load test runs:
#   ES docs indexed/s, write-pool rejections, max heap %, Logstash events in/out per second, Logstash queue size.
# Throughput is "good" only while rejections stay 0 and the Logstash queue stays flat.
# Usage: ./watch-elk.sh [interval_seconds]   (Ctrl-C to stop; output is also appended to watch-elk.log)
set -uo pipefail
NS=logging
INTERVAL=${1:-10}
PW=$(kubectl -n $NS get secret elasticsearch-es-elastic-user -o go-template='{{.data.elastic | base64decode}}')
ESPOD=$(kubectl -n $NS get pods -l elasticsearch.k8s.elastic.co/cluster-name=elasticsearch -o name | head -1)
LSPODS=$(kubectl -n $NS get pods -l logstash.k8s.elastic.co/name=logstash -o name)

es() { kubectl -n $NS exec "${ESPOD#pod/}" -c elasticsearch -- curl -sk -u "elastic:$PW" "https://localhost:9200$1"; }

sample() {
  es '/_nodes/stats/indices/indexing,thread_pool,jvm?filter_path=nodes.*.indices.indexing.index_total,nodes.*.thread_pool.write.rejected,nodes.*.jvm.mem.heap_used_percent' |
    python3 -c 'import sys,json
n=json.load(sys.stdin).get("nodes",{}).values()
print(sum(x["indices"]["indexing"]["index_total"] for x in n), sum(x["thread_pool"]["write"]["rejected"] for x in n), max(x["jvm"]["mem"]["heap_used_percent"] for x in n))'
  local lin=0 lout=0 lq=0
  for p in $LSPODS; do
    read -r i o q < <(kubectl -n $NS exec "${p#pod/}" -c logstash -- curl -s localhost:9600/_node/stats |
      python3 -c 'import sys,json
d=json.load(sys.stdin); e=d["events"]
q=sum((v.get("queue") or {}).get("events_count",0) or 0 for v in d.get("pipelines",{}).values())
print(e["in"], e["out"], q)')
    lin=$((lin+i)); lout=$((lout+o)); lq=$((lq+q))
  done
  echo "$lin $lout $lq"
}

out=$(sample); read -r t0 r0 h0 <<<"$(head -1 <<<"$out")"; read -r i0 o0 q0 <<<"$(tail -1 <<<"$out")"
printf "%-8s %12s %10s %6s %12s %12s %10s\n" time es_docs/s rejected heap% ls_in/s ls_out/s ls_queue | tee -a watch-elk.log
while sleep "$INTERVAL"; do
  out=$(sample); read -r t1 r1 h1 <<<"$(head -1 <<<"$out")"; read -r i1 o1 q1 <<<"$(tail -1 <<<"$out")"
  printf "%-8s %12d %10d %6d %12d %12d %10d\n" "$(date +%H:%M:%S)" $(((t1-t0)/INTERVAL)) $((r1-r0)) "$h1" $(((i1-i0)/INTERVAL)) $(((o1-o0)/INTERVAL)) "$q1" | tee -a watch-elk.log
  t0=$t1; r0=$r1; i0=$i1; o0=$o1
done
