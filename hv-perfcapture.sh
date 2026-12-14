#!/usr/bin/env bash
# hv-perfcapture.sh - capture performance time series on Harvester (and any Linux) nodes.
#
# Fills the gap the support bundle and supportconfig leave for performance cases:
# metrics over time, per-VM and per-Longhorn-volume I/O attribution, per-cgroup
# page-cache refaults. Needs no Prometheus; exports Prometheus data only when
# rancher-monitoring is present. It does not change workloads, storage or tuning:
# it reads /proc, /sys and the Kubernetes API and writes to its output directory.
# Cluster mode also creates short-lived privileged pods and a ConfigMap, stages the
# script under /tmp on each host, and removes all of that at the end.
#
#   node      capture on this machine (run as root on each Harvester node, or inside a guest VM)
#   cluster   start a capture on every node at once through short-lived privileged pods,
#             collect all results into one tarball (run where kubectl reaches the cluster)
#   summarize (re)build the summary of an extracted node capture, or SUMMARY.txt of a cluster capture
#
# Usage:
#   hv-perfcapture.sh node    [-d 600] [-i 5] [-o DIR] [--no-k8s] [--no-prom]
#   hv-perfcapture.sh cluster [-d 600] [-i 5] [-o .] [--nodes n1,n2] [--image IMG] [--namespace kube-system]
#   hv-perfcapture.sh summarize DIR
#   hv-perfcapture.sh --version
#
# Exit codes: 0 complete, 1 failed (no usable archive, or no node collected), 2 invalid arguments,
#             3 partial (cluster: a node missing or cut short; node: stopped early for low disk space),
#             130 stopped early with Ctrl-C / SIGTERM (what was captured is packed)
#
# Common options:
#   -d SECONDS        capture length (default 600)
#   -i SECONDS        sample interval (default 5)
#   -o DIR            output base directory (node default: a disk-backed dir, /usr/local/hv-perfcapture on
#                     Harvester where /var is in RAM, else /var/tmp/hv-perfcapture)
#   --no-k8s          skip the Kubernetes object snapshot (names for VMs, PVCs, pods)
#   --no-prom         skip the Prometheus export
#   --prom-range DUR  how far before the capture start the Prometheus export reaches (default 6h; s/m/h/d)
#   --prom-step SEC   Prometheus export resolution (default 30)
#   --quiet           less console output
#
# ------------------------------------------------------------------------------------------------
# SPDX-License-Identifier: Apache-2.0 (see LICENSE)
#
# Code map (read top to bottom; the help text above ends at the previous line)
#
#   1. Setup            option parsing and validation, small helpers (say, die, tmo, temp dir)
#   2. Kubernetes       find_kubectl, k8s_snapshot (names: pod UID -> pod, PVC -> volume, VMI -> PVCs),
#                       lh_poll (Longhorn and migration state over time)
#   3. Prometheus       PROM_QUERIES and prom_export, used only when rancher-monitoring answers
#   4. Node capture     collect_meta (one-shot context), sample_tick (one sample of every counter),
#                       record_cmdlines (masked names for new processes), node_capture (the loop), pack_dir
#   5. Summary          SUMMARY_AWK (all arithmetic), summarize (one node), cluster_summary, lh_report
#   6. Cluster mode     cluster_capture: one privileged pod per node runs mode 4 on its host in a chroot,
#                       the launcher polls, collects and verifies each archive, then cleans up
#   7. Dispatch         the case statement at the end
#
# Data flow of a node capture:
#   every -i s  sample_tick appends raw counters to samples/*.txt (one line per object, epoch first)
#   every -i s  record_cmdlines names processes seen for the first time (pid:starttime -> masked argv)
#   every 6th   devmap_update (/dev/longhorn -> major:minor) and lh_poll (when kubectl works)
#   at the end  kernel log, k8s-end snapshot, Prometheus export, summary.txt, then one verified tar.gz
# Raw samples are counters, never rates: rates are computed offline by SUMMARY_AWK, so a summary can
# always be rebuilt from the raw data with a newer version of the script ("summarize").
#
# Conventions: functions return non-zero instead of exiting where a caller has to clean up; only the
# argument parser (bad -> 2) and die (-> 1) exit directly. Anything that can block on a sick node or
# API runs through tmo. Exit codes are listed in the help text.
# ------------------------------------------------------------------------------------------------
set -u
umask 077                # captures hold host, VM and pod names and command lines: owner-only files
export LC_ALL=C          # decimal point, sort and awk behaviour must not depend on the user's locale
VERSION=0.4.0
PROG=$(basename "$0")

# ================================================================ 1. setup

# usage: print the help text, which is the header comment of this file
usage() {
  sed -n '2,/^# ------/p' "$0" | sed '$d'
}

# bad MESSAGE: invalid arguments, exit 2
bad() {
  echo "$PROG: $*" >&2
  echo "run '$PROG --help' for usage" >&2
  exit 2
}

# ---- the mode is the first argument
MODE=node
case "${1:-}" in
  node|cluster|summarize|outdir|redact)
    MODE=$1
    shift
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  --version)
    echo "hv-perfcapture $VERSION"
    exit 0
    ;;
esac

# ---- options, with their defaults
DURATION=600
INTERVAL=5
OUTBASE=""
K8S=auto
PROM=auto
PROM_RANGE=6h
PROM_STEP=30
NS=kube-system
IMAGE=""
NODES=""
QUIET=0
K8S_FROM=""        # internal: name tables handed to a node capture by the cluster pod
SUMDIR=""          # summarize: the directory to summarize

while [ $# -gt 0 ]; do
  # options that take a value must have one
  case "$1" in
    -d|-i|-o|--prom-range|--prom-step|--namespace|--image|--nodes|--k8s-from)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        bad "option $1 needs a value"
      fi
      ;;
  esac

  case "$1" in
    -d)           DURATION=$2;   shift ;;
    -i)           INTERVAL=$2;   shift ;;
    -o)           OUTBASE=$2;    shift ;;
    --no-k8s)     K8S=no ;;
    --no-prom)    PROM=no ;;
    --prom-range) PROM_RANGE=$2; shift ;;
    --prom-step)  PROM_STEP=$2;  shift ;;
    --namespace)  NS=$2;         shift ;;
    --image)      IMAGE=$2;      shift ;;
    --nodes)      NODES=$2;      shift ;;
    --k8s-from)   K8S_FROM=$2;   shift ;;
    --quiet)      QUIET=1 ;;
    -h|--help)
      usage
      exit 0
      ;;
    --version)
      echo "hv-perfcapture $VERSION"
      exit 0
      ;;
    *)
      if [ "$MODE" = summarize ] && [ -z "$SUMDIR" ]; then
        SUMDIR=$1
      else
        bad "unknown argument $1"
      fi
      ;;
  esac
  shift
done

# ---- validation
for v in "$DURATION" "$INTERVAL" "$PROM_STEP"; do
  case "$v" in
    ''|*[!0-9]*) bad "-d, -i and --prom-step take whole seconds" ;;
  esac
done

# 10# drops leading zeros, which bash would otherwise read as octal
DURATION=$((10#$DURATION))
INTERVAL=$((10#$INTERVAL))
PROM_STEP=$((10#$PROM_STEP))

if [ "$INTERVAL" -lt 1 ] || [ "$DURATION" -lt "$INTERVAL" ]; then
  bad "need -i >= 1 and -d >= -i"
fi
if [ "$PROM_STEP" -lt 1 ]; then
  bad "--prom-step must be at least 1"
fi

# --prom-range: digits with an optional s/m/h/d suffix
case "${PROM_RANGE%[smhd]}" in
  ''|*[!0-9]*) bad "--prom-range takes a number with an optional s, m, h or d suffix, like 6h" ;;
esac

case "$NS" in
  *[!a-z0-9-]*) bad "--namespace: not a valid namespace name" ;;
esac

# ---------------------------------------------------------------- small helpers

# say MESSAGE: timestamped progress to stderr (unless --quiet), and to $LOG when a capture log is open
say() {
  local line
  line="[$(date -u +%H:%M:%SZ)] $*"
  if [ "$QUIET" != 1 ]; then
    echo "$line" >&2
  fi
  if [ -n "${LOG:-}" ]; then
    echo "$line" >> "$LOG"
  fi
  return 0
}

# die MESSAGE: fatal error before anything needs cleaning up, exit 1
die() {
  echo "$PROG: $*" >&2
  exit 1
}

# have COMMAND: is it installed?
have() {
  command -v "$1" >/dev/null 2>&1
}

# now_us: wall clock in microseconds (bash 5 EPOCHREALTIME, else date +%N)
now_us() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    local e=$EPOCHREALTIME
    echo "${e/[.,]/}"
  else
    echo $(( $(date +%s%N) / 1000 ))
  fi
}

# tmo SECONDS COMMAND...: run COMMAND with a time limit and return its exit code (124 or 143 when it
# was killed). Nothing may hang the capture: every call that can block on a sick node or API goes
# through tmo.
#   - external commands use timeout(1)
#   - shell functions (the kubectl wrappers K and KX), and systems without timeout(1), get a
#     watchdog subshell that sends TERM to the command and its direct children
TO=""
if have timeout; then
  TO="timeout"
fi

tmo() {
  local secs=$1 cmd_pid watchdog rc
  shift

  if [ -n "$TO" ] && [ "$(type -t "$1")" != function ]; then
    timeout -k 5 "$secs" "$@"
    return
  fi

  "$@" &
  cmd_pid=$!

  # The watchdog must not hold the caller's stdout: $(tmo ...) would otherwise wait until its
  # sleep ends, even when the command finished long before.
  (
    exec >/dev/null 2>&1
    trap 'kill $sleeper; exit 0' TERM
    sleep "$secs" &
    sleeper=$!
    wait $sleeper
    children=$(pgrep -P $cmd_pid)
    kill -TERM $cmd_pid $children
  ) &
  watchdog=$!

  wait $cmd_pid
  rc=$?
  kill $watchdog 2>/dev/null
  wait $watchdog 2>/dev/null
  return $rc
}

# default_outbase: print the default output base of a node capture. It must be on a disk, not in
# RAM: on Harvester OS /var is an overlay whose upper dir is in /run (tmpfs), so /var/tmp is skipped
# there and /usr/local is used.
default_outbase() {
  local d fstype
  for d in /var/tmp /usr/local /root; do
    if [ ! -d "$d" ] || [ ! -w "$d" ]; then
      continue
    fi
    fstype=$(stat -fc %T "$d" 2>/dev/null)
    case "$fstype" in
      tmpfs|ramfs|overlayfs|overlay) continue ;;
    esac
    if [ "$d" = /var/tmp ] && grep -qs ' /var overlay ' /proc/mounts; then
      continue
    fi
    echo "$d/hv-perfcapture"
    return
  done
  echo /var/tmp/hv-perfcapture
}

# dur_s DURATION: 30s / 15m / 6h / 2d / 90 -> seconds (the option parser has validated it)
dur_s() {
  local n=$((10#${1%[smhd]}))
  case "$1" in
    *s) echo "$n" ;;
    *m) echo $((n * 60)) ;;
    *h) echo $((n * 3600)) ;;
    *d) echo $((n * 86400)) ;;
    *)  echo "$n" ;;
  esac
}

# A private temp dir. Only a dir that this invocation created is ever removed: an inherited
# variable or a guessed name is never trusted for rm -rf.
TMPD=""

mk_tmpd() {
  if [ -n "$TMPD" ]; then
    return 0
  fi
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/hv-perfcapture.XXXXXXXX" 2>/dev/null) || TMPD=""
  if [ -z "$TMPD" ] || [ ! -d "$TMPD" ] || [ ! -O "$TMPD" ]; then
    TMPD=""
    return 1
  fi
}

rm_tmpd() {
  if [ -n "$TMPD" ] && [ -d "$TMPD" ] && [ -O "$TMPD" ]; then
    rm -rf -- "$TMPD"
  fi
  TMPD=""
  return 0
}

# rand4: 4 hex digits, so concurrent runs never share pod names, staging or output paths
rand4() {
  printf '%04x' $(( RANDOM % 65536 ))
}

# ================================================================ 2. kubernetes access

# find_kubectl: find kubectl (or the RKE2/K3s copy) and a kubeconfig, and define two wrappers:
#   K  ...  kubectl with --request-timeout=20s, for get, apply and delete
#   KX ...  kubectl without a request timeout, for exec streams (wrap those in tmo instead)
# Returns 0 only when the API answers.
find_kubectl() {
  local k c
  KUBECTL=""
  KCFG="${KUBECONFIG:-}"

  for k in kubectl /var/lib/rancher/rke2/bin/kubectl /var/lib/rancher/k3s/bin/kubectl /usr/local/bin/kubectl; do
    if have "$k"; then
      KUBECTL=$(command -v "$k")
      break
    fi
  done
  if [ -z "$KUBECTL" ] && have k3s; then
    KUBECTL="k3s kubectl"
  fi
  if [ -z "$KUBECTL" ]; then
    return 1
  fi

  if [ -z "$KCFG" ]; then
    for c in /etc/rancher/rke2/rke2.yaml /etc/rancher/k3s/k3s.yaml "$HOME/.kube/config"; do
      if [ -r "$c" ]; then
        KCFG=$c
        break
      fi
    done
  fi

  # kubectl's discovery cache goes into our own temp dir: nothing is written to the user's ~/.kube,
  # and it is removed at the end
  if mk_tmpd; then
    KCACHE="$TMPD/kcache"
  else
    KCACHE="${HOME:-/root}/.kube/cache"
  fi

  K() {
    if [ -n "$KCFG" ]; then
      $KUBECTL --kubeconfig "$KCFG" --cache-dir "$KCACHE" --request-timeout=20s "$@"
    else
      $KUBECTL --cache-dir "$KCACHE" --request-timeout=20s "$@"
    fi
  }

  KX() {
    if [ -n "$KCFG" ]; then
      $KUBECTL --kubeconfig "$KCFG" --cache-dir "$KCACHE" "$@"
    else
      $KUBECTL --cache-dir "$KCACHE" "$@"
    fi
  }

  K get --raw /readyz >/dev/null 2>&1 || K version >/dev/null 2>&1
}

