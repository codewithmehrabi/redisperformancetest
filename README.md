# Redis + ELK review: reliability, stability, throughput

Based on the manifests you uploaded (live `kubectl get -o yaml` dumps): Redis 7.4 with Sentinel from the Bitnami chart 20.2.1 (namespace `caching`), and an ECK-managed Elasticsearch 8.12 / Logstash / Filebeat / Kibana stack (namespace `logging`). Nothing here was run against your cluster. Every recommendation comes from reading the files, and the benchmark kit is how you prove each change on your own hardware.

## The short version

Five things matter most, in this order:

1. **Elasticsearch has only 2 master nodes.** ES keeps only one of the two in the voting configuration, so if that single pod restarts, the whole cluster stops indexing and searching. Go to 3. (`elk/es-phase1-inplace.yaml`)
2. **Elasticsearch data lives on CephFS** (`rook-cephfs-delete`), a shared network filesystem. Lucene's fsync/rename/mmap pattern is slow and fragile on it, and Elastic advises against network filesystems for data. Move to Ceph RBD block volumes, which you already use for Redis. (`elk/es-phase2-rbd-storage.yaml`)
3. **Every ES node has a 2Gi memory limit and no CPU request**, which gives about 1GB of heap. That is too small for hot ingest plus a nightly report, and with no CPU request ES is starved whenever its node is busy.
4. **Redis has no `maxmemory`** (2Gi request, 8Gi limit). It grows until the kernel OOM-kills it, most likely during an AOF rewrite fork, and the master is the pod most at risk. On top of that, `bitnami/redis:latest` is unpinned and Sentinel waits **60 s** before it even notices a dead master.
5. **Logstash has no persisted queue and runs one pipeline worker per host core** inside a 2-CPU limit. That means heavy throttling, and in-flight events are lost on every restart.

## Findings in detail

### Redis (`caching/redis-node`, 5 pods, Sentinel)
| Today | Risk | Fix (in `redis/values-tuned.yaml`) |
|---|---|---|
| `image: bitnami/redis:latest`, `redis-sentinel:latest` | The version changes whenever a pod lands on a new node. Bitnami also changed its free image catalog in 2025. | Pin the digest you run now and mirror it to `repo.nps.local:5000`. |
| No `maxmemory`, memory request 2Gi / limit 8Gi | OOM-kill, eviction under node pressure, and fork copy-on-write during AOF rewrite. | `maxmemory 4800mb`, `noeviction`, request = limit = 8Gi. |
| `down-after-milliseconds 60000`, `failover-timeout 180000` | More than 60 s of failed writes per master failure. | 10000 / 60000. Prove it with `bench/redis-failover-test.sh`. |
| No `min-replicas-to-write` | During a network split, writes accepted by the old master are thrown away after failover. | `min-replicas-to-write 1`, `min-replicas-max-lag 10`. |
| `repl-backlog-size` default 1mb | Any replica blip forces a full resync (fork plus a full copy over Ceph). | 256mb. |
| Anti-affinity `preferred`, weight 1 | Master and replicas can share a node, so one node failure takes out several of them. | `hard`. |
| 5 replicas with sentinel quorum 2 | 5 replicas means more replication load on the single master, and 5 pods with hard anti-affinity need 5 nodes. | 3 nodes (survives 1 node loss) with quorum 2. Keep 5 only if you have at least 5 workers and read from replicas. |
| Grace period 30 s, preStop pauses up to 22 s and waits up to 20 s | The pod can be killed in the middle of a failover. | 60 s. |
| No auth, `protected-mode no` | Anything in the cluster can read, write or `CONFIG SET`. | Turn on auth together with a client change (kept commented in the values file). |
| AOF everysec on `ceph-rbd-delete` | This part is correct. Block storage is the right choice for AOF. | Keep it. |

Sharding: Sentinel gives you high availability, not more write throughput, because all writes go to one master. If the benchmark shows the master is CPU-bound on writes, the next step is Redis Cluster. Check also that your clients are Sentinel-aware. The plain `redis` Service on 6379 selects all nodes, including replicas, so a client that is not Sentinel-aware gets `READONLY` errors on most of its writes.

### Elasticsearch (ECK `Elasticsearch/elasticsearch`)
- **Topology:** masters ×2, hot ×2 (`data_hot,data_content,ingest`), warm ×2, and a `data` set ×2 with the generic `data` role plus `ingest,ml,transform`. The generic `data` role accepts every tier, so hot indices land on those nodes unpredictably. `ml` needs a paid or trial license. Phase 1 turns that set into a second pair of hot nodes.
- **Resources:** 2Gi on every node, so about 1GB heap and no CPU request. Phase 1 sets hot nodes to 6Gi / 2–4 CPU, warm to 4Gi, and masters to 2Gi.
- **Storage:** CephFS everywhere, 50Gi per node, including masters. Ceph also keeps 3 copies of each ES replica, so every log byte is written 6 times. Phase 2 moves to RBD.
- **Index settings:** I can't see them from the uploaded files, so `elk/index-tuning.http` starts by listing them. The biggest cheap win is usually `refresh_interval: 30s` (the default is 1s). Add rollover by size (30GB shards), a warm phase with forcemerge, and a delete phase.
- Anti-affinity is `preferred` across the whole cluster. Phase 1 makes it `required` per node set.

