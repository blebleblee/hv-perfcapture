#!/usr/bin/env bash
# Regression tests for hv-perfcapture: argument handling, command-line masking, the summary
# calculations on synthetic captures, packing, and cluster mode against a kubectl test double
# (tests/mock/kubectl). Needs bash and awk only: no root, Kubernetes or Harvester.
#
#   tests/run.sh            run all tests
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
S="$HERE/../hv-perfcapture.sh"
W=$(mktemp -d "${TMPDIR:-/tmp}/hvpc-test.XXXXXXXX")
trap 'rm -rf -- "$W"' EXIT

pass=0
fail=0

# check NAME COMMAND...: one test; passes when COMMAND succeeds
check() {
  local name=$1
  shift
  if "$@"; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name"
  fi
}

# rc_is CODE COMMAND...: does COMMAND exit with CODE?
rc_is() {
  local want=$1
  shift
  "$@" >/dev/null 2>&1
  [ $? = "$want" ]
}

# contains TEXT PATTERN / lacks TEXT PATTERN: grep -E on a string
contains() {
  printf '%s\n' "$1" | grep -qE -- "$2"
}
lacks() {
  ! printf '%s\n' "$1" | grep -qE -- "$2"
}

# source_script: load the script's functions into this (sub)shell without running a mode
source_script() {
  export HVPC_SOURCE_ONLY=1
  set --
  # shellcheck source=/dev/null
  . "$S"
}

# make_capture DIR: a 60 s node capture with 13 samples at 5 s on host "testhost", one disk (sda)
# and one NIC (eth0) in a bond. The disk reads 204800 sectors (100 MiB), all between t=25 and
# t=30, so across the first timeline bucket edge.
make_capture() {
  local d=$1 i t rs ct rb
  mkdir -p "$d/samples" "$d/meta/k8s"
  printf 'version=test\nhost=testhost\ninterval=5\nduration=60\npagesize=4096\nclk_tck=100\n' > "$d/meta/capture.env"
  printf 'eth0 1 bond0\nbond0 0 -\nlo 0 -\n' > "$d/meta/net-ifaces.txt"

  : > "$d/samples/sys.txt"
  for i in $(seq 0 12); do
    t=$((1000 + i * 5))
    rs=0
    if [ $i -ge 6 ]; then
      rs=204800
    fi
    ct=$((i * 400))
    {
      echo "$t.000000 /proc/stat cpu $ct 0 $ct $((i * 3000)) $((i * 100)) 0 0 $((i * 10)) 0 0"
      echo "$t.000000 /proc/stat procs_running 2"
      echo "$t.000000 /proc/stat procs_blocked 0"
      echo "$t.000000 /proc/diskstats 8 0 sda $((rs / 256)) 0 $rs $((rs / 256)) 0 0 0 0 0 $((rs / 50)) 0"
      echo "$t.000000 /proc/loadavg 0.50 0.40 0.30 1/200 999"
      echo "$t.000000 /proc/vmstat workingset_refault_file $((i * 100))"
      echo "$t.000000 /proc/net/dev   eth0: $((i * 1048576)) 10 0 0 0 0 0 0 $((i * 2097152)) 10 0 0 0 0 0 0"
      echo "$t.000000 /proc/net/dev  bond0: $((i * 1048576)) 10 0 0 0 0 0 0 $((i * 2097152)) 10 0 0 0 0 0 0"
    } >> "$d/samples/sys.txt"
  done

  # pid 100 is first a VM's qemu, then (with another start time) an unrelated process: a reused pid
  : > "$d/samples/procs.txt"
  for i in $(seq 0 5); do
    echo "$((1000 + i * 5)).0 100:11 qemu-system-x86 $((i * 100)) 0 0 0 $((i * 1048576)) 0" >> "$d/samples/procs.txt"
  done
  for i in $(seq 7 12); do
    echo "$((1000 + i * 5)).0 100:99 sleep $i 0 0 0 0 0" >> "$d/samples/procs.txt"
  done
  {
    echo "1000.0 100:11 /usr/bin/qemu-system-x86_64 -name guest=default_vm-a,debug-threads=on"
    echo "1035.0 100:99 sleep 3600"
  } > "$d/samples/cmdlines.txt"

  # a cgroup that is recreated half way: its counters start again from zero
  : > "$d/samples/cgroups.txt"
  for i in $(seq 0 12); do
    t=$((1000 + i * 5))
    rb=$((i * 1048576))
    if [ $i -ge 7 ]; then
      rb=$(((i - 7) * 1048576))
    fi
    echo "$t.0 /kubepods.slice/kubepods-podaaaa_bbbb.slice $rb 0 0 0 104857600 134217728 0 0 0 0 0 $((i * 100000)) 0 $((i * 10)) 0" \
      >> "$d/samples/cgroups.txt"
  done
}