# k8s_snapshot DIR: the objects needed to put names on what the samples see:
#   pod UID -> pod, VMI -> PVCs, PVC -> Longhorn volume, Longhorn engine and replica placement.
# The *.txt name tables (pod-uids, pvc, vmi) are read by SUMMARY_AWK; the rest is context for a
# human. Taken at the start (meta/k8s) and at the end (meta/k8s-end), so pods created during the
# capture get names too.
k8s_snapshot() {
  local d=$1
  mkdir -p "$d"

  K get nodes -o wide > "$d/nodes.txt" 2>&1
  K get pods -A -o wide > "$d/pods.txt" 2>&1
  K get pods -A --no-headers \
    -o custom-columns=UID:.metadata.uid,NS:.metadata.namespace,NAME:.metadata.name,NODE:.spec.nodeName \
    > "$d/pod-uids.txt" 2>/dev/null
  K get pvc -A --no-headers \
    -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,VOLUME:.spec.volumeName,SC:.spec.storageClassName,SIZE:.status.capacity.storage \
    > "$d/pvc.txt" 2>/dev/null

  if K get crd virtualmachineinstances.kubevirt.io >/dev/null 2>&1; then
    K get vmi -A -o wide > "$d/vmi-wide.txt" 2>&1
    K get vmi -A --no-headers \
      -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,NODE:.status.nodeName,PVCS:.spec.volumes[*].persistentVolumeClaim.claimName' \
      > "$d/vmi.txt" 2>/dev/null
    K get vmi -A -o yaml > "$d/vmi.yaml" 2>&1
    K get vmim -A -o wide > "$d/vmim.txt" 2>&1
  fi

  if K get crd volumes.longhorn.io >/dev/null 2>&1; then
    K -n longhorn-system get volumes.longhorn.io -o wide > "$d/lh-volumes.txt" 2>&1
    K -n longhorn-system get engines.longhorn.io --no-headers \
      -o custom-columns=NAME:.metadata.name,VOLUME:.spec.volumeName,NODE:.spec.nodeID,STATE:.status.currentState \
      > "$d/lh-engines.txt" 2>/dev/null
    K -n longhorn-system get replicas.longhorn.io --no-headers \
      -o custom-columns=NAME:.metadata.name,VOLUME:.spec.volumeName,NODE:.spec.nodeID,DISK:.spec.diskPath,STATE:.status.currentState \
      > "$d/lh-replicas.txt" 2>/dev/null
    K -n longhorn-system get settings.longhorn.io -o wide > "$d/lh-settings.txt" 2>&1
    K -n longhorn-system get nodes.longhorn.io -o yaml > "$d/lh-nodes.yaml" 2>&1
    K -n longhorn-system get snapshots.longhorn.io -o wide > "$d/lh-snapshots.txt" 2>&1
    K -n longhorn-system get backups.longhorn.io -o wide > "$d/lh-backups.txt" 2>&1
    K -n longhorn-system get recurringjobs.longhorn.io -o wide > "$d/lh-recurringjobs.txt" 2>&1
  fi

  K get events -A --sort-by=.lastTimestamp > "$d/events.txt" 2>&1
  K top nodes > "$d/top-nodes.txt" 2>&1 || true
}

# lh_poll FILE: append the Longhorn state of this moment to FILE, one line per object, epoch first:
#   volume     name, state, robustness, node
#   engine     volume, node, replica modes (WO = rebuilding), rebuild status
#   backup     backups not yet completed
#   migration  live migrations not yet succeeded
# Called every ~30 s (node mode) or 15 s (cluster launcher). Read by lh_report.
lh_poll() {
  local out=$1 t
  t=$(date +%s)

  K -n longhorn-system get volumes.longhorn.io --no-headers \
      -o custom-columns=N:.metadata.name,S:.status.state,R:.status.robustness,NODE:.status.currentNodeID 2>/dev/null \
    | sed "s/^/$t volume /" >> "$out"

  K -n longhorn-system get engines.longhorn.io \
      -o jsonpath='{range .items[*]}{.spec.volumeName}{"|"}{.spec.nodeID}{"|modes="}{.status.replicaModeMap}{"|rebuild="}{.status.rebuildStatus}{"\n"}{end}' 2>/dev/null \
    | tr -d ' \t' \
    | tr '|' ' ' \
    | awk '$2 !~ /^modes=/' \
    | sed "s/^/$t engine /" >> "$out"

  K -n longhorn-system get backups.longhorn.io --no-headers \
      -o custom-columns=N:.metadata.name,VOL:.status.volumeName,S:.status.state,P:.status.progress 2>/dev/null \
    | awk '$3 != "Completed"' \
    | sed "s/^/$t backup /" >> "$out"

  K get vmim -A --no-headers \
      -o custom-columns=NS:.metadata.namespace,N:.spec.vmiName,P:.status.phase 2>/dev/null \
    | awk '$3 != "Succeeded"' \
    | sed "s/^/$t migration /" >> "$out"
}

# ================================================================ 3. prometheus export (optional)

# urlenc STRING: percent-encode a PromQL query for the query_range URL
urlenc() {
  LC_ALL=C awk -v s="$1" '
    BEGIN {
      for (i = 1; i < 256; i++)
        ord[sprintf("%c", i)] = i
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c ~ /[A-Za-z0-9._~-]/)
          r = r c
        else
          r = r sprintf("%%%02X", ord[c])
      }
      print r
    }'
}

# PROM_QUERIES: one "file_name|PromQL" per line, exported with query_range. Only series that exist
# in a default rancher-monitoring install (KubeVirt, Longhorn, node-exporter, cAdvisor) are used.
PROM_QUERIES='vm_read_Bps|sum by (namespace,name) (rate(kubevirt_vmi_storage_read_traffic_bytes_total[2m]))
vm_write_Bps|sum by (namespace,name) (rate(kubevirt_vmi_storage_write_traffic_bytes_total[2m]))
vm_read_iops|sum by (namespace,name) (rate(kubevirt_vmi_storage_iops_read_total[2m]))
vm_write_iops|sum by (namespace,name) (rate(kubevirt_vmi_storage_iops_write_total[2m]))
vm_read_latency_s|sum by (namespace,name) (rate(kubevirt_vmi_storage_read_times_seconds_total[2m])) / clamp_min(sum by (namespace,name) (rate(kubevirt_vmi_storage_iops_read_total[2m])),1)
vm_cpu_cores|sum by (namespace,name) (rate(kubevirt_vmi_cpu_usage_seconds_total[2m]))
vm_vcpu_wait|sum by (namespace,name) (rate(kubevirt_vmi_vcpu_wait_seconds_total[2m]))
vm_vcpu_delay|sum by (namespace,name) (rate(kubevirt_vmi_vcpu_delay_seconds_total[2m]))
vm_mem_unused_bytes|sum by (namespace,name) (kubevirt_vmi_memory_unused_bytes)
lh_volume_read_Bps|longhorn_volume_read_throughput
lh_volume_write_Bps|longhorn_volume_write_throughput
lh_volume_read_iops|longhorn_volume_read_iops
lh_volume_write_iops|longhorn_volume_write_iops
lh_volume_read_latency|longhorn_volume_read_latency
lh_volume_write_latency|longhorn_volume_write_latency
node_disk_read_Bps|sum by (instance,device) (rate(node_disk_read_bytes_total[2m]))
node_disk_write_Bps|sum by (instance,device) (rate(node_disk_written_bytes_total[2m]))
node_disk_busy|sum by (instance,device) (rate(node_disk_io_time_seconds_total[2m]))
node_cpu_mode|sum by (instance,mode) (rate(node_cpu_seconds_total[2m]))
node_net_rx_Bps|sum by (instance,device) (rate(node_network_receive_bytes_total{device!~"lo|veth.*|cali.*"}[2m]))
node_net_tx_Bps|sum by (instance,device) (rate(node_network_transmit_bytes_total{device!~"lo|veth.*|cali.*"}[2m]))
node_tcp_retrans_rate|rate(node_netstat_Tcp_RetransSegs[2m])
node_swap_in_rate|rate(node_vmstat_pswpin[2m])
vm_net_rx_Bps|sum by (namespace,name) (rate(kubevirt_vmi_network_receive_bytes_total[2m]))
vm_net_tx_Bps|sum by (namespace,name) (rate(kubevirt_vmi_network_transmit_bytes_total[2m]))
lh_volume_robustness|longhorn_volume_robustness
node_mem_available|node_memory_MemAvailable_bytes
node_majfault_rate|rate(node_vmstat_pgmajfault[2m])
node_pgpgin_rate|rate(node_vmstat_pgpgin[2m])
pod_read_Bps_top20|topk(20, sum by (namespace,pod) (rate(container_fs_reads_bytes_total[2m])))
pod_cpu_top20|topk(20, sum by (namespace,pod) (rate(container_cpu_usage_seconds_total{container!=""}[2m])))'

# prom_export DIR START END: find Prometheus behind the API server's service proxy (no port-forward,
# no extra network access) and write DIR/<name>.json for every query, from START to END (epochs).
# Returns 0 and does nothing when rancher-monitoring is not installed.
prom_export() {
  local d=$1 start=$2 end=$3
  local base="" cand ns svc name q from

  for cand in cattle-monitoring-system/rancher-monitoring-prometheus:9090 \
              cattle-monitoring-system/prometheus-operated:9090; do
    ns=${cand%%/*}
    svc=${cand#*/}
    if K get --raw "/api/v1/namespaces/$ns/services/http:${svc%:*}:${svc#*:}/proxy/api/v1/status/buildinfo" >/dev/null 2>&1; then
      base="/api/v1/namespaces/$ns/services/http:${svc%:*}:${svc#*:}/proxy"
      break
    fi
  done

  if [ -z "$base" ]; then
    say "prometheus: not found (rancher-monitoring not enabled?), skipping export"
    return 0
  fi

  mkdir -p "$d"
  echo "$base" > "$d/endpoint.txt"
  from=$(date -u -d @"$start" +%FT%TZ 2>/dev/null || echo "$start")
  say "prometheus: exporting $(echo "$PROM_QUERIES" | wc -l) queries, $from .. end, step ${PROM_STEP}s"

  echo "$PROM_QUERIES" | while IFS='|' read -r name q; do
    if [ -z "$name" ]; then
      continue
    fi
    echo "$name|$q" >> "$d/queries.txt"
    K get --raw "$base/api/v1/query_range?query=$(urlenc "$q")&start=$start&end=$end&step=$PROM_STEP" \
      > "$d/$name.json" 2> "$d/$name.err" || true
    if [ ! -s "$d/$name.err" ]; then
      rm -f "$d/$name.err"
    fi
  done
}

# ================================================================ 4. node capture

# VMSTAT_KEYS: the /proc/vmstat counters worth keeping (paging, refaults, reclaim, swap, OOM)
VMSTAT_KEYS='^(pgpgin|pgpgout|pswpin|pswpout|pgmajfault|pgfault|workingset_refault_file|workingset_refault_anon|workingset_activate_file|workingset_restore_file|pgsteal_kswapd|pgsteal_direct|pgscan_kswapd|pgscan_direct|allocstall_normal|allocstall_movable|oom_kill|nr_dirty|nr_writeback|thp_fault_alloc)$'

# collect_meta DIR: one-shot context at the start: capture.env (version, interval, page size, tool
# paths), hardware and OS, block queue settings, sysctl, mounts, ps and top, NIC roles, disk health.
# Anything that can touch a sick filesystem or device (df, lsblk, sysctl, ip, smartctl) is
# time-limited.
collect_meta() {
  local m=$1 t b c i master physical

  {
    echo "version=$VERSION"
    echo "host=$HOST"
    echo "start_epoch=$START"
    echo "interval=$INTERVAL"
    echo "duration=$DURATION"
    for t in iostat vmstat pidstat mpstat sar kubectl; do
      printf '%s=%s\n' "tool_$t" "$(command -v $t || echo missing)"
    done
    echo "pagesize=$(getconf PAGESIZE 2>/dev/null || echo 4096)"
    echo "clk_tck=$(getconf CLK_TCK 2>/dev/null || echo 100)"
    if [ -r /proc/pressure/io ]; then echo "psi=yes"; else echo "psi=no"; fi
    echo "cgroup=$(stat -fc %T /sys/fs/cgroup 2>/dev/null)"
  } > "$m/capture.env"

  # system
  uname -a                 > "$m/uname.txt"
  cat /etc/os-release      > "$m/os-release.txt" 2>/dev/null
  cat /proc/cmdline        > "$m/cmdline.txt"
  tmo 15 lscpu             > "$m/lscpu.txt" 2>&1
  free -m                  > "$m/free.txt" 2>&1
  cat /proc/meminfo        > "$m/meminfo.txt"
  tmo 15 swapon --show     > "$m/swap.txt" 2>&1

  # storage
  tmo 20 lsblk -o NAME,MAJ:MIN,SIZE,TYPE,ROTA,SCHED,RQ-SIZE,RA,MOUNTPOINT,MODEL > "$m/lsblk.txt" 2>&1
  tmo 20 grep -sH '' /sys/block/*/queue/{scheduler,read_ahead_kb,nr_requests,rotational,max_sectors_kb,write_cache} \
    > "$m/block-queue.txt"
  cat /proc/self/mounts    > "$m/mounts.txt" 2>/dev/null
  tmo 20 df -h             > "$m/df.txt" 2>&1
  devmap_update "$m/devmap.txt"
  tmo 15 ls -l /dev/disk/by-path > "$m/disk-by-path.txt" 2>/dev/null

  # kernel and memory-management settings
  tmo 20 sysctl -a 2>/dev/null | grep -E '^(vm\.|kernel\.(sched|numa|pid_max))' > "$m/sysctl.txt"
  tmo 15 grep -sH '' /sys/kernel/mm/lru_gen/enabled /sys/kernel/mm/transparent_hugepage/enabled /sys/kernel/mm/ksm/run \
    > "$m/mm.txt"

  # processes at the start
  tmo 15 top -b -n 1 -w 512 > "$m/top-start.txt" 2>/dev/null || tmo 15 top -b -n 1 > "$m/top-start.txt" 2>&1
  tmo 15 ps -eo pid,ppid,user,ni,pri,psr,pcpu,pmem,rss,vsz,stat,lstart,comm --sort=-pcpu > "$m/ps-start.txt" 2>&1

  # disk health, physical disks only (Longhorn and iSCSI frontends are skipped)
  if have smartctl; then
    for b in /sys/block/sd* /sys/block/nvme*n*; do
      if [ ! -e "$b" ]; then
        continue
      fi
      case "$(readlink -f "$b/device" 2>/dev/null)" in
        *session*|*virtual*) continue ;;
      esac
      echo "### ${b##*/}"
      tmo 20 smartctl -H -A -l error "/dev/${b##*/}" 2>&1 | head -80
    done > "$m/smart.txt"
  fi
  if have nvme; then
    tmo 20 nvme list > "$m/nvme.txt" 2>&1
    for c in /dev/nvme[0-9]; do
      if [ -e "$c" ]; then
        echo "### $c"
        tmo 20 nvme smart-log "$c"
      fi
    done >> "$m/nvme.txt" 2>&1
  fi

  # network
  tmo 15 grep -sH '' /sys/class/net/*/speed /sys/class/net/*/mtu /sys/class/net/*/operstate > "$m/net-links.txt"
  # net-ifaces.txt: interface, physical (has a device: 1, else 0), master (the bond or bridge it
  # belongs to, or -). The summary adds up physical NICs only, so a bond and its members are not
  # counted twice.
  for i in /sys/class/net/*; do
    if [ ! -e "$i" ]; then
      continue
    fi
    master=$(readlink "$i/master" 2>/dev/null)
    master=${master##*/}
    if [ -e "$i/device" ]; then physical=1; else physical=0; fi
    printf '%s %d %s\n' "${i##*/}" "$physical" "${master:--}"
  done > "$m/net-ifaces.txt"
  tmo 15 ip -s link > "$m/ip-link.txt" 2>&1
  tmo 15 ip addr    > "$m/ip-addr.txt" 2>&1

  tmo 15 systemctl list-units --type=service --state=running --no-pager > "$m/services.txt" 2>&1
}

# devmap_update FILE: append "major:minor volume" for every /dev/longhorn/<volume> on this node.
# A Longhorn frontend shares its major:minor with an iSCSI sdX in /proc/diskstats. The summary uses
# this table to label those disks with their volume and to keep them out of the physical-disk
# totals. Duplicates are removed at the end of the capture.
devmap_update() {
  local f major minor
  for f in /dev/longhorn/*; do
    if [ -b "$f" ]; then
      # stat prints the numbers in hex; printf %d converts 0x...
      major=$(stat -Lc %t "$f")
      minor=$(stat -Lc %T "$f")
      printf '%d:%d %s\n' "0x$major" "0x$minor" "${f##*/}"
    fi
  done >> "$1" 2>/dev/null
  return 0
}

