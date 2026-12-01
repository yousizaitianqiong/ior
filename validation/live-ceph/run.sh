#!/usr/bin/env bash
set -euo pipefail
umask 077
results="$PWD/results"
private=$(mktemp -d "$RUNNER_TEMP/ior-ceph.XXXXXXXX")
config="$private/ceph.conf"
ceph=(sudo /snap/bin/microceph.ceph)

# The runner is disposable. Allocate storage in loop files only.
timeout 210s sudo snap install microceph --channel=squid/stable > "$results/snap-install.log" 2>&1
sudo snap refresh --hold microceph >> "$results/snap-install.log" 2>&1
snap list microceph > "$results/snap.txt"
timeout 45s sudo /snap/bin/microceph cluster bootstrap > "$results/bootstrap-ceph.log" 2>&1
timeout 120s sudo /snap/bin/microceph disk add loop,2G,3 > "$results/osds.log" 2>&1
sudo /snap/bin/microceph status > "$results/microceph-status.txt" 2>&1
"${ceph[@]}" --version > "$results/ceph-version.txt"
timeout 40s "${ceph[@]}" osd pool create ior-pr562-live 8 8 replicated > "$results/pool.log" 2>&1
timeout 30s "${ceph[@]}" osd pool application enable ior-pr562-live ior >> "$results/pool.log" 2>&1

ready=0
for attempt in {1..25}; do
    if timeout 6s "${ceph[@]}" status -f json > "$results/ceph-status.json" 2>> "$results/ceph-status.log" && \
        python3 - "$results/ceph-status.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as source:
    state = json.load(source)
osds = state['osdmap']
groups = state['pgmap']['pgs_by_state']
active_clean = all({'active', 'clean'} <= set(g['state_name'].split('+')) for g in groups)
if not (osds['num_up_osds'] == osds['num_in_osds'] == 3 and groups and active_clean):
    sys.exit(1)
PY
    then
        ready=1
        break
    fi
    sleep 2
done
if [[ $ready != 1 ]]; then
    printf '%s\n' 'The three-OSD test cluster did not reach active+clean.' >&2
    exit 1
fi

# Save the ephemeral client key only in the private runner directory.
timeout 25s "${ceph[@]}" auth get-or-create client.iorprobe mon 'allow r' osd 'allow rw pool=ior-pr562-live' \
    > "$private/ceph.client.iorprobe.keyring" 2> "$results/auth-errors.log"
timeout 25s "${ceph[@]}" config generate-minimal-conf > "$config" 2> "$results/config-client-errors.log"
printf '\n[client.iorprobe]\nkeyring = %s\n' "$private/ceph.client.iorprobe.keyring" >> "$config"
test -s "$private/ceph.client.iorprobe.keyring"
test -s "$config"
{
    command -v rados
    readlink -f "$(command -v rados)"
    snap aliases microceph || true
    dpkg-query -S /usr/bin/rados
    stat -c '%a %U %s %n' "$private" "$config" "$private/ceph.client.iorprobe.keyring"
} > "$results/rados-selection.txt"
path_exit=0
timeout 12s rados --id iorprobe --conf "$config" -p ior-pr562-live ls \
    > "$results/path-rados-pool.txt" 2> "$results/path-rados-errors.log" || path_exit=$?
printf '%s\n' "$path_exit" > "$results/path-rados-exit.txt"
/usr/bin/rados --version > "$results/rados-version.txt"
timeout 20s /usr/bin/rados --id iorprobe --conf "$config" -p ior-pr562-live ls > "$results/empty-pool.txt" 2> "$results/empty-pool-errors.log"
test ! -s "$results/empty-pool.txt"
mkdir "$results/objects"
python3 -I -B validation/live-ceph/compare.py "$RUNNER_TEMP/rank-results" "$RUNNER_TEMP/ior-build/src/ior" \
    "$config" "$results/objects" | tee "$results/comparison.log"