# ================================================================== arguments

check "--version exits 0"               rc_is 0 bash "$S" --version
check "-d not a number -> 2"            rc_is 2 bash "$S" node -d ten
check "-d without a value -> 2"         rc_is 2 bash "$S" node -d
check "--prom-step 0 -> 2"              rc_is 2 bash "$S" node --prom-step 0
check "--prom-range 6x -> 2"            rc_is 2 bash "$S" node --prom-range 6x
check "-i larger than -d -> 2"          rc_is 2 bash "$S" node -d 5 -i 10
check "unknown option -> 2"             rc_is 2 bash "$S" node --frobnicate
check "summarize without dir -> 2"      rc_is 2 bash "$S" summarize
check "summarize of a non-capture -> 1" rc_is 1 bash "$S" summarize "$W"

# ================================================================== command-line masking

# space-separated input (redact mode, older data)
red=$(printf '%s\n' \
        'app --password hunter2 --user bob' \
        'app --db-pass=s3cr3t x' \
        'curl https://alice:pw123@example.com/x' \
        'app --token abc --api-key=zzz' \
        'app --auth-file /x' \
      | bash "$S" redact)
for secret in hunter2 s3cr3t pw123 abc zzz; do
  check "masked: $secret" lacks "$red" "$secret"
done
check "masking keeps ordinary args" contains "$red" "--user bob"

# The collection path separates arguments with \001 (from the NULs of /proc/<pid>/cmdline), so an
# argument with spaces stays one argument.
red2=$(printf 'app\001--password\001two words\001--db-pass=three word secret\001--name\001keep me\001\n' | bash "$S" redact)
check "multi-word secret, separate form: masked whole" lacks "$red2" "two|words"
check "multi-word secret, equals form: masked whole"   lacks "$red2" "three|word secret"
check "multi-word ordinary argument kept and quoted"   contains "$red2" "--name 'keep me'"

red3=$(printf 'sh\001-c\001app --password two words\001\n' | bash "$S" redact)
check "embedded command with a secret-like option: masked as a whole" lacks "$red3" "two|words"

# Linux only: the real collection path, from /proc/<pid>/cmdline to cmdlines.txt.
# The "; :" keeps bash from replacing itself with sleep, so the arguments stay visible.
if [ -r /proc/self/cmdline ]; then
  bash -c 'sleep 20; :' hvpc-test --password "two words" &
  sp=$!
  sleep 0.3
  out=$(
    source_script
    SDIR="$W/rc"
    mkdir -p "$SDIR"
    : > "$SDIR/cmdlines.txt"
    echo "$sp:1" > "$SDIR/.keys"
    record_cmdlines 1.0
    cat "$SDIR/cmdlines.txt"
  )
  kill $sp 2>/dev/null
  check "collection path: process named, multi-word secret masked" \
    bash -c 'printf "%s" "$1" | grep -q "password \*\*\*" && ! printf "%s" "$1" | grep -q words' _ "$out"