# REDACT_AWK: the awk function redact(s), which masks secrets in a command line:
#   - the value after a password/token/secret/key/auth-like word: "--password x" or "--db-pass=x"
#   - user:pass@ in URLs
#   - an argument that is itself a command line (sh -c "app --password x") and contains such a
#     word is masked as a whole, because its options cannot be told apart
# This is best effort: a secret passed without such a word is not recognised.
#
# Input: the arguments separated by \001. record_cmdlines turns the NULs of /proc/<pid>/cmdline
# into \001, so an argument that contains spaces stays one argument. Without \001 the line is split
# on spaces (redact mode, older data).
# Output: the arguments joined by spaces; an argument that contains spaces is put in single quotes.
REDACT_AWK='
function redact(s,    n, w, i, out, lw, mask_next, sep, secret) {
  secret = "(pass(wd|word)?|token|secret|apikey|api-key|api_key|credential|auth|private-key|access-key|secret-key)"
  sub(/\001+$/, "", s)
  sep = index(s, "\001") ? "\001" : " "
  n = split(s, w, sep)
  out = ""
  mask_next = 0

  for (i = 1; i <= n; i++) {
    lw = tolower(w[i])
    if (mask_next) {
      # the value after "--password"
      w[i] = "***"
      mask_next = 0
    } else if (sep == "\001" && index(w[i], " ") && lw ~ secret) {
      # a whole command in one argument
      w[i] = "***masked command***"
    } else if (lw ~ secret) {
      if (index(w[i], "=")) {
        # --db-pass=x
        w[i] = substr(w[i], 1, index(w[i], "=")) "***"
      } else if (w[i] ~ /^-/) {
        # --password x: mask the next argument
        mask_next = 1
      }
    }

    # user:pass@ in URLs
    gsub(/:\/\/[^\/@]+@/, "://***@", w[i])

    if (index(w[i], " "))
      w[i] = "\047" w[i] "\047"
    out = out (i > 1 ? " " : "") w[i]
  }
  return out
}'


# sample_tick EPOCH: one sample of every counter, all stamped with the same EPOCH (taken right
# before). Appends to:
#   samples/sys.txt      raw lines of /proc/stat, vmstat, diskstats, loadavg, meminfo, net/dev,
#                        net/snmp and PSI
#   samples/procs.txt    per process with any CPU or I/O: pid:starttime comm utime stime rchar
#                        wchar read_bytes write_bytes. Also writes samples/.keys, the pid:starttime
#                        list that record_cmdlines works from.
#   samples/qemu.txt     per qemu process: number of vCPU threads, their run time and run-queue wait
#   samples/cgroups.txt  per cgroup v2 directory down to pod or service level: io.stat, memory,
#                        refaults, cpu.stat
# Each source is read by one grep/awk pass over many files, so a sample costs a handful of
# processes, not one per file.
sample_tick() {
  local t=$1 S=$SDIR qemu_pids q

  # ---- system-wide counters
  # shellcheck disable=SC2086   # $PSI_FILES is a list of paths without spaces
  awk -v t="$t" -v keys="$VMSTAT_KEYS" '
    FILENAME == "/proc/stat"      && $1 !~ /^(cpu|ctxt|procs_)/ { next }
    FILENAME == "/proc/vmstat"    && $1 !~ keys                 { next }
    FILENAME == "/proc/diskstats" && $3 ~ /^(ram|zram)/         { next }
    FILENAME == "/proc/net/dev"   && $0 !~ /:/                  { next }
    FILENAME == "/proc/net/snmp"  && $1 != "Tcp:"               { next }
    { print t, FILENAME, $0 }
  ' /proc/stat /proc/vmstat /proc/diskstats /proc/loadavg /proc/meminfo /proc/net/dev /proc/net/snmp $PSI_FILES \
    >> "$S/sys.txt" 2>/dev/null

  # ---- every process: CPU ticks and I/O counters, one line each
  # grep -H prints "/proc/<pid>/stat:<line>" and "/proc/<pid>/io:<key>: <value>"
  printf '%s\n' /proc/[0-9]*/stat /proc/[0-9]*/io \
    | tmo 30 xargs grep -sH '' 2>/dev/null \
    | awk -v t="$t" -v keys_file="$S/.keys" '
      {
        split($0, path, "/")
        pid = path[3]
        line = substr($0, index($0, ":") + 1)
      }

      path[4] ~ /^stat:/ {
        # the command name is in parentheses and may itself contain spaces and ")"
        open = index(line, "(")
        close_at = 0
        for (k = length(line); k > 0; k--) {
          if (substr(line, k, 1) == ")") {
            close_at = k
            break
          }
        }
        comm = substr(line, open + 1, close_at - open - 1)
        gsub(/[ \t]/, "_", comm)
        split(substr(line, close_at + 2), f, " ")
        COMM[pid] = comm
        UTIME[pid] = f[12]
        STIME[pid] = f[13]
        START[pid] = f[20]
        seen[pid] = 1
        next
      }

      path[4] ~ /^io:/ {
        split(line, kv, ": ")
        IO[pid, kv[1]] = kv[2]
        seen[pid] = 1
      }

      END {
        for (p in seen) {
          if (!(p in COMM))
            continue
          rc = IO[p, "rchar"] + 0
          wc = IO[p, "wchar"] + 0
          rb = IO[p, "read_bytes"] + 0
          wb = IO[p, "write_bytes"] + 0
          if (UTIME[p] + STIME[p] + rc + wc + rb + wb == 0)
            continue
          print t, p ":" START[p], COMM[p], UTIME[p], STIME[p], rc, wc, rb, wb
          print p ":" START[p] > keys_file
        }
      }' >> "$S/procs.txt"

  # ---- qemu vCPU threads: run time and run-queue wait (the host-side "steal" a guest sees)
  qemu_pids=$(pgrep 'qemu-(kvm|system)' 2>/dev/null)
  if [ -n "$qemu_pids" ]; then
    for q in $qemu_pids; do
      printf '%s\n' /proc/$q/task/*/comm /proc/$q/task/*/schedstat
    done \
      | tmo 20 xargs grep -sH '' 2>/dev/null \
      | awk -v t="$t" '
        {
          split($0, path, "/")
          q = path[3]
          tid = path[5]
          v = substr($0, index($0, ":") + 1)
          QEMU[q] = 1
        }
        path[6] ~ /^comm/ {
          if (v ~ /^CPU [0-9]+\/KVM/)
            vcpu[q, tid] = 1
          next
        }
        path[6] ~ /^schedstat/ {
          split(v, s, " ")
          RUN[q, tid] = s[1]
          WAIT[q, tid] = s[2]
        }
        END {
          for (x in vcpu) {
            split(x, y, SUBSEP)
            N[y[1]]++
            RUNSUM[y[1]] += RUN[x]
            WAITSUM[y[1]] += WAIT[x]
          }
          for (q in QEMU)
            if (N[q])
              print t, q, N[q], RUNSUM[q], WAITSUM[q]
        }' >> "$S/qemu.txt"
  fi

  # ---- cgroups (v2), down to pod or service level: io, memory, refaults, cpu
  # Container cgroups (64 hex digits) and *.scope are skipped: pods are the level of interest.
  if [ "$CGV2" = 1 ]; then
    tmo 20 find /sys/fs/cgroup -mindepth 0 -maxdepth 3 -type d ! -name '*.scope' \
        -regextype posix-extended ! -regex '.*/[0-9a-f]{64}$' \
        -printf '%p/io.stat\n%p/memory.stat\n%p/memory.current\n%p/memory.max\n%p/cpu.stat\n' 2>/dev/null \
      | tmo 30 xargs -d '\n' grep -sH '' 2>/dev/null \
      | awk -v t="$t" '
        {
          i = index($0, ":")
          file = substr($0, 1, i - 1)
          v = substr($0, i + 1)
          dir = file
          sub(/\/[^\/]*$/, "", dir)
          f = substr(file, length(dir) + 2)
          DIRS[dir] = 1
        }
        f == "io.stat" {
          # one line per device: "8:0 rbytes=.. wbytes=.. rios=.. wios=.."; summed over devices
          n = split(v, a, " ")
          for (j = 2; j <= n; j++) {
            split(a[j], b, "=")
            IOS[dir, b[1]] += b[2]
          }
          next
        }
        f == "memory.current" { MEMCUR[dir] = v; next }
        f == "memory.max"     { MEMMAX[dir] = v; next }
        f == "memory.stat" {
          split(v, a, " ")
          if (a[1] ~ /^(anon|file|shmem|workingset_refault_file|pgmajfault)$/)
            MS[dir, a[1]] = a[2]
          next
        }
        f == "cpu.stat" {
          split(v, a, " ")
          if (a[1] ~ /^(usage_usec|throttled_usec|nr_periods|nr_throttled)$/)
            CS[dir, a[1]] = a[2]
          next
        }
        END {
          for (k in DIRS) {
            p = k
            sub(/^\/sys\/fs\/cgroup/, "", p)
            if (p == "")
              p = "/"
            print t, p,
              IOS[k, "rbytes"] + 0, IOS[k, "wbytes"] + 0, IOS[k, "rios"] + 0, IOS[k, "wios"] + 0,
              (MEMCUR[k] == "" ? 0 : MEMCUR[k]), (MEMMAX[k] == "" ? "-" : MEMMAX[k]),
              MS[k, "anon"] + 0, MS[k, "file"] + 0, MS[k, "shmem"] + 0,
              MS[k, "workingset_refault_file"] + 0, MS[k, "pgmajfault"] + 0,
              CS[k, "usage_usec"] + 0, CS[k, "throttled_usec"] + 0,
              CS[k, "nr_periods"] + 0, CS[k, "nr_throttled"] + 0
          }
        }' >> "$S/cgroups.txt"
  fi
}

# record_cmdlines EPOCH: name the processes of the last sample that have no name yet. Keyed like
# procs.txt (pid:starttime), so a reused pid gets its own name. Reading /proc/<pid>/cmdline takes
# the process's mmap lock, which can block behind a process stuck on hung storage: so only new
# processes are read, and the read is time-limited. Command lines are masked (REDACT_AWK) and cut
# to 600 characters.
record_cmdlines() {
  local t=$1 keys_file="$SDIR/.keys"
  if [ ! -s "$keys_file" ]; then
    return 0
  fi

  # the cmdline files of processes not named yet
  awk '
    FILENAME == ARGV[1] { named[$2] = 1; next }
    !($1 in named) {
      split($1, a, ":")
      print "/proc/" a[1] "/cmdline"
    }' "$SDIR/cmdlines.txt" "$keys_file" \
    | tmo 20 xargs -r grep -saH '' 2>/dev/null \
    | tr '\0' '\001' \
    | awk -v t="$t" -v keys_file="$keys_file" "$REDACT_AWK"'
      BEGIN {
        while ((getline l < keys_file) > 0) {
          split(l, a, ":")
          KEY[a[1]] = l
        }
      }
      {
        split($0, path, "/")
        pid = path[3]
        if (pid in done || !(pid in KEY))
          next
        v = substr($0, index($0, ":") + 1)
        if (v == "")
          next
        done[pid] = 1
        print t, KEY[pid], substr(redact(v), 1, 600)
      }' >> "$SDIR/cmdlines.txt"
}