### Logstash (ECK `Logstash/logstash`, 3 pods, custom `logstash-syslog-ruby-upd` image)
- `pipeline.workers` is unset, so it defaults to the host's core count while the pod is limited to 2 CPU. Set it to 2.
- There is no persisted queue, so a restart or OOM loses in-flight events. Turn on `queue.type: persisted`.
- The queue claim is 2Gi CephFS `ReadWriteMany`, which is too small and the wrong kind of volume. Move it to 12Gi RBD `ReadWriteOnce`. That requires re-creating the Logstash resource; the steps are in the file.
- There is no anti-affinity and no liveness probe, and the grace period is 30 s.
- **If the syslog input is UDP**, packets get dropped silently under load. This is the most common hidden cause of "missing logs". Prefer TCP from senders, or tune the UDP input as described in `elk/logstash-patch.yaml`.

### Filebeat / Kibana
- Filebeat's CPU is capped at 500m per node. That's fine unless the benchmark (test C) shows Filebeat pinned at its limit while ES is idle; if so, raise the cap to 1 CPU. It also mounts `/var/lib/docker/containers`, which is useless on containerd nodes but harmless.
- Kibana runs as a single replica. Go to 2 if dashboards must survive a node drain. Report generation in Kibana is memory-heavy.

## Nightly report
I don't know whether the report is a Kibana CSV/PDF export, a script, or a Watcher. Whichever it is:
- Run it after the ILM rollover, and query the warm tier, or name the indices explicitly so it never scans the hot write index during peak ingest.
- Use `point-in-time` + `search_after` for large exports instead of one huge `size` or old-style scroll.
- If it is mostly aggregations over the day, a **transform** can build a small summary index continuously during the day, and the report then reads that index in seconds. The `data` nodes already carry the transform role.
- Measure it: run the report query with `"profile": true` once, and run it again during load test A to see how it affects ingest.

## Rollout order
Do one step at a time, and after each one run the health checks at the bottom of `elk/index-tuning.http` plus the matching benchmark.

1. **Prerequisite checks** (results I couldn't see from the files):
   - `kubectl get nodes -o wide` and `kubectl describe nodes | grep -A6 Allocatable`: confirms the CPU and RAM for the sizes above.
   - `kubectl -n caching get pod redis-node-0 -o jsonpath='{.spec.containers[*].name}'` and the same for an ES pod. Both namespaces contain Istio certificate configmaps. If an `istio-proxy` sidecar shows up, it adds latency to every Redis call and to ES transport traffic. Exclude these pods from the mesh, or at least exclude ports 6379/26379/9300.
   - `kubectl -n caching exec redis-node-0 -c redis -- redis-cli info memory | grep used_memory_human`: shows the real dataset size. Adjust `maxmemory` and the limit if it is near 4.8GB.
   - `kubectl -n logging get logstash logstash -o yaml`, plus your pipeline config: shows the input type and the ES output settings.
2. **Baseline:** run every benchmark below on the current setup and save the numbers.
3. **Redis:** `redis/live-sentinel-changes.sh` applies the changes live, then `helm upgrade` with `values-tuned.yaml` makes them permanent. Run this in a quiet window, because it restarts pods one by one and causes one controlled failover.
4. **ES phase 1** (`elk/es-phase1-inplace.yaml`): rolling, no data migration.
5. **Index tuning** (`elk/index-tuning.http`).
6. **Logstash** (`elk/logstash-patch.yaml`).
7. **Before ES phase 2:** register a snapshot repository (Ceph RGW S3 works with the built-in `s3` repository type) and take a snapshot. Then apply `elk/es-phase2-rbd-storage.yaml`. ECK migrates shards to the new pods and removes the old ones.

## Benchmark plan
Rule: same workload, same duration, 3 runs per configuration, compare medians. A setting counts as "better" only if TPS goes up **and** p99 latency, error count and stability don't get worse.

| Test | File | What you read |
|---|---|---|
| Redis TPS/latency | `bench/redis-memtier-job.yaml` (run against a `caching-bench` copy) | Ops/sec, p99, p99.9 per scenario. A/B `io-threads` 1/2/3 and `appendfsync everysec` vs `always` to see what durability costs. |
| Redis failover | `bench/redis-failover-test.sh` | Write-outage seconds when the master pod dies. Expect about 10–15 s after tuning versus about 60–70 s before. |
| ES raw ingest | `bench/elk-load-jobs.yaml` test A (Rally `http_logs`) | Mean docs/s with 0% errors. Vary `bulk_indexing_clients` to find the knee of the curve. |
| Logstash end-to-end | test B (generator into your syslog input) | Logstash events/s in vs out. A queue that keeps growing means ES is the limit. Out far below Rally's number means Logstash is the limit. |
| Filebeat end-to-end | test C (flog pods) | Docs/s arriving vs generated. Filebeat CPU at 500m. |
| While any ELK test runs | `bench/watch-elk.sh` | docs/s, write rejections (must stay 0), heap %, Logstash queue. |

**What "stable" means here:** you can sustain about 70% of the saturation point for 30+ minutes with zero write rejections, a flat Logstash queue, heap sawtoothing below 75%, Redis p99 under a few ms, no restarts (`kubectl get pods` restart count unchanged), and a failover window you can live with. Size your real traffic to that 70% number, not to the peak.

## Files
- `redis/values-tuned.yaml`: Helm overrides for the Redis chart
- `redis/live-sentinel-changes.sh`: live config, sentinel timeouts, safe scale-down from 5 to 3
- `elk/es-phase1-inplace.yaml`: 3 masters, resources, roles, anti-affinity
- `elk/es-phase2-rbd-storage.yaml`: move ES data to RBD
- `elk/logstash-patch.yaml`: workers, persisted queue, heap, volume
- `elk/index-tuning.http`: ILM, refresh interval, shard sizing, health checks
- `bench/`: Redis memtier job, failover test, ELK load jobs, live watcher