fi

# ================================================================== summary calculations

C="$W/cap one"          # a path with a space, on purpose
make_capture "$C"
out=$(bash "$S" summarize "$C" 2>"$W/err")
rc=$?
check "summary of a path with spaces exits 0" [ $rc = 0 ]
check "summary has no awk errors" [ ! -s "$W/err" ]

# Disk table: 100 MiB over 60 s = 1.67 MiB/s. Timeline: the sum of rate * 30 s over the buckets
# must give the 100 MiB back.
dt_avg=$(printf '%s\n' "$out" | awk '$1 == "sda" { print $2 }')
tl=$(printf '%s\n' "$out" | awk '
  /^== Timeline/              { f = 1; next }
  f && /^ +[0-9]+ [0-9:]+ /   { s += $7 * 30 }
  f && /^busy%/               { exit }
  END                         { printf "%.1f", s }')
check "disk table average 1.7 MiB/s (got $dt_avg)" [ "$dt_avg" = 1.7 ]
check "timeline accounts for the 100 MiB of disk reads, within rounding (got $tl)" \
  awk -v x="$tl" 'BEGIN { exit !(x > 95 && x < 105) }'

nrx=$(printf '%s\n' "$out" | awk '/^== Timeline/ { f = 1; next } f && /^ +0 / { print $10; exit }')
check "timeline counts the bond member only, not bond + member (rx $nrx MiB/s)" [ "$nrx" = 0.2 ]
check "network table shows membership" contains "$out" "eth0 .* nic in bond0"

check "reused pid: VM named once" [ "$(printf '%s\n' "$out" | grep -c '^default/vm-a ')" = 1 ]
check "reused pid: the later process is not called a VM" lacks "$out" "^ *100 +sleep .*VM "

cgr=$(printf '%s\n' "$out" | awk '/^== cgroups: where/ { f = 1; next } f && /pod:aaaa_bbb/ { print $2; exit }')
check "recreated cgroup: no negative rate (rMiB/s $cgr)" \
  awk -v x="${cgr:-x}" 'BEGIN { exit !(x + 0 >= 0 && x != "x") }'

# A capture with a single point in time has no interval: no rates, and the summary must say so
# with exit 1.
O="$W/one"
mkdir -p "$O/samples" "$O/meta"
printf 'host=x\ninterval=5\n' > "$O/meta/capture.env"
grep '^1000\.000000 ' "$C/samples/sys.txt" > "$O/samples/sys.txt"
check "single sample: summary exits 1" rc_is 1 bash "$S" summarize "$O"

# ================================================================== packing

# When the archive cannot be written, the capture directory stays and the result is a failure.
# A tar test double writes half an archive and fails; unlike a read-only directory, this works
# the same as root.
TD="$W/tardouble"
mkdir -p "$TD"
cat > "$TD/tar" <<'EOF'
#!/bin/sh
for a; do
  case "$a" in *.tar.gz) printf partial > "$a" ;; esac
done
echo "No space left on device" >&2
exit 2
EOF
chmod +x "$TD/tar"

P="$W/pk"
mkdir -p "$P/perfcapture-x/samples"
echo data > "$P/perfcapture-x/samples/sys.txt"
(
  source_script
  PATH="$TD:$PATH"
  pack_dir "$P/perfcapture-x"
) >/dev/null 2>&1
rc=$?
check "failed packing returns non-zero (rc $rc)" [ $rc != 0 ]
check "failed packing keeps the capture directory" [ -s "$P/perfcapture-x/samples/sys.txt" ]
check "failed packing leaves no broken archive" [ ! -e "$P/perfcapture-x.tar.gz" ]

# ================================================================== offline cluster summary