# node_capture: the node mode.
#   1. check root and free space, create the capture directory
#   2. collect one-shot context (collect_meta) and the Kubernetes names (k8s_snapshot)
#   3. start the sysstat tools when installed
#   4. the sampling loop, on the clock, until -d is over (or a stop signal or low disk ends it)
#   5. write the end record to capture.env, add end-of-window data, write summary.txt
#   6. pack one tar.gz
# Returns 0 complete, 1 failed (or fewer than 2 samples), 3 stopped for low disk, 130 stopped by a
# signal (the data is packed in every case except a failure to pack).
node_capture() {
  local free_kb need_kb nproc ncg f

  if [ "$(id -u)" != 0 ]; then
    die "node mode must run as root (it reads /proc/<pid>/io of all processes)"
  fi
  HOST=$(hostname -s 2>/dev/null || cat /proc/sys/kernel/hostname)
  if [ -z "$OUTBASE" ]; then
    OUTBASE=$(default_outbase)
  fi
  mkdir -p "$OUTBASE" || die "cannot create $OUTBASE"

  # Space: the raw samples take about (processes * 80 + cgroups * 250 + 30 KB) per sample, and at
  # the end the raw data and the tarball exist side by side.
  nproc=$(ls -d /proc/[0-9]* 2>/dev/null | wc -l)
  ncg=$(tmo 20 find /sys/fs/cgroup -maxdepth 3 -type d 2>/dev/null | wc -l)
  need_kb=$(( (DURATION / INTERVAL + 1) * (nproc * 80 + ncg * 250 + 30000) * 3 / 2 / 1024 + 102400 ))
  free_kb=$(tmo 15 df -Pk "$OUTBASE" | awk 'NR == 2 { print $4 }')
  if [ "${free_kb:-0}" -le "$need_kb" ]; then
    die "need about $((need_kb / 1024)) MiB free in $OUTBASE, have $((${free_kb:-0} / 1024)) MiB (use -o, a longer -i or a shorter -d)"
  fi

  START=$(date +%s)
  NAME="perfcapture-$HOST-$(date -u -d @"$START" +%Y%m%dT%H%M%SZ 2>/dev/null || date -u +%Y%m%dT%H%M%SZ)-$(rand4)"
  D="$OUTBASE/$NAME"
  MDIR="$D/meta"
  SDIR="$D/samples"
  TDIR="$D/tools"
  if ! mkdir "$D" || ! mkdir -p "$MDIR" "$SDIR" "$TDIR"; then
    die "cannot create $D"
  fi
  LOG="$D/capture.log"
  N=$(( (DURATION + INTERVAL - 1) / INTERVAL ))     # intervals; samples = N + 1

  PSI_FILES=""
  for f in /proc/pressure/cpu /proc/pressure/io /proc/pressure/memory; do
    if [ -r "$f" ]; then
      PSI_FILES="$PSI_FILES $f"
    fi
  done
  CGV2=0
  if [ -r /sys/fs/cgroup/cgroup.controllers ]; then
    CGV2=1
  fi
  touch "$SDIR/cmdlines.txt"

  # From here on a stop signal ends the sampling but still packs what exists. The sysstat tools,
  # started below, are stopped with it.
  pids=""
  INTERRUPTED=0
  trap 'say "interrupted, packing what was collected"; [ -n "$pids" ] && kill $pids 2>/dev/null; INTERRUPTED=1' INT TERM

  say "hv-perfcapture $VERSION on $HOST: ${DURATION}s at ${INTERVAL}s ($((N + 1)) samples, $N intervals) -> $D"
  if [ "$CGV2" != 1 ]; then
    say "cgroup v2 not mounted: no per-pod / per-service table"
  fi
  collect_meta "$MDIR"

  # ---- Kubernetes names, taken early so they exist even if the capture is interrupted
  K8S_OK=0
  if [ -n "$K8S_FROM" ] && [ -d "$K8S_FROM" ]; then
    # cluster mode: the launcher took the snapshot and the pod passes it in
    mkdir -p "$MDIR/k8s"
    cp -R "$K8S_FROM"/. "$MDIR/k8s/"
  elif [ "$K8S" != no ] && [ "$INTERRUPTED" = 0 ] && find_kubectl; then
    say "k8s: snapshot via $KUBECTL"
    k8s_snapshot "$MDIR/k8s"
    K8S_OK=1
  elif [ "$K8S" != no ]; then
    say "k8s: no usable kubectl/kubeconfig on this node, names come from process command lines only"
  fi

  # ---- human-readable sysstat output when the tools exist (Harvester OS ships sysstat, but its
  # collector does not run). pidstat runs without -l: full command lines are not written unmasked
  # (the masked ones are in samples/cmdlines.txt).
  if [ "$INTERRUPTED" = 0 ]; then
    if have iostat; then
      LC_ALL=C iostat -t -x -m "$INTERVAL" "$N" > "$TDIR/iostat.txt" 2>&1 &
      pids="$pids $!"
    fi
    if have vmstat; then
      vmstat -t -w "$INTERVAL" "$N" > "$TDIR/vmstat.txt" 2>&1 &
      pids="$pids $!"
    fi
    if have mpstat; then
      LC_ALL=C mpstat -P ALL "$INTERVAL" "$N" > "$TDIR/mpstat.txt" 2>&1 &
      pids="$pids $!"
    fi
    if have pidstat; then
      LC_ALL=C pidstat -h -u -d -r "$INTERVAL" "$N" > "$TDIR/pidstat.txt" 2>&1 &
      pids="$pids $!"
    fi
  fi

  # ---- the sampling loop: sample k is taken at t0 + k * interval; the last one exactly at the end
  local t0 tend k=0 target now left ts lh_pid="" free_now lowdisk=0
  t0=$(now_us)
  tend=$(( t0 + DURATION * 1000000 ))
  while [ "$INTERRUPTED" = 0 ]; do
    # every 6th sample: Longhorn device map, and the Longhorn state via the API. lh_poll runs in
    # the background, so a slow API server never delays a sample.
    if [ $((k % 6)) = 0 ]; then
      devmap_update "$MDIR/devmap.txt"
      if [ "$K8S_OK" = 1 ] && { [ -z "$lh_pid" ] || ! kill -0 "$lh_pid" 2>/dev/null; }; then
        lh_poll "$SDIR/longhorn-state.txt" &
        lh_pid=$!
      fi
    fi

    # every 12th sample: stop early when the output disk is nearly full
    if [ $((k % 12)) = 11 ]; then
      free_now=$(tmo 15 df -Pk "$OUTBASE" | awk 'NR == 2 { print $4 }')
      if [ -n "$free_now" ] && [ "$free_now" -lt 102400 ]; then
        say "less than 100 MiB left in $OUTBASE, stopping early"
        lowdisk=1
        break
      fi
    fi

    # the time stamp is taken right before the counters are read
    now=$(now_us)
    ts="${now:0:${#now}-6}.${now: -6}"
    sample_tick "$ts"
    record_cmdlines "$ts"
    k=$((k + 1))
    if [ $((k % 12)) = 0 ]; then
      say "sample $k/$((N + 1))"
    fi

    # the capture ends on the clock, not on a sample count
    now=$(now_us)
    if [ "$now" -ge "$tend" ]; then
      break
    fi
    target=$(( t0 + k * INTERVAL * 1000000 ))
    if [ "$target" -gt "$tend" ]; then
      target=$tend
    fi
    left=$(( target - now ))
    if [ $left -gt 0 ]; then
      sleep "$(printf '%d.%06d' $((left / 1000000)) $((left % 1000000)))"
    fi
  done
  if [ -n "$lh_pid" ]; then
    wait "$lh_pid" 2>/dev/null
  fi

  # ---- why the loop ended
  local stopped=$INTERRUPTED reason=complete
  if [ "$lowdisk" = 1 ]; then
    reason=low-disk
  fi
  if [ "$INTERRUPTED" = 1 ]; then
    reason=signal
  fi

  # A second signal while packing stops the tools but not the packing.
  trap '' INT
  trap '[ -n "$pids" ] && kill $pids 2>/dev/null' TERM
  # The sysstat tools stop on their own count; give them a moment, then make sure.
  if [ "$INTERRUPTED" != 1 ]; then
    sleep 2
    if [ -n "$pids" ]; then
      kill $pids 2>/dev/null
    fi
  fi
  if [ -n "$pids" ]; then
    wait $pids 2>/dev/null
  fi

  # ---- the end record. How complete the capture is gets recorded apart from whether the archive
  # is intact: the cluster launcher and any reader of capture.env must be able to tell a full
  # window from a cut-short or empty one.
  #   sample_attempts  loop iterations
  #   samples          distinct points in time actually recorded in sys.txt
  #   covered_s        first to last recorded point: the measured window
  #   runtime_s        the whole run, setup and packing included
  local nsamples first last covered
  nsamples=$(awk '{ print $1 }' "$SDIR/sys.txt" 2>/dev/null | uniq | wc -l | tr -d ' ')
  first=$(head -1 "$SDIR/sys.txt" 2>/dev/null | awk '{ print $1 }')
  last=$(tail -1 "$SDIR/sys.txt" 2>/dev/null | awk '{ print $1 }')
  covered=$(awk -v a="${first:-0}" -v b="${last:-0}" 'BEGIN { printf "%d", (b > a ? b - a : 0) + 0.5 }')
  END=$(date +%s)
  {
    echo "end_epoch=$END"
    echo "sample_attempts=$k"
    echo "samples=${nsamples:-0}"
    echo "first_sample=${first:-}"
    echo "last_sample=${last:-}"
    echo "covered_s=$covered"
    echo "runtime_s=$((END - START))"
    echo "stop_reason=$reason"
  } >> "$MDIR/capture.env"
  k=${nsamples:-0}
  sort -u -o "$MDIR/devmap.txt" "$MDIR/devmap.txt" 2>/dev/null
  rm -f "$SDIR/.keys"

  # ---- end-of-window data
  tmo 15 top -b -n 1 -w 512 > "$MDIR/top-end.txt" 2>/dev/null || tmo 15 top -b -n 1 > "$MDIR/top-end.txt" 2>&1
  {
    tmo 30 journalctl -k --no-pager --since "@$((START - 600))" 2>/dev/null \
      || tmo 15 dmesg -T 2>/dev/null | tail -500
  } > "$MDIR/kernel-log.txt"
  if [ "$K8S_OK" = 1 ]; then
    k8s_snapshot "$MDIR/k8s-end"
    if [ "$PROM" != no ]; then
      prom_export "$D/prometheus" "$(( START - $(dur_s "$PROM_RANGE") ))" "$END"
    fi
  fi

  # ---- summary
  if summarize "$D" > "$D/summary.txt" 2>"$D/summary.err"; then
    echo "summary=ok" >> "$MDIR/capture.env"
  else
    echo "summary=failed" >> "$MDIR/capture.env"
    say "WARNING: the summary is incomplete, see summary.err"
  fi
  if [ "$k" -lt 2 ]; then
    say "WARNING: only $k sample(s): no measurement interval, the capture is not usable for rates"
  fi
  if [ ! -s "$D/summary.err" ]; then
    rm -f "$D/summary.err"
  fi
  if [ "$QUIET" != 1 ]; then
    sed -n '1,60p' "$D/summary.txt" >&2
  fi
  rm_tmpd

  # ---- pack, then the exit code
  pack_dir "$D" || return 1
  if [ "$k" -lt 2 ]; then
    return 1
  fi
  if [ "$stopped" = 1 ]; then
    return 130
  fi
  if [ "$reason" = low-disk ]; then
    return 3
  fi
  return 0
}

# pack_dir DIR: pack a capture directory next to itself as DIR.tar.gz and print the archive path.
# The directory is removed only when the archive was written completely and reads back (gzip -t).
# Otherwise the directory stays, the broken archive is deleted, and the caller gets a failure.
pack_dir() {
  local d=${1%/} a
  a="$d.tar.gz"
  LOG=""          # the log is inside the directory being packed

  if tar -C "$(dirname "$d")" -czf "$a" "$(basename "$d")" 2>"$d.tar.err" \
     && gzip -t "$a" 2>>"$d.tar.err"; then
    rm -f "$d.tar.err"
    rm -rf -- "${d:?}"
    say "done: $a ($(du -h "$a" | cut -f1))"
    echo "$a"
    return 0
  fi

  rm -f "$a"
  say "ERROR: could not write $a ($(head -c 300 "$d.tar.err" 2>/dev/null)). The capture is kept unpacked in $d"
  return 1
}

# ================================================================ 5. summary

# SUMMARY_AWK: all summary arithmetic, in one awk pass over the files that summarize passes in.
# Inputs are recognised by file name:
#   cmdlines.txt, devmap.txt, net-ifaces.txt,      name tables, passed first
#   pvc.txt, vmi.txt, pod-uids.txt
#   sys.txt, procs.txt, qemu.txt, cgroups.txt      raw counters
# Variables passed in: HOST, HZ (clock ticks per second), PGSZ (page size), BK (timeline bucket in
# seconds), IV (sample interval in seconds).
#
# Array naming:
#   <X>0, <X>1   first and last value of a counter, for averages over the window
#   <X>L*        the previous sample, for peaks per interval
#   PK_*, *PK*   peaks
#   XD, XDT      timeline: counter delta and seconds per bucket
# Counters that go backwards (a process restarted, a cgroup recreated) never give negative rates.
read -r -d '' SUMMARY_AWK <<'AWK'

# ---------------------------------------------------------------- helpers

# timeline: tl() counts every interval between two consecutive samples of a counter exactly once,
# in the bucket where the interval starts. A counter that went backwards (reset) skips that one
# interval.
function tl(b, k, v,    d) {
  if (k in XL) {
    d = v - XL[k]
    if (d >= 0 && $1 > XLT[k]) {
      XD[XB[k], k] += d
      XDT[XB[k], k] += $1 - XLT[k]
    }
  }
  XL[k] = v
  XLT[k] = $1
  XB[k] = b
}
function td(b, k)    { return ((b, k) in XD) ? XD[b, k] : 0 }      # delta in bucket b
function tdt(b, k)   { return ((b, k) in XDT) ? XDT[b, k] : 0 }    # seconds covered in bucket b
function trate(b, k) { return (tdt(b, k) > 0) ? td(b, k) / tdt(b, k) : 0 }

# bytes -> MiB
function mb(b) { return b / 1048576 }

# epoch -> HH:MM:SS UTC (no strftime in mawk and BSD awk)
function hms(e,    d) {
  d = int(e) % 86400
  return sprintf("%02d:%02d:%02d", int(d / 3600), int(d % 3600 / 60), d % 60)
}

# counter step; after a reset (v < last) the new value is the step
function cg(v, last) { return (v >= last) ? v - last : v }

# % of CPU-limit periods in which cgroup g was throttled
function thr(g) { return (GP1[g] > 0) ? 100 * GTH1[g] / GP1[g] : 0 }

# processes are keyed pid:starttime; pidof() gives the pid
function pidof(k) { return index(k, ":") ? substr(k, 1, index(k, ":") - 1) : k }

# lab(key): a name for a process, from its command line: "VM ns/name", "LH volume role", or the
# command line itself
function lab(key,    c, m, r) {
  # cmdlines are keyed pid:starttime (captures of older versions: pid)
  c = (key in CMD) ? CMD[key] : CMD[pidof(key)]
  if (c == "")
    return COMM[key]
  if (match(c, /guest=[^ ,]+/)) {
    m = substr(c, RSTART + 6, RLENGTH - 6)
    sub(/_/, "/", m)
    return "VM " m
  }
  if (match(c, /--volume-name [^ ]+ [a-z-]+/)) {
    m = substr(c, RSTART + 14, RLENGTH - 14)
    return "LH " m
  }
  if (match(c, / controller pvc-[^ ]+/)) {
    m = substr(c, RSTART + 12, RLENGTH - 12)
    return "LH " m " engine"
  }
  r = c
  gsub(/  +/, " ", r)
  return substr(r, 1, 70)
}

