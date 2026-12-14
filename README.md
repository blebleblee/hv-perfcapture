# hv-perfcapture

Collect performance data over time from a Harvester cluster, or from a single Linux machine such as a guest VM, with one bash script.

Use it when you investigate slow VMs, storage latency, high CPU use, memory pressure or unexpected network traffic. It ties resource use across the layers: Kubernetes workloads, virtual machines, Longhorn volumes and physical hosts. It needs no installation and no monitoring stack. When rancher-monitoring is enabled, it also exports the Prometheus data.

Run the capture while the problem is happening, or while you reproduce it.

## Quick start

```bash
chmod +x hv-perfcapture.sh

# Capture all Ready Harvester nodes for 15 minutes, sampling every 5 s
./hv-perfcapture.sh cluster -d 900 -i 5
```

Run this as root on a Harvester control-plane node, or on a workstation whose kubeconfig can create privileged pods in `kube-system`. Reproduce the problem during the capture.

When it finishes, the launcher prints the result for each node and the archive path:

```text
Capture result: COMPLETE
Requested nodes: 3   complete: 3   usable: 3
harv1                    OK        284K, 25 samples, 120 of 120 s covered (run 128 s)
harv2                    OK        232K, 25 samples, 120 of 120 s covered (run 127 s)
harv3                    OK        296K, 25 samples, 120 of 120 s covered (run 128 s)
[12:19:54Z] done: ./perfcapture-cluster-20261214T121744Z-3f2a.tar.gz
```

Check that the nodes you expected are there. A node can be:

- `OK`: a verified archive covering the whole window, with the node's summary built. The samples and the covered time are counted from the data in the archive, from the first to the last recorded point. The run time, setup and packing included, is shown apart.
- `STOPPED`: cut short because you stopped the capture.
- `PARTIAL`: usable, but cut short for another reason (low disk space, a node that didn't finish in time), or its summary failed, or its record disagrees with its data.
- `UNUSABLE`: fewer than 2 points in time in the data, or no end record, so no rates can be computed. The archive is still kept.
- `FAILED`: no archive, with the reason.

Cleanup problems are listed under the table. Then send `perfcapture-cluster-*.tar.gz` to support through an approved secure transfer.

To see what happens inside an affected guest VM, run a node capture in that guest at the same time:

```bash
sudo ./hv-perfcapture.sh node -d 900 -i 5
```

## How the layers fit together

```text
Guest application or pod          guest capture: cgroup table (I/O, page-cache refaults, memory vs limit)
          ↓
Guest cgroup and disk activity     guest capture
          ↓
VM / qemu process                  host: VM table (block I/O, CPU, vCPU run-queue wait)
          ↓
Longhorn engine                    host: Longhorn table, engine row
          ↓
Longhorn replicas                  each node: replica and sync-agent rows
          ↓
Physical disks and network         each node: block device and network tables, timeline
```

The host can't see processes inside a guest. The first two layers need a capture inside the guest.

## Requirements and safety

| Requirement | Node capture | Cluster launcher |
|---|---|---|
| Linux | required | any system with bash and kubectl (tested: Harvester OS, macOS) |
| bash 4+, GNU coreutils, findutils (`find -printf`, `xargs -d`), grep, awk, tar, gzip | required (Harvester OS has them) | bash, awk, tar, gzip |
| root | required | not needed; the kubeconfig must allow privileged pods with `hostPID` in the namespace |
| cgroup v2 | needed for the per-pod / per-service tables | on the captured nodes |
| kubectl | optional, for names of pods, PVCs and VMs | required |
| sysstat (`iostat`, `vmstat`, `mpstat`, `pidstat`) | optional extra output | none |
| rancher-monitoring | optional, for the Prometheus export | optional |
| `smartctl`, `nvme` | optional disk health (not on Harvester OS) | none |

What the script changes:

- It doesn't change workloads, storage settings or system tuning. On the node it reads `/proc`, `/sys` and the Kubernetes API, and it writes only to its output directory.
- Cluster mode creates, for the length of the capture, one privileged pod per node and one ConfigMap, labelled `hv-perfcapture=<run>`. It also stages the script under `/tmp/<run>` on each host. Everything is removed at the end. Cleanup is checked afterwards. Anything left, or a check the API didn't answer, is printed with the `kubectl delete` command to run and also written to `result.txt`. The same goes for host paths that could not be removed. Each pod also has `activeDeadlineSeconds` set to the capture length plus 30 minutes.
- A node's archive is removed from the node only after it has been copied and checked with `gzip -t`. Otherwise its path on the node is printed.
- The script creates its files with umask 077, so only the user who runs it can read them. That is root on a node, and on a workstation the user who runs the launcher. The few files the cluster pod's shell writes before the script starts follow the container's umask. They hold only the script, the name tables and the output path.

Captures contain host, VM, namespace and pod names, and process command lines. Command arguments after words like `password`, `token`, `secret`, `key` or `auth`, and `user:pass@` in URLs, are masked. An argument that is itself a whole command (`sh -c "app --password ..."`) is masked as a whole when it contains such a word. Otherwise it is kept, so a secret inside an embedded command without such a word stays visible. That masking is best effort. Handle a capture like a support bundle.

To stop early, press Ctrl-C once. The capture stops and still packs what was recorded.

- In cluster mode, a second Ctrl-C makes the launcher exit at once: no collection, but it still tries to clean up.
- In node mode, a second Ctrl-C is ignored while the archive is being written.
- A launcher running in the background ignores Ctrl-C. Send it `kill -TERM` instead.

If nodes don't finish in time (capture length plus 10 minutes), the launcher asks them to pack. The result then says so: it is not treated as a user stop.

Exit codes:

| Code | Meaning |
|---|---|
| 0 | complete capture |
| 1 | failed: no usable archive (node: also fewer than 2 samples), or no usable node (cluster) |
| 2 | invalid arguments |
| 3 | partial. Cluster: a node is missing, cut short or unusable. Node: stopped early for low disk space. |
| 130 | stopped early with Ctrl-C or SIGTERM; what was captured is in the archive |

## Reading the results

```bash
archive=perfcapture-cluster-20261214T121744Z-3f2a.tar.gz
tar -xzf "$archive"
cd "${archive%.tar.gz}"
less SUMMARY.txt
```

Start with `SUMMARY.txt`. It contains:

- the result for each node;
- what Longhorn did during the window: degraded volumes, rebuilds, backups and migrations;
- one summary per node.

Each node summary starts with a **timeline** of about 20 buckets with UTC times, which lets you place a short event inside a long capture. Then come tables for CPU, memory, disks, network, VMs, Longhorn processes, top processes and cgroups. See [examples/](examples/) for real output from the lab.

```text
perfcapture-cluster-<time>-<id>/
├── SUMMARY.txt            start here
├── result.txt             capture result per node
├── launcher.log
├── cluster/
│   ├── k8s/               objects at the start: nodes, pods, PVCs, VMIs, migrations, Longhorn volumes/engines/replicas/...
│   ├── k8s-end/           the same at the end
│   ├── longhorn-state.txt volume robustness, replica modes, rebuilds, backups, migrations, every 15 s
│   └── prometheus/        only when rancher-monitoring is enabled
└── nodes/
    ├── harv1.tar.gz       one node capture each (layout below)
    ├── harv1.log
    └── harvN.failed.txt   only for a node that could not run: pod description and log
```

To rebuild a summary, for example after updating the script, pass the extracted capture to `summarize`. It takes a node capture or a whole cluster capture:

```bash
./hv-perfcapture.sh summarize perfcapture-cluster-20261214T121744Z-3f2a/
```

## Which problems it covers

| Problem | Where it shows in the summary | Lab-tested (Harvester v1.8.2, 3 nested nodes) |
|---|---|---|
| Page-cache thrash / read storm from a memory-limited pod | guest: cgroup `refault/s` with `mem_MiB` at its limit; host: VM `rMiB/s`, engine, replica `disk_r` on each node | yes: during the storm, 87 MiB/s of refaults in the guest pod matched 88 MiB/s read by the VM on the host and about 29 MiB/s read by each of the 3 replicas (99 MiB/s peak on the VM) |
| Write-heavy guest | VM `wMiB/s`, replica `disk_w` per node, timeline `dsk_w` and `net_tx` (the engine node sends each write to every remote replica) | yes: about 200 MiB/s of guest writes gave 300-440 MiB/s tx on the engine node and about 185-205 MiB/s rx and disk writes on each replica node, iowait 3-7 % |
| Longhorn replica rebuild | Longhorn section: volume `degraded`, replica in `WO` mode, with times; `sync-agent` rows; timeline spike in `dsk_r` on the source and `net_rx` + `dsk_w` on the target | yes: about 25 s of copying at 526 MiB/s read on the source (655 peak), 562 MiB/s sent (711 peak), 522 MiB/s written on the target; volume degraded for about 30 s, replica seen in `WO` in two polls |
| Live migration | Longhorn section: `migration ... Running`; timeline `net_tx` on the source and `net_rx` on the target; VM appears under the new node | yes: about 280-290 MiB/s from harv2 to harv3 for about 25 s |
| CPU contention, noisy-neighbour VMs | VM `wait_ms/s` (vCPU run-queue wait), host `runq` and busy%; guest `steal%` | yes: VM vCPU wait went from about 14 to 25 ms/s with busy loops in both guests (12 to 80 ms/s during heavy writes, 14 to 44-50 ms/s during the read storm); guest steal only went from about 1.5 to 2.5 % |
| CPU limits too low | cgroup `thr_%` (in a guest: per pod; on the host: per virt-launcher) | yes: a pod limited to 0.3 CPU showed as throttled |
| Slow or failing disk | per disk `r_ms`/`w_ms` and the worst interval (`pk_r_ms`, `pk_w_ms`), util%; kernel-log section (I/O errors, timeouts, resets, hung tasks); SMART/NVMe health when `smartctl`/`nvme` exist | not in the lab (it would need changes to the Harvester disks) |
| Host memory pressure, swap | memory line (MemAvailable min, swap used), vmstat direct reclaim / allocstall / OOM kills | not in the lab (the lab hosts have no swap) |
| Network problems | per NIC MiB/s, peaks, errors + drops, TCP retransmits per second | throughput yes; no errors were injected |
| Longhorn backups, snapshot jobs | Longhorn section lists backups in progress; `k8s*/lh-snapshots.txt`, `lh-backups.txt`, `lh-recurringjobs.txt`; `sync-agent` I/O | not run in the lab |

The lab is 3 nested Harvester nodes on one physical host, so the absolute numbers, steal in particular, are not what real hardware shows. The table shows that each problem is visible and attributed. It doesn't show what is normal.

What the support bundle and supportconfig leave out, and what this adds:

| Gap | What hv-perfcapture records |
|---|---|
| No time series: one `top`, and no sysstat history (on Harvester v1.8.2 `sysstat-collect.timer` is enabled but never started, and `/var/log/sa` is empty) | `/proc/stat`, `/proc/vmstat`, `/proc/diskstats`, meminfo, net every `-i` seconds, plus `iostat -x`, `vmstat`, `mpstat`, `pidstat -d -u -r` when installed |
| No per-VM I/O attribution | per qemu process: block read/write bytes, CPU, vCPU run-queue wait, named `namespace/vm` from the qemu command line |
| No Longhorn per-volume view | per Longhorn engine / replica / sync-agent process: disk bytes, read/write syscall bytes, CPU, mapped to volume, PVC and VM |
| No page-cache thrash signal | per cgroup (pod and systemd service): `io.stat`, `workingset_refault_file`, memory use against its limit, CPU, throttling |
| Prometheus data absent | optional export of VM, Longhorn, node and pod series around the capture, only when rancher-monitoring is enabled |

## Options

| Option | Default | Meaning |
|---|---|---|
| `-d SEC` | 600 | capture length |
| `-i SEC` | 5 | sample interval; samples are taken at 0, i, 2i, ... and at the end |
| `-o DIR` | node: a disk-backed directory (see below); cluster: `.` | output base. The capture stops early if less than 100 MiB is left. |
| `--no-k8s` | | skip the Kubernetes object snapshots |
| `--no-prom` | | skip the Prometheus export |
| `--prom-range DUR` | 6h | how far before the capture the Prometheus export reaches: a number with an optional `s`, `m`, `h` or `d` |
| `--prom-step SEC` | 30 | Prometheus export resolution |
| `--nodes a,b` | all Ready nodes | cluster mode: the nodes to capture |
| `--image IMG` | the longhorn-manager image | cluster mode: any image with `sh`, `cp`, `cat` and `chroot`. Borrowing longhorn-manager means no image pull, which also works air-gapped. |
| `--namespace NS` | kube-system | cluster mode: the namespace for the capture pods |
| `--quiet` | | less console output |
| `--version` | | print the version |

On Harvester, `/var/tmp` is in RAM because `/var` is an overlay on tmpfs. The default node output there is therefore `/usr/local/hv-perfcapture`. Elsewhere it is `/var/tmp/hv-perfcapture`.

## Node capture layout and raw formats

```text
perfcapture-<host>-<time>-<id>/
  summary.txt        timeline, then averages and peaks: CPU, memory, disks, network, VMs, Longhorn, processes, cgroups
  capture.log
  meta/              capture.env (version, interval, page size; at the end: samples, elapsed_s, stop_reason, summary), uname, os-release, lscpu, lsblk, block queue settings,
                     sysctl vm.*, mounts, df, ps/top at start and end, kernel log for the window,
                     devmap.txt (/dev/longhorn major:minor -> volume), net-ifaces.txt (NIC, physical, bond/bridge)
  meta/k8s/          Kubernetes objects at the start (meta/k8s-end/ = at the end)
  samples/           raw time series, one line per sample and object, epoch first
  tools/             iostat.txt, vmstat.txt, mpstat.txt, pidstat.txt (when installed; pidstat without command lines)
  prometheus/        <query>.json from query_range (node mode, when rancher-monitoring is enabled)
```

| File | Line |
|---|---|
| `sys.txt` | `epoch /proc/<file> <original line>` for stat (cpu lines), vmstat (selected), diskstats, loadavg, meminfo, net/dev, net/snmp (Tcp), PSI if enabled |
| `procs.txt` | `epoch pid:starttime comm utime stime rchar wchar read_bytes write_bytes` (processes with any CPU or I/O) |
| `qemu.txt` | `epoch qemu_pid vcpus vcpu_runtime_ns vcpu_runqueue_wait_ns` |
| `cgroups.txt` | `epoch path rbytes wbytes rios wios mem_current mem_max anon file shmem workingset_refault_file pgmajfault cpu_usage_usec throttled_usec nr_periods nr_throttled` |
| `cmdlines.txt` | `epoch pid:starttime command line` (masked; first time a process is seen) |
| `longhorn-state.txt` | `epoch volume|engine|backup|migration ...` every 30 s (node mode with kubectl) |

## How to read the numbers

- Rates are MiB/s (1 MiB = 1048576 bytes). Each rate is an average over the window. For a process, the average covers only the part of the window in which it was seen.
- `busy%` includes steal time. `steal%` is shown on its own.
- `sys_r` / `sys_w` are bytes through `read()` / `write()` syscalls, files and sockets together. For Longhorn processes they include the replica network traffic, but they are not network throughput alone.
- The network table lists both a bond or bridge and its member NICs, and they carry the same bytes. The timeline adds up physical NICs only.
- The worst-interval disk latency (`pk_r_ms`, `pk_w_ms`) counts only intervals with at least 10 requests. A few very slow requests in a quiet interval don't show there.
- Each interval between two samples is counted exactly once in the timeline, in the bucket where it starts.

## Overhead

Measured in the lab at `-i 5`: about 2.5 % of one core and about 25 MiB of memory per node. Both grow with the number of processes, VMs and cgroups on the node. A 10-minute capture on a Harvester node is about 1-3 MB compressed.

Calls that can block on a sick node have a time limit: `df`, `lsblk`, `sysctl`, `smartctl`, process and cgroup reads, and the Kubernetes API. This bounds a stall; it doesn't remove it. Sampling waits for each read to return or time out, so one sample can come late. A process stuck in uninterruptible sleep (D state) can ignore the signal until its I/O completes. Every sample carries its own timestamp, and rates use the real time between samples, so a late sample makes one interval longer without making it wrong.

## Tests

```bash
tests/run.sh
```

The tests use synthetic captures and a kubectl test double (`tests/mock/kubectl`). They check:

- argument handling;
- command-line masking, including multi-word secrets (on Linux, through the real collection path);
- the summary arithmetic: timeline bucket edges, bonds, reused pids, recreated cgroups, paths with spaces;
- single-sample captures, failed packing, and offline cluster summaries with no or damaged node archives;
- in cluster mode: a pod that can't start, an API that stops answering for one pod while another works, a truncated transfer, a cleanup that can't be verified, and a script path with spaces.

They need only bash and awk. Not covered: an interruption during node setup, which needs root and a real `/proc`.

## Reading the code

`hv-perfcapture.sh` is one file so that it can be copied to a node as is. Its header has a code map; the sections are:

1. Setup: options, validation and small helpers (`say`, `tmo`, temp dirs).
2. Kubernetes: finding kubectl, the name snapshot, the Longhorn state polls.
3. Prometheus: the optional export.
4. Node capture: one-shot context, one sample of every counter (`sample_tick`), the sampling loop, packing.
5. Summary: all arithmetic in one awk program (`SUMMARY_AWK`), the node summary and the cluster summary.
6. Cluster mode: the ConfigMap, one pod per node, the polling loop, collection and verification, cleanup, the result.
7. Dispatch.

Raw samples are counters, never rates, so a summary can always be rebuilt from the raw data with a newer version (`summarize`).

## Limits

- Longhorn v2 data engine (SPDK) volumes are not attributed per process. Only the v1 engine and replica processes are.
- The guest's own view needs a run inside the guest.
- PSI (`/proc/pressure`) is recorded only when the kernel has it enabled, and the summary doesn't show it yet. Harvester OS boots with PSI off. SMART and NVMe output is kept in `meta/` when the tools exist.
- Pod names come from the snapshots at the start and the end. A pod that existed only in between shows as `pod:<uid>`. The VM table still names VMs through the qemu command line.

## License

Apache License 2.0, see [LICENSE](LICENSE).