CL="$W/perfcapture-cluster-test"
mkdir -p "$CL/nodes" "$CL/cluster"
mv "$C" "$W/perfcapture-testhost-1"
tar -C "$W" -czf "$CL/nodes/testhost.tar.gz" perfcapture-testhost-1
printf 'hv-perfcapture test cluster capture\nCapture result: COMPLETE\n\n' > "$CL/result.txt"
cs=$(bash "$S" summarize "$CL" 2>&1)
rc=$?
check "cluster summary rebuilt offline (rc $rc)" [ $rc = 0 ]
check "cluster summary contains the node" contains "$cs" "#### testhost.tar.gz"

mkdir -p "$W/emptycluster/nodes"
check "offline cluster summary with no node archives exits 1" rc_is 1 bash "$S" summarize "$W/emptycluster"

mkdir -p "$W/badcluster/nodes"
echo "not a tarball" | gzip > "$W/badcluster/nodes/n1.tar.gz"
check "offline cluster summary with a damaged archive exits 1" rc_is 1 bash "$S" summarize "$W/badcluster"

# ================================================================== cluster mode, kubectl test double

M="$W/mock"
mkdir -p "$M"
export MOCK_DIR="$M" MOCK_LOG="$M/calls"

# the launcher runs from a directory with a space in its name
SP="$W/dir with space"
mkdir -p "$SP"
cp "$S" "$SP/hv-perfcapture.sh"

# mockrun NAME: a 5 s cluster capture against the test double; output in $M/NAME.out
mockrun() {
  (
    cd "$W" &&
    PATH="$HERE/mock:$PATH" KUBECONFIG=/dev/null HVPC_POLL=0 \
      bash "$SP/hv-perfcapture.sh" cluster -d 5 -i 5 --no-k8s --no-prom -o "$W/out-$1"
  ) > "$M/$1.out" 2>&1
}

# ---- no pod can be created
: > "$MOCK_LOG"
MOCK_SCENARIO=podfail mockrun podfail
rc=$?
check "no pod could start: cluster mode exits 1 (rc $rc)" [ $rc = 1 ]
check "script path with a space reaches kubectl as one argument" \
  grep -qx -- "--from-file=hv-perfcapture.sh=/.*/dir with space/hv-perfcapture.sh" "$MOCK_LOG"
check "ConfigMap is created with its label" grep -qx 'hv-perfcapture=hvpc-[0-9]*-[0-9a-f]*' "$MOCK_LOG"
check "cleanup deletes the ConfigMap by name" \
  bash -c 'grep -A2 -x delete "$1" | grep -q "^configmap/hvpc-"' _ "$MOCK_LOG"
check "result says FAILED" grep -q "Capture result: FAILED" "$M/podfail.out"

# ---- the API stops answering for one pod; the other finishes but its transfer is truncated
rm -f "$M"/count.*
: > "$MOCK_LOG"
MOCK_SCENARIO=api MOCK_GETFAIL=1 mockrun api
rc=$?
check "API errors and a bad transfer: exit 1 (rc $rc)" [ $rc = 1 ]
check "pod with a dead API is given up after 20 polls" \
  grep -q "^n1 .*FAILED .*API did not answer for 20 polls" "$M/api.out"
check "another pod's good answers don't reset that count; n2 fails on transfer only" \
  grep -q "^n2 .*FAILED .*transfer failed" "$M/api.out"
members=$(tar -tzf "$(ls "$W"/out-api/*.tar.gz | head -1)" 2>/dev/null)
check "a truncated transfer: the node log is kept" contains "$members" "/nodes/n2.log$"
check "a truncated transfer: no partial node archive in the result" lacks "$members" "/nodes/n2.tar.gz$"
check "cleanup that cannot be checked is reported" grep -q "cleanup NOT VERIFIED" "$M/api.out"

# ---- complete transfers of real node archives: the terminal result, the exit code, result.txt
# and SUMMARY.txt together