# cgname(g): the pod (namespace/name) or service name of a cgroup path
function cgname(g,    nm, u) {
  nm = g
  if (match(g, /pod[0-9a-f_-]+/)) {
    u = substr(g, RSTART + 3, RLENGTH - 3)
    gsub(/-/, "_", u)
    if (u in POD)
      nm = POD[u]
    else
      nm = "pod:" substr(u, 1, 8)
  } else {
    sub(/.*\//, "", nm)
  }
  return nm
}

# ---------------------------------------------------------------- name tables (read first)

FILENAME ~ /cmdlines.txt$/ {
  key = $2
  $1 = ""
  $2 = ""
  sub(/^  /, "")
  CMD[key] = $0
  next
}
FILENAME ~ /devmap.txt$/ {
  DEV[$1] = $2                       # major:minor -> Longhorn volume
  next
}
FILENAME ~ /net-ifaces.txt$/ {
  NIF[$1] = $2                       # 1 = physical NIC
  NMASTER[$1] = $3                   # bond or bridge it belongs to
  HAVE_NIF = 1
  next
}
FILENAME ~ /pvc.txt$/ {
  PVC[$3] = $1 "/" $2                # volume -> namespace/pvc
  next
}
FILENAME ~ /vmi.txt$/ {
  n = split($4, a, ",")
  for (i = 1; i <= n; i++)
    VMOF[$1 "/" a[i]] = $1 "/" $2    # namespace/pvc -> namespace/vm
  next
}
FILENAME ~ /pod-uids.txt$/ {
  u = $1
  gsub(/-/, "_", u)                  # cgroup paths write the UID with _
  POD[u] = $2 "/" $3
  next
}

# ---------------------------------------------------------------- system counters
# For each line: the timeline buckets (tl), the first and last values for the window, and the
# peaks per interval.

FILENAME ~ /sys.txt$/ {
  t = $1
  f = $2
  if (T0 == "" || t < T0)
    T0 = t
  if (t > T1)
    T1 = t
  b = int((t - T0) / BK)
  if (b > NB)
    NB = b

  # ---- timeline
  if (f == "/proc/stat" && $3 == "cpu") {
    total = 0
    for (i = 4; i <= 11; i++)
      total += $i
    tl(b, "ctot", total)
    tl(b, "cidle", $7)
    tl(b, "cwait", $8)
    tl(b, "csteal", $11)
  } else if (f == "/proc/stat" && $3 == "procs_running") {
    XS[b, "rq"] += $4
    XN[b, "rq"]++
  } else if (f == "/proc/diskstats" && $5 ~ /^(sd[a-z]+|vd[a-z]+|xvd[a-z]+|hd[a-z]+|nvme[0-9]+n[0-9]+)$/ &&
             !(($3 ":" $4) in DEV)) {
    # whole physical disks; Longhorn frontends are left out
    tl(b, "dr" $5, $8)
    tl(b, "dw" $5, $12)
    DK[$5] = 1
  } else if (f == "/proc/vmstat" && $3 == "workingset_refault_file") {
    tl(b, "rf", $4)
  } else if (f == "/proc/net/snmp" && $4 ~ /^[0-9]+$/) {
    tl(b, "rtx", $15)
  } else if (f == "/proc/net/dev") {
    l = $0
    sub(/^[^ ]+ [^ ]+ +/, "", l)
    sub(/:/, " ", l)
    split(l, x, " ")
    # physical NICs only (a bond or bridge carries the same bytes again). Captures without
    # net-ifaces.txt (older versions): by name.
    if (HAVE_NIF)
      physical = (NIF[x[1]] == 1)
    else
      physical = (x[1] !~ /^(lo|veth|cali|lxc|flannel|cni|tunl|vxlan|br|virbr|docker|kube|cilium|bond)/ &&
                  x[1] !~ /-(br|bo)$/)
    if (physical) {
      tl(b, "nr" x[1], x[2])
      tl(b, "nt" x[1], x[10])
      NK[x[1]] = 1
    }
  }

  # ---- CPU
  if (f == "/proc/stat" && $3 ~ /^cpu[0-9]+$/ && t == T0)
    NCPU++
  if (f == "/proc/stat" && $3 == "cpu") {
    # fields: user nice system idle iowait irq softirq steal
    total = 0
    for (i = 4; i <= 11; i++)
      total += $i
    busy = total - $7 - $8
    if (pc_t != "") {
      dt = total - pc_tot
      if (dt > 0) {
        w = 100 * ($8 - pc_w) / dt
        bz = 100 * (busy - pc_b) / dt
        s = 100 * ($11 - pc_s) / dt
        if (w > PK_W)  PK_W = w
        if (bz > PK_B) PK_B = bz
        if (s > PK_S)  PK_S = s
      }
    }
    if (C0_tot == "") {
      C0_tot = total; C0_u = $4 + $5; C0_sy = $6 + $9 + $10; C0_w = $8; C0_st = $11; C0_i = $7
    }
    C1_tot = total; C1_u = $4 + $5; C1_sy = $6 + $9 + $10; C1_w = $8; C1_st = $11; C1_i = $7
    pc_t = t; pc_tot = total; pc_w = $8; pc_b = busy; pc_s = $11
    next
  }

  # ---- vmstat
  if (f == "/proc/vmstat") {
    k = $3
    if (!(k in V0)) {
      V0[k] = $4
      VT0[k] = t
    } else {
      d = $4 - VL[k]
      dt = t - VLT[k]
      if (dt > 0 && d / dt > VPK[k])
        VPK[k] = d / dt
    }
    VL[k] = $4
    VLT[k] = t
    next
  }

  # ---- block devices
  # diskstats fields from $6: reads, merged, sectors read, ms reading, writes, merged, sectors
  # written, ms writing, in flight, ms doing I/O
  if (f == "/proc/diskstats") {
    d = $5
    DMM[d] = $3 ":" $4
    if (!(d in DR0)) {
      DR0[d] = $6; DRS0[d] = $8; DRT0[d] = $9
      DW0[d] = $10; DWS0[d] = $12; DWT0[d] = $13
      DIO0[d] = $15; DT0[d] = t
    } else {
      dt = t - DLT[d]
      if (dt > 0) {
        r = ($8 - DLRS[d]) * 512 / dt
        if (r > DPKR[d]) DPKR[d] = r
        u = ($15 - DLIO[d]) / (dt * 10)
        if (u > DPKU[d]) DPKU[d] = u
        # peak latency per request: only intervals with at least 10 requests count
        nr = $6 - DLR[d]
        nw = $10 - DLW[d]
        if (nr >= 10 && ($9 - DLRT[d]) / nr > DPKRA[d])
          DPKRA[d] = ($9 - DLRT[d]) / nr
        if (nw >= 10 && ($13 - DLWT[d]) / nw > DPKWA[d])
          DPKWA[d] = ($13 - DLWT[d]) / nw
      }
    }
    DLR[d] = $6; DLW[d] = $10; DLRT[d] = $9; DLWT[d] = $13
    DLT[d] = t; DLRS[d] = $8; DLIO[d] = $15
    DR1[d] = $6; DRS1[d] = $8; DRT1[d] = $9
    DW1[d] = $10; DWS1[d] = $12; DWT1[d] = $13
    DIO1[d] = $15; DT1[d] = t
    next
  }

  # ---- load, run queue, blocked tasks
  if (f == "/proc/loadavg") {
    if ($3 > PK_LOAD) PK_LOAD = $3
    next
  }
  if (f == "/proc/stat" && $3 == "procs_running") {
    RQS += $4; RQN++
    if ($4 > PK_RQ) PK_RQ = $4
    next
  }
  if (f == "/proc/stat" && $3 == "procs_blocked") {
    BLS += $4; BLN++
    if ($4 > PK_BL) PK_BL = $4
    next
  }

  # ---- memory (MiB)
  if (f == "/proc/meminfo") {
    k = $3
    v = $4 / 1024
    if (k == "MemAvailable:") {
      MAS += v; MAN++
      if (MAMIN == "" || v < MAMIN) MAMIN = v
    } else if (k == "MemTotal:") {
      MT = v
    } else if (k == "Dirty:" && v > PK_DIRTY) {
      PK_DIRTY = v
    } else if (k == "Writeback:" && v > PK_WB) {
      PK_WB = v
    } else if (k == "SwapTotal:") {
      SWT = v
    } else if (k == "SwapFree:" && (SWMIN == "" || v < SWMIN)) {
      SWMIN = v
    }
    next
  }

  # ---- network interfaces (pod veths and overlays left out)
  if (f == "/proc/net/dev") {
    l = $0
    sub(/^[^ ]+ [^ ]+ +/, "", l)
    sub(/:/, " ", l)
    split(l, x, " ")
    i = x[1]
    if (i == "lo" || i ~ /^(veth|cali|lxc|flannel\.|cni|tunl|vxlan)/)
      next
    errs = x[4] + x[5] + x[12] + x[13]
    if (!(i in NR0)) {
      NR0[i] = x[2]; NT0[i] = x[10]; NE0[i] = errs; NTT0[i] = t
    } else {
      dt = t - NLT[i]
      if (dt > 0) {
        r = (x[2] - NLR[i]) / dt
        w = (x[10] - NLW[i]) / dt
        if (r > NPKR[i]) NPKR[i] = r
        if (w > NPKT[i]) NPKT[i] = w
      }
    }
    NR1[i] = x[2]; NT1[i] = x[10]; NE1[i] = errs; NTT1[i] = t
    NLT[i] = t; NLR[i] = x[2]; NLW[i] = x[10]
    next
  }

  # ---- TCP: segments sent ($14) and retransmitted ($15)
  if (f == "/proc/net/snmp" && $4 ~ /^[0-9]+$/) {
    if (TC0 == "") {
      TC0 = t; TO0 = $14; TR0 = $15
    } else {
      dt = t - TCL
      if (dt > 0 && ($15 - TRL) / dt > PK_RTX)
        PK_RTX = ($15 - TRL) / dt
    }
    TC1 = t; TO1 = $14; TR1 = $15
    TCL = t; TRL = $15
    next
  }
  next
}

# ---------------------------------------------------------------- processes
# keyed pid:starttime: first and last counters, and the peak read interval

FILENAME ~ /procs.txt$/ {
  t = $1
  p = $2
  COMM[p] = $3
  if (!(p in PT0)) {
    PT0[p] = t; PU0[p] = $4 + $5
    PRC0[p] = $6; PWC0[p] = $7; PRB0[p] = $8; PWB0[p] = $9
  } else {
    dt = t - PLT[p]
    if (dt > 0) {
      r = ($8 - PLRB[p]) / dt
      if (r > PPK[p]) PPK[p] = r
    }
  }
  PT1[p] = t; PU1[p] = $4 + $5
  PRC1[p] = $6; PWC1[p] = $7; PRB1[p] = $8; PWB1[p] = $9
  PLT[p] = t; PLRB[p] = $8
  next
}

# ---------------------------------------------------------------- qemu vCPU threads
# first and last run-queue wait per VM process (keyed by pid)

FILENAME ~ /qemu.txt$/ {
  p = $2
  if (!(p in QT0)) {
    QT0[p] = $1; QR0[p] = $4; QW0[p] = $5
  }
  QT1[p] = $1; QR1[p] = $4; QW1[p] = $5
  QN[p] = $3
  next
}

# ---------------------------------------------------------------- cgroups
# Counters are accumulated from positive steps only (A*): a cgroup that is recreated (a service
# restart, a new pod with the same path) starts again from zero, which must not give negative
# rates.
# fields: 3 rbytes, 4 wbytes, 7 memory.current, 8 memory.max, 11 shmem, 12 refault_file,
#         13 pgmajfault, 14 usage_usec, 16 nr_periods, 17 nr_throttled

FILENAME ~ /cgroups.txt$/ {
  t = $1
  g = $2
  if (!(g in GT0)) {
    NG++
    GT0[g] = t
    GR0[g] = 0; GW0[g] = 0; GF0[g] = 0; GMF0[g] = 0; GC0[g] = 0; GTH0[g] = 0; GP0[g] = 0
  } else {
    df = cg($12, LF[g])
    dt = t - GLT[g]
    if (dt > 0) {
      r = df * PGSZ / dt
      if (r > GPKF[g]) GPKF[g] = r
    }
    AR[g] += cg($3, LR[g])
    AW[g] += cg($4, LW[g])
    AF[g] += df
    AMF[g] += cg($13, LMF[g])
    AC[g] += cg($14, LC[g])
    ATH[g] += cg($17, LTH[g])
    AP[g] += cg($16, LP[g])
  }
  LR[g] = $3; LW[g] = $4; LF[g] = $12; LMF[g] = $13; LC[g] = $14; LTH[g] = $17; LP[g] = $16

  GT1[g] = t
  GR1[g] = AR[g]; GW1[g] = AW[g]; GF1[g] = AF[g]; GMF1[g] = AMF[g]
  GC1[g] = AC[g]; GTH1[g] = ATH[g]; GP1[g] = AP[g]
  GCUR[g] = $7; GMAX[g] = $8; GSH[g] = $11
  GLT[g] = t; GLF[g] = $12
  if ($7 > GPKCUR[g]) GPKCUR[g] = $7
  next
}

# ---------------------------------------------------------------- report
# one section after the other, each sorted by its main column and cut to the top rows

END {
  T = T1 - T0
  if (T <= 0) {
    print "not enough samples: fewer than 2 points in time, no rates possible"
    exit 1
  }
  printf "hv-perfcapture summary: %s, window %.0f s (%s .. %s epoch)\n", HOST, T, T0, T1
  printf "Rates are averages over the window (for a process: over the part of the window it was seen); 'peak' is the highest\n"
  printf "single %s s interval. Sizes and rates are MiB and MiB/s (1 MiB = 1048576 bytes).\n\n", IV

  # ---- CPU
  ct = C1_tot - C0_tot
  if (ct > 0) {
    print "== CPU (all cores, % of total)"
    printf "user %.1f  system+irq %.1f  iowait %.1f  steal %.1f  idle %.1f   | peak busy %.1f  peak iowait %.1f  peak steal %.1f  peak load1 %s\n",
      100 * (C1_u - C0_u) / ct, 100 * (C1_sy - C0_sy) / ct, 100 * (C1_w - C0_w) / ct,
      100 * (C1_st - C0_st) / ct, 100 * (C1_i - C0_i) / ct, PK_B, PK_W, PK_S, PK_LOAD
    if (RQN)
      printf "runnable tasks %.1f avg / %d peak, blocked in I/O (D state) %.1f avg / %d peak, on %d CPUs\n",
        RQS / RQN, PK_RQ, BLS / BLN, PK_BL, NCPU
    print ""
  }

  # ---- memory
  if (MAN) {
    printf "== Memory: total %.0f MiB, available %.0f avg / %.0f min MiB, dirty peak %.0f MiB, writeback peak %.0f MiB",
      MT, MAS / MAN, MAMIN, PK_DIRTY, PK_WB
    if (SWT > 0)
      printf ", swap used peak %.0f of %.0f MiB", SWT - SWMIN, SWT
    else
      printf ", no swap"
    print "\n"
  }

  # ---- timeline
  print "== Timeline (" BK " s buckets, MiB/s; disks = whole physical disks summed, Longhorn frontends left out; net = physical NICs summed)"
  printf "%6s %-8s %6s %6s %6s %5s %8s %8s %8s %8s %8s %7s\n",
    "+sec", "UTC", "busy%", "iowt%", "steal%", "runq", "dsk_r", "dsk_w", "refault", "net_rx", "net_tx", "retx/s"
  for (b = 0; b <= NB; b++) {
    ct = td(b, "ctot")
    if (ct <= 0)
      continue
    dr = 0; dw = 0
    for (d in DK) {
      dr += trate(b, "dr" d)
      dw += trate(b, "dw" d)
    }
    nr = 0; nt = 0
    for (i in NK) {
      nr += trate(b, "nr" i)
      nt += trate(b, "nt" i)
    }
    printf "%6d %-8s %6.1f %6.1f %6.1f %5.1f %8.1f %8.1f %8.1f %8.1f %8.1f %7.1f\n",
      b * BK, hms(T0 + b * BK),
      100 * (ct - td(b, "cidle") - td(b, "cwait")) / ct, 100 * td(b, "cwait") / ct, 100 * td(b, "csteal") / ct,
      (XN[b, "rq"] ? XS[b, "rq"] / XN[b, "rq"] : 0),
      mb(dr * 512), mb(dw * 512), mb(trate(b, "rf") * PGSZ), mb(nr), mb(nt), trate(b, "rtx")
  }
  print "busy% includes steal. Each interval between two samples is counted once, in the bucket where it starts.\n"

  # ---- memory pressure
  print "== Memory pressure (/proc/vmstat)"
  printf "%-26s %14s %14s\n", "counter", "avg /s", "peak /s"
  n = split("pgpgin pgpgout workingset_refault_file workingset_refault_anon pgmajfault pswpin pswpout pgsteal_direct allocstall_normal oom_kill", ks, " ")
  for (i = 1; i <= n; i++) {
    k = ks[i]
    if (!(k in V0))
      continue
    dt = VLT[k] - VT0[k]
    if (dt <= 0)
      continue
    avg = (VL[k] - V0[k]) / dt
    unit = ""
    if (k ~ /^pgpg/)
      unit = " KiB"
    if (k ~ /^workingset_refault/) {
      avg = avg * PGSZ / 1048576
      VPK[k] = VPK[k] * PGSZ / 1048576
      unit = " MiB"
    }
    printf "%-26s %14.1f %14.1f%s\n", k, avg, VPK[k], unit
  }
  print ""

  # ---- block devices
  print "== Block devices with I/O"
  printf "%-12s %8s %8s %8s %8s %7s %7s %7s %7s %6s %9s %7s  %s\n",
    "device", "rMiB/s", "wMiB/s", "r/s", "w/s", "r_ms", "pk_r_ms", "w_ms", "pk_w_ms", "util%", "pk_rMiB/s", "pk_ut%", "longhorn volume"
  sorter = "sort -k10,10nr | head -25"
  for (d in DR0) {
    dt = DT1[d] - DT0[d]
    if (dt <= 0)
      continue
    rs = (DRS1[d] - DRS0[d]) * 512 / dt
    ws = (DWS1[d] - DWS0[d]) * 512 / dt
    if (rs + ws < 1024)
      continue
    nr = DR1[d] - DR0[d]
    nw = DW1[d] - DW0[d]
    vol = ""
    if (DMM[d] in DEV) {
      vol = DEV[DMM[d]]
      if (vol in PVC)
        vol = vol " = " PVC[vol]
    }
    printf "%-12s %8.1f %8.1f %8.0f %8.0f %7.2f %7.1f %7.2f %7.1f %6.1f %9.1f %7.1f  %s\n",
      d, mb(rs), mb(ws), nr / dt, nw / dt,
      (nr ? (DRT1[d] - DRT0[d]) / nr : 0), DPKRA[d], (nw ? (DWT1[d] - DWT0[d]) / nw : 0), DPKWA[d],
      (DIO1[d] - DIO0[d]) / (dt * 10), mb(DPKR[d]), DPKU[d], vol | sorter
  }
  close(sorter)
  print "sorted by util%. r_ms/w_ms = average ms per request; pk_r_ms/pk_w_ms = worst " IV " s interval with at least 10 requests"
  print "(a failing or saturated disk shows here; a few very slow requests in a quiet interval do not)\n"

  # ---- network
  print "== Network (physical / bond / bridge interfaces; pod veths left out)"
  printf "%-16s %9s %9s %10s %10s %10s  %s\n", "iface", "rxMiB/s", "txMiB/s", "pk_rxMiB/s", "pk_txMiB/s", "errs+drops", "role"
  sorter = "sort -k2,2nr | head -12"
  for (i in NR0) {
    dt = NTT1[i] - NTT0[i]
    if (dt <= 0)
      continue
    r = (NR1[i] - NR0[i]) / dt
    w = (NT1[i] - NT0[i]) / dt
    if (r + w < 10240 && NE1[i] == NE0[i])
      continue
    role = ""
    if (HAVE_NIF) {
      role = (NIF[i] == 1) ? "nic" : "virtual"
      if (NMASTER[i] != "-" && NMASTER[i] != "")
        role = role " in " NMASTER[i]
    }
    printf "%-16s %9.2f %9.2f %10.2f %10.2f %10d  %s\n",
      i, mb(r), mb(w), mb(NPKR[i]), mb(NPKT[i]), NE1[i] - NE0[i], role | sorter
  }
  close(sorter)
  print "a bond or bridge carries the same bytes as its member NICs: do not add them up (role shows the membership)"
  if (TC1 > TC0)
    printf "TCP retransmits: %.1f/s avg (%.3f%% of segments sent), peak %.1f/s\n",
      (TR1 - TR0) / (TC1 - TC0), ((TO1 - TO0) > 0 ? 100 * (TR1 - TR0) / (TO1 - TO0) : 0), PK_RTX
  print ""

  # ---- virtual machines (qemu processes)
  print "== Virtual machines on this node (qemu process: storage syscalls, CPU, vCPU run-queue wait)"
  printf "%-44s %7s %8s %8s %9s %8s %8s %6s %5s %9s\n",
    "vm", "pid", "rMiB/s", "wMiB/s", "pk_rMiB/s", "sys_r", "sys_w", "cores", "vcpu", "wait_ms/s"
  sorter = "sort -k3,3nr"
  for (p in PT0) {
    l = lab(p)
    if (l !~ /^VM /)
      continue
    dt = PT1[p] - PT0[p]
    if (dt <= 0)
      continue
    q = pidof(p)
    qn = QN[q]
    qd = QT1[q] - QT0[q]
    wait_ms = (qd > 0 && qn > 0) ? (QW1[q] - QW0[q]) / 1e6 / qd / qn : 0
    printf "%-44s %7s %8.1f %8.1f %9.1f %8.1f %8.1f %6.2f %5s %9.1f\n",
      substr(l, 4), pidof(p),
      mb((PRB1[p] - PRB0[p]) / dt), mb((PWB1[p] - PWB0[p]) / dt), mb(PPK[p]),
      mb((PRC1[p] - PRC0[p]) / dt), mb((PWC1[p] - PWC0[p]) / dt),
      (PU1[p] - PU0[p]) / HZ / dt, qn, wait_ms | sorter
    nvm++
  }
  close(sorter)
  if (!nvm)
    print "(none)"
  print "rMiB/s,wMiB/s = block I/O issued by qemu (guest disk I/O as the host sees it); sys_* = read()/write() bytes; wait_ms/s = vCPU run-queue wait per vCPU (host CPU contention)\n"

  # ---- Longhorn engine and replica processes
  print "== Longhorn processes on this node (per volume and role)"
  printf "%-42s %-10s %8s %8s %8s %8s %6s  %s\n", "volume", "role", "disk_r", "disk_w", "sys_r", "sys_w", "cores", "pvc -> vm"
  sorter = "sort -k3,3nr -k5,5nr | head -40"
  for (p in PT0) {
    l = lab(p)
    if (l !~ /^LH /)
      continue
    split(substr(l, 4), a, " ")
    dt = PT1[p] - PT0[p]
    if (dt <= 0)
      continue
    v = a[1]
    pv = (v in PVC) ? PVC[v] : ""
    vm = (pv in VMOF) ? VMOF[pv] : ""
    # leave out idle processes: under 64 KiB/s of I/O and 1% of a core
    io = (PRB1[p] - PRB0[p]) + (PWB1[p] - PWB0[p]) + (PRC1[p] - PRC0[p]) + (PWC1[p] - PWC0[p])
    if (io < 65536 * dt && (PU1[p] - PU0[p]) < HZ * dt / 100)
      continue
    printf "%-42s %-10s %8.1f %8.1f %8.1f %8.1f %6.2f  %s\n",
      v, a[2],
      mb((PRB1[p] - PRB0[p]) / dt), mb((PWB1[p] - PWB0[p]) / dt),
      mb((PRC1[p] - PRC0[p]) / dt), mb((PWC1[p] - PWC0[p]) / dt),
      (PU1[p] - PU0[p]) / HZ / dt, pv (vm != "" ? " -> " vm : "") | sorter
    nlh++
  }
  close(sorter)
  if (!nlh)
    print "(none)"
  print "disk_* = bytes the process caused to be read from / written to block devices (replica = its data on this node's disk)"
  print "sys_*  = bytes through read()/write() syscalls: files and sockets together (engine = frontend + replica traffic);"
  print "         this is not network throughput alone\n"

  # ---- top processes by disk read
  print "== Top processes by disk read (read_bytes)"
  printf "%7s %-16s %8s %10s %8s %6s  %s\n", "pid", "comm", "rMiB/s", "pk_rMiB/s", "wMiB/s", "cores", "what"
  sorter = "sort -k3,3nr | head -15"
  for (p in PT0) {
    dt = PT1[p] - PT0[p]
    if (dt <= 0)
      continue
    r = (PRB1[p] - PRB0[p]) / dt
    if (r <= 0)
      continue
    printf "%7s %-16s %8.2f %10.2f %8.2f %6.2f  %s\n",
      pidof(p), substr(COMM[p], 1, 16), mb(r), mb(PPK[p]), mb((PWB1[p] - PWB0[p]) / dt),
      (PU1[p] - PU0[p]) / HZ / dt, lab(p) | sorter
  }
  close(sorter)
  print "note: a parent (systemd, containerd-shim, sh) also counts the I/O of children it reaped, so a short spike there can be a child's total\n"

  # ---- top processes by CPU
  print "== Top processes by CPU"
  printf "%7s %-16s %6s %8s %8s  %s\n", "pid", "comm", "cores", "rMiB/s", "wMiB/s", "what"
  sorter = "sort -k3,3nr | head -15"
  for (p in PT0) {
    dt = PT1[p] - PT0[p]
    if (dt <= 0)
      continue
    c = (PU1[p] - PU0[p]) / HZ / dt
    if (c < 0.01)
      continue
    printf "%7s %-16s %6.2f %8.2f %8.2f  %s\n",
      pidof(p), substr(COMM[p], 1, 16), c, mb((PRB1[p] - PRB0[p]) / dt), mb((PWB1[p] - PWB0[p]) / dt), lab(p) | sorter
  }
  close(sorter)
  print ""

  if (NG == 0)
    exit 0

  # ---- cgroups by disk read, with page-cache refaults
  print "== cgroups: where the disk reads are charged (io.stat) and page-cache refaults (memory.stat)"
  total_read = 0
  for (g in GT0) {
    if (g ~ /^\/[^\/]+$/) {
      dt = GT1[g] - GT0[g]
      if (dt > 0)
        total_read += (GR1[g] - GR0[g]) / dt
    }
  }
  if ("pgpgin" in V0) {
    dt = VLT["pgpgin"] - VT0["pgpgin"]
    pg = (dt > 0) ? (VL["pgpgin"] - V0["pgpgin"]) * 1024 / dt : 0
    printf "node reads (pgpgin) %.1f MiB/s; charged to top-level cgroups %.1f MiB/s (%.0f%%). The rest is root-cgroup / kernel / unaccounted I/O.\n",
      mb(pg), mb(total_read), (pg > 0 ? 100 * total_read / pg : 0)
  }
  printf "%-60s %8s %8s %10s %10s %8s %8s %6s %7s\n",
    "cgroup (pod or service)", "rMiB/s", "wMiB/s", "refault/s", "pk_refault", "mem_MiB", "limit", "cores", "thr_%"
  sorter = "sort -k2,2nr | head -25"
  for (g in GT0) {
    if (g !~ /pod[0-9a-f_-]+(\.slice)?$|\.service$/)
      continue
    dt = GT1[g] - GT0[g]
    if (dt <= 0)
      continue
    r = (GR1[g] - GR0[g]) / dt
    w = (GW1[g] - GW0[g]) / dt
    rf = (GF1[g] - GF0[g]) * PGSZ / dt
    c = (GC1[g] - GC0[g]) / 1e6 / dt
    th = thr(g)
    if (r < 1024 && w < 1024 && rf < 1024 && c < 0.02 && th < 1)
      continue
    lim = (GMAX[g] == "max" || GMAX[g] == "-") ? "none" : sprintf("%.0f", GMAX[g] / 1048576)
    printf "%-60s %8.2f %8.2f %10.2f %10.2f %8.0f %8s %6.2f %7.1f\n",
      substr(cgname(g), 1, 60), mb(r), mb(w), mb(rf), mb(GPKF[g]), GCUR[g] / 1048576, lim, c, th | sorter
  }
  close(sorter)
  print "refault = file pages read back soon after eviction: high refault with mem_MiB near limit = cgroup thrashing its page cache"
  print "thr_% = share of CPU-limit periods (nr_throttled / nr_periods) in which the cgroup was throttled; 0 when it has no CPU limit"
  print ""

  # ---- cgroups by CPU
  print "== cgroups by CPU"
  printf "%-60s %6s %7s %8s %8s\n", "cgroup (pod or service)", "cores", "thr_%", "rMiB/s", "wMiB/s"
  sorter = "sort -k2,2nr | head -15"
  for (g in GT0) {
    if (g !~ /pod[0-9a-f_-]+(\.slice)?$|\.service$/)
      continue
    dt = GT1[g] - GT0[g]
    if (dt <= 0)
      continue
    c = (GC1[g] - GC0[g]) / 1e6 / dt
    if (c < 0.05)
      continue
    printf "%-60s %6.2f %7.1f %8.2f %8.2f\n",
      substr(cgname(g), 1, 60), c, thr(g), mb((GR1[g] - GR0[g]) / dt), mb((GW1[g] - GW0[g]) / dt) | sorter
  }
  close(sorter)
}
AWK

# KERNEL_PATTERN: kernel messages that point at storage, network, memory or CPU trouble
KERNEL_PATTERN='I/O error|blk_update_request|critical medium error|timed out|timeout|reset (controller|adapter|link)|nvme.*(abort|reset)|EXT4-fs error|XFS.*(error|corrupt)|Buffer I/O|hung_task|blocked for more than|soft lockup|rcu.*stall|Out of memory|oom-kill|Killed process|page allocation failure|NETDEV WATCHDOG|link is down|Link is Down|iscsi.*(error|conn)|connection.*(error|closed)|MCE|Hardware Error|thermal|throttled'

# capture_env DIR KEY: a value from DIR/meta/capture.env (empty when missing)
capture_env() {
  sed -n "s/^$2=//p" "$1/meta/capture.env" 2>/dev/null | tail -1
}

# summarize DIR: print the summary of an extracted node capture: header, the SUMMARY_AWK tables,
# kernel log hits, Longhorn report. The page size, clock ticks and interval come from the capture's
# own capture.env, so it works offline on another machine. Returns non-zero if the summary is
# incomplete.
summarize() {
  local d=${1%/}
  local host hz pagesize interval version f k rc=0 window bucket

  if [ ! -d "$d/samples" ]; then
    echo "$PROG: $d is not an extracted capture directory (no samples/)" >&2
    return 1
  fi
  if [ ! -s "$d/samples/sys.txt" ]; then
    echo "$PROG: $d/samples/sys.txt is missing or empty" >&2
    return 1
  fi

  host=$(capture_env "$d" host)
  hz=$(capture_env "$d" clk_tck)
  pagesize=$(capture_env "$d" pagesize)
  interval=$(capture_env "$d" interval)
  version=$(capture_env "$d" version)
  if [ -z "$hz" ]; then
    hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
  fi
  if [ -z "$pagesize" ]; then
    pagesize=4096
  fi

  # The input files, name tables first. An array, so paths with spaces stay whole.
  local files=()
  for f in "$d/samples/cmdlines.txt" "$d/meta/devmap.txt" "$d/meta/net-ifaces.txt"; do
    if [ -s "$f" ]; then
      files+=("$f")
    fi
  done
  for f in pvc.txt vmi.txt pod-uids.txt; do
    for k in k8s k8s-end; do
      if [ -s "$d/meta/$k/$f" ]; then
        files+=("$d/meta/$k/$f")
      fi
    done
  done
  for f in sys.txt procs.txt qemu.txt cgroups.txt; do
    if [ -s "$d/samples/$f" ]; then
      files+=("$d/samples/$f")
    fi
  done

  # Timeline buckets: about 20 rows, in multiples of 30 s
  window=$(awk '$2 == "/proc/loadavg" { if (!a) a = $1; b = $1 } END { printf "%d", b - a }' "$d/samples/sys.txt" 2>/dev/null)
  bucket=$(( (${window:-0} / 20 + 29) / 30 * 30 ))
  if [ "$bucket" -lt 30 ]; then
    bucket=30
  fi

  echo "hv-perfcapture: captured with version ${version:-unknown}, summarized with $VERSION"
  if ! LC_ALL=C awk -v HOST="$host" -v HZ="$hz" -v PGSZ="$pagesize" -v BK="$bucket" -v IV="${interval:-5}" \
         "$SUMMARY_AWK" "${files[@]}"; then
    rc=1
    echo "$PROG: summary calculation failed for $d" >&2
  fi

  # ---- kernel log
  local kl="$d/meta/kernel-log.txt" n
  echo
  echo "== Kernel log during the window (storage, network, memory, CPU errors)"
  if [ ! -s "$kl" ]; then
    echo "(no kernel log captured)"
  else
    n=$(grep -Eic "$KERNEL_PATTERN" "$kl")
    if [ "${n:-0}" -gt 0 ]; then
      echo "$n matching lines; by kind:"
      grep -Eio "$KERNEL_PATTERN" "$kl" | tr 'A-Z' 'a-z' | sort | uniq -c | sort -rn | head -12
      echo "last 10:"
      grep -Ei "$KERNEL_PATTERN" "$kl" | tail -10 | cut -c1-220
    else
      echo "no matching messages"
    fi
  fi

  # ---- Longhorn state changes: the node's own polls, or the launcher's in a cluster capture
  local state
  for state in "$d/samples/longhorn-state.txt" "$d/../../cluster/longhorn-state.txt"; do
    if [ -s "$state" ]; then
      lh_report "$state"
      break
    fi
  done
  return $rc
}

# cluster_summary DIR: the summary of a cluster capture: the result per node, the Longhorn state
# over the window, then each node's summary rebuilt with the end-of-capture names (so pods created
# during the capture, such as a migration target, are named too). Works on a live capture directory
# and on an extracted cluster archive. Each node archive is extracted, summarized and removed in
# turn. Returns non-zero if no node gave a usable summary, or if one failed.
cluster_summary() {
  local c=${1%/}
  local tmp f n=0 usable=0 nd rc=0 k

  tmp=$(mktemp -d "${TMPDIR:-/tmp}/hv-perfcapture-sum.XXXXXXXX") || {
    echo "$PROG: cannot create a temp dir" >&2
    return 1
  }

  # the result table: result.txt up to its first empty line
  sed -n '1,/^$/p' "$c/result.txt" 2>/dev/null
  if [ -s "$c/cluster/longhorn-state.txt" ]; then
    lh_report "$c/cluster/longhorn-state.txt"
  fi

  for f in "$c"/nodes/*.tar.gz; do
    if [ ! -s "$f" ]; then
      continue
    fi
    echo
    echo "################################################################ ${f##*/}"
    n=$((n + 1))
    mkdir -p "$tmp/$n"

    if ! tar -C "$tmp/$n" -xzf "$f" 2>/dev/null; then
      echo "(cannot unpack ${f##*/}: archive damaged)"
      rc=1
      rm -rf -- "${tmp:?}/$n"
      continue
    fi
    nd=$(ls -d "$tmp/$n"/perfcapture-* 2>/dev/null | head -1)
    if [ -z "$nd" ]; then
      echo "(no capture directory in ${f##*/})"
      rc=1
      rm -rf -- "${tmp:?}/$n"
      continue
    fi

    # the launcher's end-of-capture name tables
    if [ -d "$c/cluster/k8s-end" ]; then
      mkdir -p "$nd/meta/k8s-end"
      for k in pvc.txt vmi.txt pod-uids.txt; do
        if [ -s "$c/cluster/k8s-end/$k" ]; then
          cp "$c/cluster/k8s-end/$k" "$nd/meta/k8s-end/"
        fi
      done
    fi

    if summarize "$nd" 2>&1; then
      usable=$((usable + 1))
    else
      rc=1
      echo "(summary incomplete for this node)"
    fi
    rm -rf -- "${tmp:?}/$n"
  done

  for f in "$c"/nodes/*.failed.txt; do
    if [ -e "$f" ]; then
      echo
      echo "######## ${f##*/}: no data from this node, see the file"
    fi
  done
  rm -rf -- "${tmp:?}"

  if [ $usable = 0 ]; then
    echo
    echo "no usable node capture in $c/nodes"
    echo "$PROG: no usable node capture in $c/nodes" >&2
    return 1
  fi
  return $rc
}

# lh_report FILE: from lh_poll's file, the first and last time each volume was degraded, each engine
# had a WO or ERR replica or a rebuild running, and each backup or migration was in progress.
lh_report() {
  echo
  echo "== Longhorn during the window: degraded volumes, rebuilds, backups, migrations (first and last time seen)"
  echo "(times are seconds since the first poll; polled every ~15-30 s)"
  awk '
    NR == 1 { T0 = $1 }

    ($2 == "volume" && $5 != "healthy" && $4 == "attached") ||
    ($2 == "engine" && ($5 ~ /"(WO|ERR)"/ || ($6 != "rebuild=" && $6 != "rebuild={}" && $6 != "rebuild=null"))) ||
    $2 == "backup" ||
    $2 == "migration" {
      k = $2 " " $3 " " $4 " " $5 " " $6
      if (!(k in FIRST)) {
        FIRST[k] = $1
        order[++n] = k
      }
      LAST[k] = $1
    }

    END {
      if (!n)
        print "nothing degraded, rebuilding, backing up or migrating"
      for (i = 1; i <= n; i++)
        printf "+%-5d .. +%-5d %s\n", FIRST[order[i]] - T0, LAST[order[i]] - T0, order[i]
    }' "$1" | head -30
}

# ================================================================ 6. cluster mode
#
# The launcher runs anywhere kubectl reaches the cluster:
#   1. snapshot the cluster objects; put the script and the name tables in a ConfigMap
#   2. per node, a privileged hostPID pod copies the script to /tmp/<run> on the host and runs the
#      node mode there in a chroot (host tools, host /proc), writing to the host's default output
#      base. The pod forwards TERM to the capture, writes DONE and waits to be collected.
#   3. the launcher polls every 15 s: the Longhorn state, finished nodes (fetch_node: copy, verify
#      size and gzip -t, only then delete on the node), and pods that cannot run (pod_problem)
#   4. on Ctrl-C / SIGTERM, or at the deadline, it asks the nodes to pack early and still collects
#   5. end snapshot, Prometheus export, cleanup of the pods and the ConfigMap, then result.txt,
#      SUMMARY.txt and one tar.gz
#
# State shared by the functions of this section (set by cluster_capture):
#   RUN           unique run name: the pods, the ConfigMap, the host staging dir and the node
#                 output dir all carry it
#   CDIR          the local capture directory
#   STAGE         /tmp/$RUN, the staging dir on every host
#   PODS          "pod:node pod:node ..." of the pods created
#   CSTART        epoch when the pods were created
#   KEPT          what could not be removed from the nodes, for the cleanup note
#   CLEANUP_NOTE  cleanup problems, reported on the terminal and in result.txt
#   STOPPING      1 once the nodes are to pack early (user stop or deadline)
#   USERSTOP      1 when the user asked to stop
# The per-node results are lines "node STATUS detail" in $CDIR/.status; the last line for a node
# wins.