# mkarch NAME END_RECORD [one]: a node archive from the fixture, with END_RECORD appended to its
# capture.env; "one" keeps a single point in time. Prints the archive path.
mkarch() {
  local d="$W/arch-$1/perfcapture-n-1"
  rm -rf "$W/arch-$1"
  make_capture "$d"
  if [ "${3:-}" = one ]; then
    grep '^1000\.000000 ' "$d/samples/sys.txt" > "$d/x"
    mv "$d/x" "$d/samples/sys.txt"
  fi
  printf '%b' "$2" >> "$d/meta/capture.env"
  tar -C "$W/arch-$1" -czf "$W/arch-$1.tar.gz" perfcapture-n-1
  echo "$W/arch-$1.tar.gz"
}

# xrun NAME END_RECORD [one]: a cluster capture whose nodes all deliver that archive; prints the
# exit code
xrun() {
  export MOCK_ARCHIVE
  MOCK_ARCHIVE=$(mkarch "$1" "$2" "${3:-}")
  : > "$MOCK_LOG"
  MOCK_SCENARIO=transfer mockrun "$1"
  echo $?
}

# archive_file NAME FILE: a file from the cluster archive of run NAME
archive_file() {
  local a
  a=$(ls "$W"/out-"$1"/*.tar.gz | head -1)
  tar -xzOf "$a" "$(tar -tzf "$a" | grep "/$2\$")"
}

end_ok='samples=13\ncovered_s=60\nruntime_s=70\nstop_reason=complete\nsummary=ok\n'

rc=$(xrun good "$end_ok")
check "good transfer: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "good transfer: terminal says COMPLETE" grep -q "^Capture result: COMPLETE" "$M/good.out"
R=$(archive_file good result.txt)
SM=$(archive_file good SUMMARY.txt)
check "good transfer: result.txt says COMPLETE" contains "$R" "COMPLETE"
check "good transfer: result.txt has both nodes OK" [ "$(printf '%s\n' "$R" | grep -c '^n[12] .* OK ')" = 2 ]
check "good transfer: SUMMARY.txt starts with the result" contains "$(printf '%s\n' "$SM" | head -2)" "Capture result: COMPLETE"
check "good transfer: SUMMARY.txt has both nodes" [ "$(printf '%s\n' "$SM" | grep -c '^####* n[12].tar.gz')" = 2 ]

rc=$(xrun one "$(printf '%s' "$end_ok" | sed 's/samples=13/samples=2/')" one)
check "one point in time despite samples=2: exit 1 (rc $rc)" [ "$rc" = 1 ]
check "one point in time: result FAILED" grep -q "^Capture result: FAILED" "$M/one.out"
check "one point in time: node UNUSABLE (data counted, not the record)" grep -q "^n1 .*UNUSABLE" "$M/one.out"
check "one point in time: the archive is kept" bash -c 'ls "$1"/out-one/*.tar.gz >/dev/null 2>&1' _ "$W"

rc=$(xrun one2 'samples=1\ncovered_s=0\nruntime_s=9\nstop_reason=complete\nsummary=failed\n' one)
check "samples=1: exit 1 (rc $rc)" [ "$rc" = 1 ]
check "samples=1: FAILED, node UNUSABLE" bash -c 'grep -q "^Capture result: FAILED" "$1" && grep -q "UNUSABLE" "$1"' _ "$M/one2.out"

rc=$(xrun noend '')
check "no end record: exit 1 (rc $rc)" [ "$rc" = 1 ]
check "no end record: node UNUSABLE" grep -q "UNUSABLE .*no end record" "$M/noend.out"

rc=$(xrun sumfail "$(printf '%s' "$end_ok" | sed 's/summary=ok/summary=failed/')")
check "node summary failed: exit 3 (rc $rc)" [ "$rc" = 3 ]
check "node summary failed: PARTIAL" grep -q "^Capture result: PARTIAL" "$M/sumfail.out"

echo
echo "$pass passed, $fail failed"
[ $fail = 0 ]