# nstat NODE STATUS DETAIL: record a node's result
nstat() {
  echo "$1 $2 ${3:-}" >> "$CDIR/.status"
}

# node_done NODE / mark_done NODE: whether a node needs no more polling
node_done() {
  [ -e "$CDIR/nodes/.end-$1" ]
}
mark_done() {
  touch "$CDIR/nodes/.end-$1"
}

# cleanup: delete the pods and the ConfigMap of this run, by name and by label, then check that
# they are gone. Anything left, an API error during the check, and data left on nodes go into
# CLEANUP_NOTE. Always returns 0: it runs from the EXIT trap too.
cleanup() {
  local names=("configmap/$RUN") pn rc=0 out="" left="" try

  say "cleanup: deleting pods and configmap of $RUN"
  for pn in $PODS; do
    names+=("pod/${pn%%:*}")
  done
  K -n "$NS" delete "${names[@]}" --ignore-not-found --wait=false >/dev/null 2>&1
  K -n "$NS" delete pod,configmap -l "hv-perfcapture=$RUN" --ignore-not-found --wait=false >/dev/null 2>&1

  # Verify: objects still there and not marked for deletion (a deleted pod still lists as Running
  # for a moment). An API error is reported as "not verified", never as "nothing left".
  for try in 1 2 3 4 5; do
    out=$(K -n "$NS" get "${names[@]}" --ignore-not-found --no-headers \
            -o custom-columns=N:.metadata.name,D:.metadata.deletionTimestamp 2>&1)
    rc=$?
    left=$(printf '%s\n' "$out" | awk '$2 == "<none>" { printf "%s ", $1 }')
    if [ $rc = 0 ] && [ -z "$left" ]; then
      break
    fi
    sleep 2
  done

  if [ $rc != 0 ]; then
    CLEANUP_NOTE="cleanup NOT VERIFIED (API error: $(printf '%s' "$out" | head -c 200)); check: kubectl -n $NS get ${names[*]}"
  elif [ -n "$left" ]; then
    CLEANUP_NOTE="NOT DELETED in $NS: $left; run: kubectl -n $NS delete ${names[*]}"
  fi
  if [ -n "$KEPT" ]; then
    CLEANUP_NOTE="${CLEANUP_NOTE:+$CLEANUP_NOTE; }left on nodes:$KEPT"
  fi
  if [ -n "$CLEANUP_NOTE" ]; then
    say "WARNING: $CLEANUP_NOTE"
  fi
  rm_tmpd
  return 0
}

# on_stop: the INT/TERM trap. The first stop asks the nodes to pack what they have; a second one
# exits at once (the EXIT trap still cleans up).
on_stop() {
  if [ "$USERSTOP" = 1 ]; then
    exit 130
  fi
  STOPPING=1
  USERSTOP=1
  say "stopping: asking the nodes to pack what they have (press Ctrl-C again to abort without data)"
}

# create_configmap: the ConfigMap carries the script and the name tables. It is created with its
# label in one step, so cleanup by label always finds it (cleanup also deletes it by name).
create_configmap() {
  local self=$1 kdir="$CDIR/cluster/k8s" f size=0
  local args=("--from-file=hv-perfcapture.sh=$self")       # an array: paths with spaces stay whole

  # a ConfigMap holds at most 1 MiB
  for f in pvc.txt vmi.txt pod-uids.txt; do
    if [ -s "$kdir/$f" ]; then
      size=$((size + $(wc -c < "$kdir/$f")))
    fi
  done
  if [ $size -lt 700000 ]; then
    for f in pvc.txt vmi.txt pod-uids.txt; do
      if [ -s "$kdir/$f" ]; then
        args+=("--from-file=$f=$kdir/$f")
      fi
    done
  else
    say "k8s name tables are too big for a ConfigMap ($size bytes); node summaries get names in SUMMARY.txt only"
  fi

  K -n "$NS" create configmap "$RUN" "${args[@]}" --dry-run=client -o yaml \
    | K label --local -f - "hv-perfcapture=$RUN" -o yaml \
    | K -n "$NS" create -f - >/dev/null
}

# start_pod POD NODE IMAGE: create the capture pod for one node. The pod copies the script to the
# host, runs the node capture in a chroot (host tools, host /proc), forwards TERM to it (pod
# deletion or a stop: the node capture packs what it has), writes DONE, then waits to be collected.
start_pod() {
  local pod=$1 node=$2 img=$3
  K -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  labels: {hv-perfcapture: "$RUN"}
spec:
  nodeName: $node
  hostPID: true
  hostNetwork: true
  restartPolicy: Never
  activeDeadlineSeconds: $((DURATION + 1800))
  terminationGracePeriodSeconds: 90
  tolerations: [{operator: Exists}]
  containers:
  - name: capture
    image: $img
    imagePullPolicy: IfNotPresent
    securityContext: {privileged: true}
    resources: {requests: {cpu: 10m, memory: 32Mi}}
    command: ["/bin/sh", "-c"]
    args:
    - |
      # stage the script and the name tables on the host
      mkdir -p /host$STAGE/k8s
      cp /cfg/hv-perfcapture.sh /host$STAGE/
      for f in pvc.txt vmi.txt pod-uids.txt; do
        [ -f /cfg/\$f ] && cp /cfg/\$f /host$STAGE/k8s/
      done

      # the host's default output base, plus the run name
      O=\$(chroot /host bash $STAGE/hv-perfcapture.sh outdir)/$RUN
      echo "\$O" > /tmp/outdir

      # the node capture, in the background so that TERM can be forwarded to it
      chroot /host bash $STAGE/hv-perfcapture.sh node -d $DURATION -i $INTERVAL -o "\$O" \\
        --no-prom --no-k8s --k8s-from $STAGE/k8s --quiet \\
        > /host$STAGE/result.txt 2> /host$STAGE/stderr.txt &
      c=\$!
      echo \$c > /tmp/capture.pid
      trap 'kill -TERM \$c 2>/dev/null' TERM INT
      wait \$c
      rc=\$?
      while kill -0 \$c 2>/dev/null; do
        wait \$c
        rc=\$?
      done
      echo "rc=\$rc" > /host$STAGE/DONE

      # wait to be collected; on deletion exit at once instead of sitting out the grace period
      trap 'exit 0' TERM INT
      sleep 1800 &
      wait \$!
    volumeMounts: [{name: host, mountPath: /host}, {name: cfg, mountPath: /cfg}]
  volumes:
  - {name: host, hostPath: {path: /}}
  - {name: cfg, configMap: {name: $RUN}}
EOF
}

# pod_exec POD SECONDS COMMAND...: run a command in a capture pod, time-limited
pod_exec() {
  local pod=$1 secs=$2
  shift 2
  tmo "$secs" KX -n "$NS" exec "$pod" -- "$@"
}

# fetch_node POD NODE: copy the node's archive, verify it (size and gzip -t), and only then delete
# it on the node. Records the node's status (capture_quality) or FAILED.
fetch_node() {
  local pod=$1 node=$2
  local dst="$CDIR/nodes/$2.tar.gz" log="$CDIR/nodes/$2.log"
  local outdir archive="" size lsize try ok=0 quality status detail

  # the node's output dir; only ever delete a directory named after this run
  outdir=$(pod_exec "$pod" 60 cat /tmp/outdir 2>/dev/null)
  case "$outdir" in
    /*/"$RUN") ;;
    *) outdir="" ;;
  esac
  if [ -n "$outdir" ]; then
    archive=$(pod_exec "$pod" 60 sh -c "ls /host$outdir/*.tar.gz 2>/dev/null | head -1")
  fi

  # the node capture's messages and exit code
  pod_exec "$pod" 60 sh -c "cat /host$STAGE/stderr.txt /host$STAGE/DONE 2>&1" > "$log" 2>&1

  if [ -n "$archive" ]; then
    size=$(pod_exec "$pod" 60 sh -c "wc -c < '$archive'" 2>/dev/null | tr -d ' \r')
    for try in 1 2 3; do
      pod_exec "$pod" 600 cat "$archive" > "$dst" 2>>"$log"
      lsize=$(wc -c < "$dst" | tr -d ' ')
      if [ -n "$size" ] && [ "$lsize" = "$size" ] && gzip -t "$dst" 2>/dev/null; then
        ok=1
        break
      fi
      say "$node: transfer $try incomplete ($lsize of ${size:-?} bytes), retrying"
    done
  fi

  if [ $ok != 1 ]; then
    rm -f "$dst"     # never leave a partial archive that looks like a result
    KEPT="$KEPT $node:${outdir:-?},$STAGE"
    say "$node: no complete capture collected, see nodes/$node.log; data (if any) left on the node in ${outdir:-?}"
    nstat "$node" FAILED "transfer failed or no archive; data left on the node in ${outdir:-?}"
    return
  fi

  # remove the node's copy and the staging dir, and check that they are gone
  if ! pod_exec "$pod" 60 sh -c "rm -rf -- '/host$outdir' '/host$STAGE'; ! test -e '/host$outdir' && ! test -e '/host$STAGE'" \
         >/dev/null 2>&1; then
    KEPT="$KEPT $node:$outdir,$STAGE(could not remove)"
  fi

  quality=$(capture_quality "$dst")
  status=${quality%% *}
  detail=${quality#* }
  say "collected $node ($(du -h "$dst" | cut -f1)): $detail"
  nstat "$node" "$status" "$(du -h "$dst" | cut -f1), $detail"
}

# capture_quality ARCHIVE: print "STATUS detail" for a verified node archive. A verified archive
# is not enough: the window must contain at least two recorded points in time. STATUS is
#   OK        the full window, and the node's summary was built
#   STOPPED   cut short because the user stopped the capture
#   PARTIAL   usable, but cut short for another reason, or the node's summary failed, or its end
#             record disagrees with its data
#   UNUSABLE  no end record, fewer than 2 recorded points in time, or no time between them
# The samples and the covered time are counted from samples/sys.txt in the archive: the data wins
# over the end record in capture.env.
capture_quality() {
  local archive=$1
  local member env samples covered runtime reason summary actual warn="" status note

  member=$(tar -tzf "$archive" 2>/dev/null | grep '/meta/capture.env$' | head -1)
  env=""
  if [ -n "$member" ]; then
    env=$(tar -xzOf "$archive" "$member" 2>/dev/null)
  fi
  samples=$(printf '%s\n' "$env" | sed -n 's/^samples=//p' | tail -1)
  covered=$(printf '%s\n' "$env" | sed -n 's/^covered_s=//p' | tail -1)
  runtime=$(printf '%s\n' "$env" | sed -n 's/^runtime_s=//p' | tail -1)
  reason=$(printf '%s\n' "$env" | sed -n 's/^stop_reason=//p' | tail -1)
  summary=$(printf '%s\n' "$env" | sed -n 's/^summary=//p' | tail -1)

  # count the points in time actually in samples/sys.txt: "count covered_seconds"
  member=$(tar -tzf "$archive" 2>/dev/null | grep '/samples/sys.txt$' | head -1)
  actual=""
  if [ -n "$member" ]; then
    actual=$(tar -xzOf "$archive" "$member" 2>/dev/null | awk '
      $1 != last {
        n++
        last = $1
        if (first == "")
          first = $1
      }
      END { printf "%d %d", n, (last > first ? last - first : 0) + 0.5 }')
  fi
  if [ -z "$actual" ]; then
    samples=0
    covered=0
  elif [ "${actual% *}" != "$samples" ] || [ "${actual#* }" -lt "${covered:-0}" ] 2>/dev/null; then
    if [ -n "$samples" ]; then
      warn="capture.env says $samples samples / ${covered:-?} s, the data has ${actual% *} / ${actual#* } s"
    fi
    samples=${actual% *}
    covered=${actual#* }
  fi

  if [ -z "$reason" ]; then
    echo "UNUSABLE no end record in capture.env (capture cut off, or written by an older version)"
    return
  fi
  case "$samples$covered" in
    *[!0-9]*)
      echo "UNUSABLE end record not readable (samples=$samples covered_s=$covered)"
      return
      ;;
  esac

  note="$samples samples, $covered of ${DURATION} s covered (run ${runtime:-?} s)"
  if [ "$samples" -lt 2 ] || [ "$covered" -lt 1 ]; then
    echo "UNUSABLE $note: no measurement interval"
    return
  fi

  if [ "$reason" = complete ]; then
    status=OK
  elif [ "$reason" = signal ] && [ "$USERSTOP" = 1 ]; then
    status=STOPPED
    note="$note, stopped early on request"
  else
    status=PARTIAL
    note="$note, stopped early: $reason"
  fi
  if [ "$summary" != ok ]; then
    if [ "$status" = OK ]; then
      status=PARTIAL
    fi
    note="$note, node summary ${summary:-missing}"
  fi
  if [ -n "$warn" ]; then
    if [ "$status" = OK ]; then
      status=PARTIAL
    fi
    note="$note, $warn"
  fi
  echo "$status $note"
}

# pod_problem POD: print why the pod cannot run, "API" when the API did not answer (the caller
# counts those per pod), or nothing. Only NotFound means that the pod is gone.
pod_problem() {
  local st
  st=$(K -n "$NS" get pod "$1" \
         -o jsonpath='{.status.phase} {.status.containerStatuses[0].state.waiting.reason} {.status.reason}' 2>&1)
  if [ $? != 0 ]; then
    case "$st" in
      *NotFound*|*"not found"*) echo "pod not found" ;;
      *) echo API ;;
    esac
    return 0
  fi
  case "$st" in
    Failed*)
      echo "pod failed ($st)"
      ;;
    *ErrImagePull*|*ImagePullBackOff*|*InvalidImageName*|*CreateContainer*)
      echo "container cannot start ($st)"
      ;;
    Pending*)
      if [ $(( $(date +%s) - CSTART )) -gt 180 ]; then
        echo "pod still Pending after 3 min ($st)"
      fi
      ;;
  esac
}

# give_up_on NODE POD REASON: a node that will deliver nothing: record why, keep the pod's
# description and log for the archive
give_up_on() {
  local node=$1 pod=$2 why=$3
  say "$node: $why; saving pod details to nodes/$node.failed.txt"
  nstat "$node" FAILED "$why"
  {
    K -n "$NS" describe pod "$pod"
    echo
    K -n "$NS" logs "$pod" --tail=100
  } > "$CDIR/nodes/$node.failed.txt" 2>&1
  KEPT="$KEPT $node:$STAGE(if the pod started)"
  mark_done "$node"
}

# poll_nodes: the polling loop. Collects nodes as they finish, gives up on pods that cannot run,
# asks the nodes to pack early on a stop or at the deadline, and polls the Longhorn state.
poll_nodes() {
  local deadline=$((CSTART + DURATION + 600))
  local pn pod node why idx running asked=0 asked_at=0 lh_pid="" w
  local apierr=()     # consecutive API failures per pod, indexed by the pod's number

  while :; do
    running=0
    for pn in $PODS; do
      pod=${pn%%:*}
      node=${pn#*:}
      idx=${pod##*-}
      if node_done "$node"; then
        continue
      fi

      # finished: collect it
      if pod_exec "$pod" 60 test -f "/host$STAGE/DONE" >/dev/null 2>&1; then
        fetch_node "$pod" "$node"
        mark_done "$node"
        continue
      fi

      # not finished: is the pod still able to run?
      why=$(pod_problem "$pod")
      if [ "$why" = API ]; then
        apierr[idx]=$(( ${apierr[idx]:-0} + 1 ))
        why=""
        if [ "${apierr[idx]}" -ge 20 ]; then
          why="API did not answer for 20 polls in a row"
        fi
      elif [ -z "$why" ]; then
        apierr[idx]=0
      fi
      if [ -n "$why" ]; then
        give_up_on "$node" "$pod" "$why"
        continue
      fi
      running=$((running + 1))
    done

    if [ $running = 0 ]; then
      break
    fi

    # the deadline: ask the nodes to pack (this is not a user stop)
    if [ "$(date +%s)" -gt $deadline ] && [ "$STOPPING" = 0 ]; then
      say "timeout: $running node(s) not finished, asking them to pack what they have"
      STOPPING=1
    fi

    # stopping: send TERM to the node captures once
    if [ "$STOPPING" = 1 ] && [ $asked = 0 ]; then
      for pn in $PODS; do
        pod=${pn%%:*}
        node=${pn#*:}
        if ! node_done "$node"; then
          pod_exec "$pod" 60 sh -c 'kill -TERM $(cat /tmp/capture.pid)' >/dev/null 2>&1
        fi
      done
      asked=1
      asked_at=$(date +%s)
    fi

    # nodes that were asked to pack and did not within 5 minutes
    if [ $asked = 1 ] && [ $(( $(date +%s) - asked_at )) -gt 300 ]; then
      say "giving up on $running node(s) that did not pack within 5 min"
      for pn in $PODS; do
        node=${pn#*:}
        if ! node_done "$node"; then
          nstat "$node" FAILED "did not finish packing"
          KEPT="$KEPT $node:$STAGE"
        fi
      done
      break
    fi

    # Longhorn state, in the background
    if [ "$K8S" != no ] && { [ -z "$lh_pid" ] || ! kill -0 "$lh_pid" 2>/dev/null; }; then
      lh_poll "$CDIR/cluster/longhorn-state.txt" &
      lh_pid=$!
    fi

    # wait for the next poll; a stop request ends the wait early. HVPC_POLL: for tests only.
    w=0
    while [ $w -lt "${HVPC_POLL:-15}" ] && [ "$STOPPING" = "$asked" ]; do
      sleep 1
      w=$((w + 1))
    done
  done

  if [ -n "$lh_pid" ]; then
    wait "$lh_pid" 2>/dev/null
  fi
  rm -f "$CDIR"/nodes/.end-*
}

# node_status NODE: print "STATUS|detail", the last status recorded for the node
node_status() {
  awk -v n="$1" '
    $1 == n {
      s = $2
      $1 = ""
      $2 = ""
      d = $0
    }
    END {
      sub(/^ +/, "", d)
      if (s == "")
        print "FAILED|no result recorded"
      else
        print s "|" d
    }' "$CDIR/.status" 2>/dev/null
}

# write_result NODES: SUMMARY.txt and result.txt; sets RESULT (COMPLETE, PARTIAL, STOPPED EARLY or
# FAILED). The summaries are rebuilt first: a node whose summary cannot be rebuilt here is not
# counted as OK.
write_result() {
  local nodes=$1
  local body="$CDIR/.summary" bad n st detail nreq=0 nok=0 nusable=0

  cluster_summary "$CDIR" > "$body" 2>&1
  bad=$(awk '
    /^####################/ { node = $2; sub(/\.tar\.gz$/, "", node) }
    /^\(summary incomplete for this node\)|^\(cannot unpack|^\(no capture directory/ { print node }' "$body")
  for n in $bad; do
    if grep -q "^$n OK " "$CDIR/.status" 2>/dev/null; then
      nstat "$n" PARTIAL "archive verified, but its summary could not be rebuilt"
    fi
  done

  # every requested node gets a status
  for n in $nodes; do
    nreq=$((nreq + 1))
    st=$(node_status "$n")
    detail=${st#*|}
    st=${st%%|*}
    case "$st" in
      OK)
        nok=$((nok + 1))
        nusable=$((nusable + 1))
        ;;
      STOPPED|PARTIAL)
        nusable=$((nusable + 1))
        ;;
    esac
    printf '%-24s %-9s %s\n' "$n" "$st" "$detail"
  done > "$CDIR/.nodes"

  if [ $nusable = 0 ]; then
    RESULT=FAILED
  elif [ "$USERSTOP" = 1 ]; then
    RESULT="STOPPED EARLY"
  elif [ $nok -lt $nreq ]; then
    RESULT=PARTIAL
  else
    RESULT=COMPLETE
  fi

  {
    echo "hv-perfcapture $VERSION cluster capture $RUN"
    if [ "$STOPPING" = 1 ] && [ "$USERSTOP" = 0 ]; then
      echo "Capture result: $RESULT (nodes did not finish in time and were asked to pack)"
    else
      echo "Capture result: $RESULT"
    fi
    echo "Requested nodes: $nreq   complete: $nok   usable: $nusable"
    cat "$CDIR/.nodes"
    if [ -n "$CLEANUP_NOTE" ]; then
      echo "WARNING: $CLEANUP_NOTE"
    fi
    echo
  } > "$CDIR/result.txt"

  cat "$CDIR/result.txt" "$body" > "$CDIR/SUMMARY.txt"
  rm -f "$CDIR/.status" "$CDIR/.nodes" "$body"
}

# cluster_capture: the cluster mode. Returns 0 all nodes complete, 3 partial, 130 stopped early,
# 1 no usable node or the archive could not be written.
cluster_capture() {
  local self nodes img i n pod

  find_kubectl || die "kubectl cannot reach a cluster (set KUBECONFIG)"
  if [ ! -f "$0" ]; then
    die "cluster mode needs the script as a file (it is copied to the nodes); download it first instead of piping it"
  fi
  self=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")

  RUN="hvpc-$(date +%s)-$(rand4)"
  STAGE="/tmp/$RUN"
  if [ -z "$OUTBASE" ]; then
    OUTBASE=.
  fi
  CDIR="$OUTBASE/perfcapture-cluster-$(date -u +%Y%m%dT%H%M%SZ)-${RUN##*-}"
  if ! mkdir -p "$OUTBASE" || ! mkdir "$CDIR" || ! mkdir -p "$CDIR/nodes" "$CDIR/cluster"; then
    die "cannot write $OUTBASE"
  fi
  LOG="$CDIR/launcher.log"

  # the image: --image, or the one longhorn-manager already runs on every node
  img=$IMAGE
  if [ -z "$img" ]; then
    img=$(K -n longhorn-system get ds longhorn-manager -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)
  fi
  if [ -z "$img" ]; then
    die "no --image given and no longhorn-manager DaemonSet to borrow one from; pass --image with any image that has sh, cp, cat and chroot"
  fi

  # the nodes: --nodes, or every Ready node
  if [ -n "$NODES" ]; then
    nodes=$(echo "$NODES" | tr ',' ' ')
  else
    nodes=$(K get nodes --no-headers \
              -o custom-columns=N:.metadata.name,R:'.status.conditions[?(@.type=="Ready")].status' \
            | awk '$2 == "True" { print $1 }')
  fi
  if [ -z "$nodes" ]; then
    die "no Ready nodes"
  fi
  say "cluster capture $RUN: nodes: $(echo $nodes) image: $img, ${DURATION}s at ${INTERVAL}s -> $CDIR"

  # from here on, whatever exists is removed on any exit
  KEPT=""
  CLEANUP_NOTE=""
  STOPPING=0
  USERSTOP=0
  PODS=""
  trap cleanup EXIT
  trap on_stop INT TERM

  if [ "$K8S" != no ]; then
    k8s_snapshot "$CDIR/cluster/k8s"
  fi
  create_configmap "$self" || die "cannot create configmap $RUN in $NS"

  i=0
  for n in $nodes; do
    i=$((i + 1))
    pod="$RUN-$i"
    PODS="$PODS $pod:$n"
    if ! start_pod "$pod" "$n" "$img"; then
      say "cannot create a pod on $n, skipping it"
      nstat "$n" FAILED "capture pod could not be created"
      mark_done "$n"
    fi
  done
  CSTART=$(date +%s)
  say "pods created; capture ends about $(date -u -d @$((CSTART + DURATION + 20)) +%H:%M:%SZ 2>/dev/null || echo "in $((DURATION + 20))s"); Ctrl-C stops early and keeps what was captured"

  poll_nodes

  # end of the capture: names at the end, Prometheus, cleanup
  if [ "$K8S" != no ]; then
    k8s_snapshot "$CDIR/cluster/k8s-end"
  fi
  if [ "$PROM" != no ]; then
    prom_export "$CDIR/cluster/prometheus" "$(( CSTART - $(dur_s "$PROM_RANGE") ))" "$(date +%s)"
  fi
  cleanup
  trap - EXIT INT TERM

  write_result "$nodes"
  cat "$CDIR/result.txt" >&2

  pack_dir "$CDIR" || return 1
  case "$RESULT" in
    FAILED)
      say "ERROR: no usable node capture; the archive keeps what was collected, see result.txt"
      return 1
      ;;
    "STOPPED EARLY")
      return 130
      ;;
    PARTIAL)
      return 3
      ;;
  esac
  return 0
}

# ================================================================ 7. dispatch

# HVPC_SOURCE_ONLY=1: the tests source the script to call single functions; nothing runs
if [ "${HVPC_SOURCE_ONLY:-}" = 1 ]; then
  return 0 2>/dev/null || exit 0
fi

# outdir and redact are internal modes: the cluster pods use outdir to find the host's default
# output base, and tests/run.sh uses redact to check the command-line masking.
case "$MODE" in
  outdir)
    default_outbase
    ;;
  node)
    node_capture
    exit $?
    ;;
  cluster)
    cluster_capture
    exit $?
    ;;
  redact)
    awk "$REDACT_AWK"'{ print redact($0) }'
    ;;
  summarize)
    if [ -z "$SUMDIR" ]; then
      bad "usage: $PROG summarize DIR"
    fi
    if [ -d "$SUMDIR/nodes" ] && [ ! -d "$SUMDIR/samples" ]; then
      cluster_summary "$SUMDIR"
    else
      summarize "$SUMDIR"
    fi
    exit $?
    ;;
esac
