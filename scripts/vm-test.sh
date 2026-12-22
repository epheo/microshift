#!/bin/bash
# The canonical acceptance test: turn the bootc image into a qcow2 disk with
# bootc-image-builder, boot it as a real VM under QEMU/KVM, and assert the
# distribution's opinions on a genuine boot — bootloader, ostree deployment,
# systemd boot order, and greenboot actually gating the boot. This is what
# `make smoke` (privileged container, fast local iteration) cannot validate.
# The opinion assertions are functional, not existence checks: a PVC is
# provisioned and written, an OVN-K layer2 secondary network is attached,
# a MultiNetworkPolicy cuts a pod off that network and its removal restores
# it, an AdminNetworkPolicy does the same on the cluster network, an
# EgressFirewall cuts one namespace off a node address, AdminNetworkPolicy
# networks and nodes peers do too, a NetworkPolicy overrides a
# BaselineAdminNetworkPolicy Deny, Multus refuses a pod another namespace's
# NAD, primary ClusterUserDefinedNetworks isolate their namespaces while
# kubelet probes still reach them and an IPAMClaim keeps a pod's address,
# the apiserver takes JWTs from an issuer named in
# apiServer.authenticationConfig, the
# embedded portail image is started with pull policy Never, the API
# accepts TCPRoute and UDPRoute objects, portail on 443 terminates HTTPS
# for a wildcard and passes one exact name through by SNI behind the
# node IP the LoadBalancer controller gives it, RBAC answers as OpenShift's
# does for signed-in users and the stock project roles (src/rbac), and
# amorce's console holds tty1 and serves SSH on 2222.
# The fresh-install VM runs with zero egress (restrict=on): going GREEN
# proves the air-gapped first boot the embedded payload exists for.
#
# With UPGRADE_FROM set, the same suite runs on an upgraded system instead
# of a fresh install: boot a qcow2 built from the previously published
# image, bootc switch to the freshly built candidate (served from a
# throwaway local registry over the QEMU user network), reboot, then
# assert. This is the path every existing install takes on a publish;
# switch to a local ref stands in for the bootc upgrade users run, because
# the candidate is by definition not on ghcr yet. A missing UPGRADE_FROM
# fails the run; set UPGRADE_ALLOW_MISSING=1 to skip instead (first
# release, forks).
#
# With ROLLBACK=1 as well, the candidate first goes red on purpose: greenboot
# must roll it back and MicroShift must restore the previous release's data
# (an older binary refuses data a newer minor migrated). Then the candidate
# is installed again and the suite runs on it as usual.
#
# Requires root-capable podman (bootc-image-builder is a privileged container
# reading the root containers-storage) and qemu-system-x86_64, or QEMU_IMAGE
# (scripts/lib-qemu.sh). Uses KVM when
# /dev/kvm exists, falls back to TCG (slow) otherwise. Upgrade mode also
# needs jq on the host.
#
# Usage: DIST_IMAGE=epheo-microshift ./scripts/vm-test.sh
#        UPGRADE_FROM=ghcr.io/epheo/microshift:latest ./scripts/vm-test.sh
set -euo pipefail

DIST_IMAGE="${DIST_IMAGE:-epheo-microshift}"
UPGRADE_FROM="${UPGRADE_FROM:-}"
UPGRADE_ALLOW_MISSING="${UPGRADE_ALLOW_MISSING:-}"
ROLLBACK="${ROLLBACK:-}"
USHIFT_GITREF="${USHIFT_GITREF:-$(sed -n 's/^USHIFT_GITREF=//p' "$(dirname "$0")/../versions.env")}"
. "$(dirname "$0")/lib-diag.sh"
. "$(dirname "$0")/lib-settle.sh"
. "$(dirname "$0")/lib-qemu.sh"
WORKDIR="${WORKDIR:-/tmp/epheo-microshift-vm${UPGRADE_FROM:+-upgrade}}"
SSH_PORT="${SSH_PORT:-2222}"
# A host port forwarded to a fixed NodePort, to reach a Service from outside
# the node.
NODEPORT_FWD="${NODEPORT_FWD:-30480}"
# A host port forwarded to the node's 443, where a Gateway's LoadBalancer
# Service answers.
GATEWAY_FWD="${GATEWAY_FWD:-30443}"
VM_MEM="${VM_MEM:-8192}"
BIB_IMAGE="${BIB_IMAGE:-quay.io/centos-bootc/bootc-image-builder:latest}"
REGISTRY_IMAGE="${REGISTRY_IMAGE:-quay.io/libpod/registry:2.8}"
REG_PORT="${REG_PORT:-5000}"
REG_NAME=epheo-microshift-upgrade-registry
# 10.0.2.2 is the QEMU user-network alias for the host loopback.
CANDIDATE_REF="10.0.2.2:${REG_PORT}/epheo-microshift:candidate"
VG_NAME="myvg1" # the VG microshift-r-drbd-default-pool turns into a Pool
FORCE_RED_CHECK=/etc/greenboot/check/required.d/99_vm_test_force_red.sh
FORCE_RED_TRIGGER=/var/vm-test-force-red

log() { echo "--- $*"; }

QEMU_PID=""
cleanup() {
    rc=$?
    # Collect in-VM state while the guest is still reachable, before killing it.
    if [ ${rc} -ne 0 ]; then
        log "FAILED (rc=${rc}); collecting diagnostics"
        dump_diag || true
    fi
    [ -n "${QEMU_PID}" ] && sudo kill "${QEMU_PID}" 2>/dev/null || true
    [ -n "${UPGRADE_FROM}" ] && sudo podman rm -f "${REG_NAME}" 2>/dev/null || true
    if [ ${rc} -ne 0 ]; then
        log "last 60 lines of VM console:"
        sudo tail -60 "${WORKDIR}/console.log" 2>/dev/null || true
    fi
    exit ${rc}
}
trap cleanup EXIT

# ssh adds a remote shell evaluation layer that strips quoting from args
# (e.g. the backslash in a kubectl jsonpath) — re-quote every arg with
# printf %q so commands run remotely exactly as written here.
vssh() {
    ssh -p "${SSH_PORT}" -i "${WORKDIR}/id" \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=5 -o LogLevel=ERROR \
        root@127.0.0.1 "$(printf '%q ' "$@")"
}

KCFG=/var/lib/microshift/resources/kubeadmin/kubeconfig
koc() { vssh oc --kubeconfig "${KCFG}" "$@"; }

# A NotReady node, or a microshift.service that never comes up, is usually an
# OVS/OVN-K, crio or SELinux failure, none of which reach the serial console
# (they log to journald). Write the full state to a file the workflow uploads
# as an artifact, and tail it to the job log for quick triage.
# All best-effort: the guest may be half-up, so nothing here may fail cleanup.
dump_diag() {
    local ns=openshift-ovn-kubernetes
    local out="${WORKDIR}/diag.log"
    {
        echo "### journalctl -u microshift (this boot) ###"
        vssh journalctl -u microshift --no-pager -b 2>&1
        echo "### journalctl -u crio (this boot) ###"
        vssh journalctl -u crio --no-pager -b 2>&1
        echo "### nodes ###"; koc get nodes -o wide 2>&1
        echo "### pods -A ###"; koc get pods -A -o wide 2>&1
        echo "### ${ns} describe ###"; koc -n "${ns}" describe pods 2>&1
        echo "### ${ns} logs ###"
        for p in $(koc -n "${ns}" get pods -o name 2>/dev/null); do
            echo "--- ${p} ---"
            koc -n "${ns}" logs "${p}" --all-containers --prefix --tail=300 2>&1
        done
        diag_ovs_journals vssh

        # Everything below stays short, and the highest-signal sections come
        # last: the tail printed to the job log has to name the cause without
        # anyone opening the artifact.
        echo "### bootc status ###"; vssh bootc status 2>&1
        echo "### ovs-vsctl show ###"; vssh ovs-vsctl --timeout=5 show 2>&1
        echo "### ip -br addr ###"; vssh ip -br addr 2>&1
        echo "### failed units ###"
        vssh systemctl list-units --failed --no-pager 2>&1
        # Bounded repeat of crio's errors: the full crio journal above sits
        # under five uncapped unit journals, far out of the tail's reach, and
        # crio-only failures (the policy.json pull break) must still show in
        # the job log.
        echo "### crio errors (this boot, last 40) ###"
        vssh sh -c 'journalctl -u crio --no-pager -b | grep -E "level=(error|fatal)" | tail -40' 2>&1
        diag_selinux vssh 30
    } > "${out}" 2>&1 || true
    log "diagnostics written to ${out} (uploaded as an artifact); tail:"
    tail -n 200 "${out}" 2>/dev/null || true
}

# wait_for SECONDS WHAT CMD...: run CMD every 5s until it succeeds.
wait_for() {
    local secs=$1 what=$2
    shift 2
    log "waiting for ${what} (up to $((secs / 60))m)"
    for _ in $(seq $((secs / 5))); do
        "$@" 2>/dev/null && return 0
        sleep 5
    done
    echo "ERROR: no ${what} after $((secs / 60))m" >&2
    return 1
}

node_ready() { koc get node | grep -q ' Ready '; }
wait_microshift() {
    wait_for 300 "active microshift.service" vssh systemctl is-active -q microshift.service
    wait_for 300 "Ready node" node_ready
}

# Precise: after a greenboot rollback the candidate ref still appears in the
# deployment list, so a substring grep over the whole status passes wrongly.
booted_image() { vssh bootc status --json | jq -r '.status.booted.image.image.image'; }

# The log phrasing differs between greenboot implementations (bash: "Boot
# Status is GREEN"; the CS10 Rust rewrite: "greenboot health-check passed").
# -b: with a persistent journal a pre-upgrade GREEN would satisfy the grep.
greenboot_green() {
    vssh journalctl -b -u greenboot-healthcheck --no-pager \
        | grep -qiE 'Status is GREEN|health-check passed'
}

# wait_pod_running POD [NAMESPACE]
wait_pod_running() {
    local pod=$1 ns=${2:-default} phase=""
    for _ in $(seq 60); do
        phase="$(koc -n "${ns}" get pod "${pod}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        [ "${phase}" = "Running" ] && return 0
        sleep 5
    done
    echo "ERROR: pod ${ns}/${pod} never became Running (phase=${phase})" >&2
    koc -n "${ns}" describe pod "${pod}" >&2 || true
    return 1
}

# --- 1. Prepare the workdir, ssh key and builder config ----------------------
sudo rm -rf "${WORKDIR}"
mkdir -p "${WORKDIR}/output"
ssh-keygen -q -t ed25519 -N '' -f "${WORKDIR}/id"
cat > "${WORKDIR}/config.toml" <<EOF
[[customizations.user]]
name = "root"
key = "$(cat "${WORKDIR}/id.pub")"
EOF

if [ -n "${UPGRADE_FROM}" ]; then
cat >> "${WORKDIR}/config.toml" <<EOF

# Upgrade mode only: let bootc switch pull the candidate from the host over
# plain HTTP, and leave headroom for a second full deployment in the ostree
# repo plus the runtime image cache.
[[customizations.files]]
path = "/etc/containers/registries.conf.d/900-upgrade-test.conf"
data = "[[registry]]\nlocation = \"10.0.2.2:${REG_PORT}\"\ninsecure = true\n"

[[customizations.filesystem]]
mountpoint = "/"
minsize = "20 GiB"
EOF
fi

# --- 2. Make the image available to rootful podman ---------------------------
if podman image exists "${DIST_IMAGE}" 2>/dev/null; then
    rootless_id="$(podman image inspect --format '{{.Id}}' "${DIST_IMAGE}")"
    rootful_id="$(sudo podman image inspect --format '{{.Id}}' "${DIST_IMAGE}" 2>/dev/null || true)"
    if [ "${rootless_id}" != "${rootful_id}" ]; then
        log "copying ${DIST_IMAGE} from the user image store to the root store"
        podman save "${DIST_IMAGE}" | sudo podman load
    fi
elif ! sudo podman image exists "${DIST_IMAGE}"; then
    echo "ERROR: image '${DIST_IMAGE}' not found (run 'make image' first)" >&2
    exit 1
fi

# --- 2b. Upgrade mode: fetch the previous release, serve the candidate -------
SRC_IMAGE="localhost/${DIST_IMAGE}:latest"
if [ -n "${UPGRADE_FROM}" ]; then
    log "pulling the previous release ${UPGRADE_FROM}"
    pull_err="${WORKDIR}/pull-err.txt"
    if ! sudo podman pull -q "${UPGRADE_FROM}" 2> "${pull_err}"; then
        cat "${pull_err}" >&2
        # ghcr answers denied for a missing package too, which an outage or an
        # auth regression also produces: skipping is opt-in, or a broken
        # registry would silently drop the upgrade gate and still publish.
        if [ -n "${UPGRADE_ALLOW_MISSING}" ] && \
                grep -qiE 'manifest unknown|name unknown|not found|denied' "${pull_err}"; then
            log "SKIPPED: nothing published at ${UPGRADE_FROM} to upgrade from"
            exit 0
        fi
        echo "ERROR: could not pull ${UPGRADE_FROM}" >&2
        exit 1
    fi
    SRC_IMAGE="${UPGRADE_FROM}"

    log "serving the candidate at ${CANDIDATE_REF} for bootc switch"
    sudo podman rm -f "${REG_NAME}" 2>/dev/null || true
    sudo podman run -d --name "${REG_NAME}" \
        -p "127.0.0.1:${REG_PORT}:5000" "${REGISTRY_IMAGE}" >/dev/null
    sudo podman tag "${DIST_IMAGE}" "localhost:${REG_PORT}/epheo-microshift:candidate"
    for i in $(seq 5); do
        if sudo podman push -q --tls-verify=false \
                "localhost:${REG_PORT}/epheo-microshift:candidate"; then break; fi
        if [ "${i}" = "5" ]; then
            echo "ERROR: could not push the candidate to the local registry" >&2
            exit 1
        fi
        sleep 2
    done
fi

# --- 3. Build the qcow2 with bootc-image-builder ------------------------------
log "building qcow2 from ${SRC_IMAGE} (bootc-image-builder)"
sudo podman run --rm --privileged \
    --security-opt label=type:unconfined_t \
    -v "${WORKDIR}/config.toml:/config.toml:ro" \
    -v "${WORKDIR}/output:/output" \
    -v /var/lib/containers/storage:/var/lib/containers/storage \
    "${BIB_IMAGE}" \
    --type qcow2 \
    "${SRC_IMAGE}"

DISK="${WORKDIR}/output/qcow2/disk.qcow2"
sudo test -f "${DISK}" || { echo "ERROR: ${DISK} was not produced" >&2; exit 1; }

# --- 4. Boot the VM -----------------------------------------------------------
ACCEL="tcg"
[ -e /dev/kvm ] && ACCEL="kvm"

# Air-gapped first boot is part of the distribution's contract: a fresh
# install must go GREEN with zero guest egress (restrict=on still allows
# the inbound ssh hostfwd). Upgrade mode needs egress to reach the host
# registry at 10.0.2.2 for bootc switch.
# ipv6=off: slirp's fec0:: router advertisement lands before the DHCPv4
# lease, MicroShift then auto-selects IPv6 single-stack with a site-local
# node IP and OVN-K never reaches node readiness. The target sites are
# IPv4; keep the test VM IPv4-only.
NET_RESTRICT="restrict=on,"
[ -n "${UPGRADE_FROM}" ] && NET_RESTRICT=""
log "booting VM (accel=${ACCEL}) with a secondary disk for the storage VG"
sudo truncate --size=2G "${WORKDIR}/lvm-disk.raw"
qemu_start "${WORKDIR}/qemu.pid" \
    -machine "accel=${ACCEL}" -cpu max -smp "$(nproc)" -m "${VM_MEM}" \
    -drive "file=${DISK},if=virtio,format=qcow2" \
    -drive "file=${WORKDIR}/lvm-disk.raw,if=virtio,format=raw" \
    -netdev "user,id=n0,ipv6=off,${NET_RESTRICT}hostfwd=tcp::${SSH_PORT}-:22,hostfwd=tcp::${NODEPORT_FWD}-:30480,hostfwd=tcp::${GATEWAY_FWD}-:443" \
    -device virtio-net-pci,netdev=n0 \
    -device virtio-rng-pci \
    -serial "file:${WORKDIR}/console.log" \
    -display none
QEMU_PID="$(sudo cat "${WORKDIR}/qemu.pid")"

wait_for 600 "ssh into the VM" vssh true

# VG myvg1 with a thin pool named thin is the shape this image turns into an
# r-drbd Pool and default StorageClass by itself. In upgrade mode it is made
# on the previous release, whose TopoLVM uses the same VG.
log "provisioning the storage volume group and thin pool on the secondary disk"
vssh vgcreate -f -y "${VG_NAME}" /dev/vdb
vssh lvcreate -q -y --type thin-pool -l 90%FREE -n thin "${VG_NAME}"

# --- 4b. Upgrade mode: switch to the candidate and reboot ---------------------
if [ -n "${UPGRADE_FROM}" ]; then
    log "assert: booted the previous release via bootc"
    vssh bootc status | grep -qF "${UPGRADE_FROM}"

    # No green gate on the old boot: an old release's own bugs must not be
    # able to fail the candidate's gate. The API is enough for the marker.
    wait_microshift

    log "planting upgrade survival markers (one file on /var, one etcd object)"
    vssh sh -c 'echo pre-upgrade > /var/upgrade-marker'
    koc create configmap upgrade-marker --from-literal=probe=pre-upgrade

    # The candidate's first start backs up the data under the deployment
    # and boot recorded here, and rewrites the version.
    pre_version="$(vssh jq -r .version /var/lib/microshift/version)"
    pre_backup="$(vssh jq -r '.deployment_id + "_" + .boot_id' /var/lib/microshift/version)"
    log "previous release data: version ${pre_version}, backup name ${pre_backup}"

    new_boot() {
        local id
        id="$(vssh cat /proc/sys/kernel/random/boot_id)"
        [ -n "${id}" ] && [ "${id}" != "${old_boot_id}" ]
    }
    upgrade_to_candidate() {
        log "bootc switch to the candidate (pull over the user network)"
        vssh bootc switch "${CANDIDATE_REF}"
        local staged
        staged="$(vssh bootc status --json | jq -r '.status.staged.image.image.image')"
        [ "${staged}" = "${CANDIDATE_REF}" ] || {
            echo "ERROR: staged image is '${staged}', expected '${CANDIDATE_REF}'" >&2
            exit 1
        }
        log "rebooting into the candidate"
        old_boot_id="$(vssh cat /proc/sys/kernel/random/boot_id)"
        vssh reboot || true
        wait_for 600 "VM back from the upgrade reboot" new_boot
    }

    if [ -n "${ROLLBACK}" ]; then
        # Shows how the boots went whether the rollback came or not.
        rollback_report() {
            vssh journalctl --list-boots --no-pager | tail -8 || true
            vssh sh -c 'journalctl -u greenboot-healthcheck --no-pager | grep -iE "counter|rollback|trigger|fallback|imminent|restore|passed|error|vm-test" | tail -40' || true
            vssh grub2-editenv list || true
            vssh ls /var/lib/microshift-backups || true
        }

        # /etc is per deployment: written here, the check reaches the
        # candidate through the /etc merge at the switch, and stays on the
        # previous release too, where it must pass. It waits for the trigger
        # so the candidate first writes data the restore has to undo.
        log "installing a greenboot check that fails on the candidate"
        vssh sh -c "cat > ${FORCE_RED_CHECK} && chmod 755 ${FORCE_RED_CHECK}" <<EOF
#!/bin/bash
[ "\$(bootc status --json | jq -r .status.booted.image.image.image)" = "${CANDIDATE_REF}" ] || exit 0
for _ in \$(seq 180); do
    [ -e ${FORCE_RED_TRIGGER} ] && { echo "vm-test: forced red"; exit 1; }
    sleep 5
done
echo "vm-test: forced red, no trigger after 15m"
exit 1
EOF
        upgrade_to_candidate
        [ "$(booted_image)" = "${CANDIDATE_REF}" ] || {
            echo "ERROR: the first boot after the switch is not the candidate" >&2
            exit 1
        }
        wait_microshift

        want_version="${USHIFT_GITREF%%-*}"
        log "assert: the candidate migrated the data to ${want_version}"
        mid_version="$(vssh jq -r .version /var/lib/microshift/version)"
        [ "${mid_version}" = "${want_version}" ] || {
            echo "ERROR: candidate data version is '${mid_version}'" >&2
            exit 1
        }
        koc create configmap rollback-marker --from-literal=probe=candidate-only
        candidate_digest="$(vssh bootc status --json | jq -r '.status.booted.image.imageDigest')"

        log "forcing greenboot red on the candidate"
        vssh touch "${FORCE_RED_TRIGGER}"
        # About 4 candidate boots (greenboot's 3 retries) then the rollback.
        rolled_back() { [ "$(booted_image)" = "${UPGRADE_FROM}" ]; }
        wait_for 1800 "greenboot rollback to ${UPGRADE_FROM}" rolled_back || {
            rollback_report
            exit 1
        }
        rollback_report

        wait_microshift
        wait_for 600 "greenboot GREEN on the rolled-back boot" greenboot_green || {
            vssh journalctl -b -u greenboot-healthcheck --no-pager | tail -30 || true
            exit 1
        }

        log "assert: MicroShift restored the previous release's data"
        vssh test ! -e /var/lib/microshift-backups/restore || {
            echo "ERROR: the restore marker is still there" >&2
            exit 1
        }
        post_version="$(vssh jq -r .version /var/lib/microshift/version)"
        [ "${post_version}" = "${pre_version}" ] || {
            echo "ERROR: data version is '${post_version}', expected '${pre_version}'" >&2
            exit 1
        }
        koc get configmap upgrade-marker -o jsonpath='{.data.probe}' | grep -q pre-upgrade
        [ -z "$(koc get configmap rollback-marker --ignore-not-found -o name)" ] || {
            echo "ERROR: the candidate's configmap survived the rollback" >&2
            exit 1
        }

        # Else bootc's timer would bring the same image back, red again.
        log "assert: updates now skip the rolled-back image"
        vssh grep -qxF "${candidate_digest}" /var/lib/microshift-update/rolled-back || {
            echo "ERROR: ${candidate_digest} is not in /var/lib/microshift-update/rolled-back" >&2
            exit 1
        }

        # A leftover counter would roll the next update back on its first red.
        log "assert: greenboot cleared its boot counter"
        grubenv="$(vssh grub2-editenv list)"
        if grep -q '^boot_counter=' <<<"${grubenv}"; then
            echo "ERROR: boot_counter left in grubenv:" >&2
            echo "${grubenv}" >&2
            exit 1
        fi

        # The real follow-up: the update comes back (fixed) over restored data.
        log "removing the forced red check; installing the candidate again"
        vssh rm -f "${FORCE_RED_CHECK}" "${FORCE_RED_TRIGGER}"
        pre_backup="$(vssh jq -r '.deployment_id + "_" + .boot_id' /var/lib/microshift/version)"
    fi

    upgrade_to_candidate
fi

# --- 5. Assert this is a real bootc deployment of the candidate ---------------
if [ -n "${UPGRADE_FROM}" ]; then
    log "assert: the booted deployment is the candidate"
    booted="$(booted_image)"
    if [ "${booted}" != "${CANDIDATE_REF}" ]; then
        echo "ERROR: booted image is '${booted}', expected '${CANDIDATE_REF}' (greenboot rollback?)" >&2
        exit 1
    fi
else
    log "assert: booted via bootc from ${DIST_IMAGE}"
    vssh bootc status | grep -q "${DIST_IMAGE}"
fi

wait_microshift

# Pod phases alone pass mid-rollout: an upgrade that changes a DaemonSet
# template leaves its old pod Completed, which looks settled, while the new
# one is not up yet. Every DaemonSet and Deployment must also be fully
# rolled out (observed, updated and available everywhere it is wanted).
rollouts_done() {
    koc get daemonsets,deployments -A -o jsonpath='{range .items[*]}{.metadata.generation}|{.status.observedGeneration}|{.status.desiredNumberScheduled}{.spec.replicas}|{.status.updatedNumberScheduled}{.status.updatedReplicas}|{.status.numberAvailable}{.status.availableReplicas}{"\n"}{end}' 2>/dev/null \
        | awk -F'|' 'NF == 5 { n++; if ($1 != $2 || $4+0 != $3+0 || $5+0 != $3+0) bad = 1 } END { exit (bad || n == 0) }'
}
log "waiting for all pods to be Running/Completed and rollouts done (up to 15m)"
ok=false
total=0 bad=0
for i in $(seq 180); do
    total="$(koc get pods -A --no-headers 2>/dev/null | wc -l)"
    bad="$(unsettled_pods | wc -l)"
    if [ "${total}" -ge 8 ] && [ "${bad}" -eq 0 ] && rollouts_done; then ok=true; break; fi
    # On the upgrade boot greenboot reboots the VM after about 10m, before
    # this wait ends and before dump_diag can reach it: report as it goes.
    if [ $((i % 12)) -eq 0 ]; then
        log "still waiting: ${bad} of ${total} pods not Running/Completed, or a rollout in progress"
        unsettled_pods | head -20 || true
        vssh journalctl -u microshift -b --no-pager 2>/dev/null | grep -i 'kustomiz' | tail -3 || true
    fi
    sleep 5
done
${ok} || { echo "ERROR: pods did not settle (total=${total} not-ready=${bad})" >&2; koc get pods -A || true; exit 1; }

# --- 6. Assert the distribution's opinions ------------------------------------
# The probes below prove each feature works; these name the missing flag
# when one does not.
log "assert: ovnkube-config carries the patched-in flags natively"
ovnkube_conf="$(koc -n openshift-ovn-kubernetes get cm ovnkube-config -o jsonpath='{.data.ovnkube\.conf}')"
for flag in enable-multi-network enable-multi-networkpolicy enable-admin-network-policy \
    enable-egress-firewall enable-network-segmentation enable-preconfigured-udn-addresses; do
    echo "${ovnkube_conf}" | grep -qE "^[[:space:]]*${flag}=true[[:space:]]*$" || {
        echo "ERROR: ${flag}=true missing from ovnkube-config:" >&2
        echo "${ovnkube_conf}" >&2
        exit 1
    }
done

log "assert: the DRBD module is loaded"
vssh grep -q '^drbd ' /proc/modules

# systemd keeps firewalld active when its daemon fails to initialize: ask
# firewalld itself.
log "assert: firewalld runs and serves MicroShift's control plane"
[ "$(vssh firewall-cmd --state 2>&1)" = running ] || {
    echo "ERROR: firewalld is not running:" >&2
    vssh journalctl -u firewalld -b --no-pager 2>&1 | tail -30 >&2
    exit 1
}
vssh firewall-cmd --zone=public --query-service=microshift-controlplane >/dev/null || {
    echo "ERROR: the public zone lacks microshift-controlplane" >&2; exit 1; }

# The console retries a tty it cannot open forever without failing its unit.
log "assert: amorce's console holds tty1 and serves SSH on 2222, open in the public zone"
amorce_ok() {
    [ "$(vssh systemctl show -P ActiveState amorce-console.service)" = active ] &&
        [ "$(vssh systemctl show -P NRestarts amorce-console.service)" = 0 ] &&
        [ "$(vssh systemctl is-enabled getty@tty1.service 2>&1)" = masked ] &&
        vssh firewall-cmd --zone=public --query-service=amorce >/dev/null &&
        [ -n "$(vssh ss -Hltn sport = :2222)" ] &&
        ! vssh journalctl -b -u amorce-console.service --no-pager | grep -q 'open /dev/tty1:'
}
amorce_ok || {
    echo "ERROR: amorce's console is not running as shipped:" >&2
    vssh sh -c 'systemctl status --no-pager amorce-console.service getty@tty1.service; firewall-cmd --zone=public --list-services; ss -ltnp; journalctl -b -u amorce-console.service --no-pager | tail -30' 2>&1 | tail -80 >&2
    exit 1
}

# #12: an OS upgrade can ship a new image under the same tag. Simulate it by
# re-pointing the portail tag at a payload image; the import must restore it.
log "assert: a re-pointed embedded tag is re-imported"
store="containers-storage:[overlay@/var/lib/containers/storage+/run/containers/storage:overlay.skip_mount_home=true]"
portail_ref="$(vssh awk '/\/portail:/ {print $2; exit}' /usr/lib/embedded-images/manifest)"
other_ref="$(vssh awk '$1 ~ /^oci:/ {print $2; exit}' /usr/lib/embedded-images/manifest)"
vssh skopeo copy -q "${store}${other_ref}" "${store}${portail_ref}"
vssh /usr/bin/import-embedded-images.sh | grep -F "importing ${portail_ref} from" >/dev/null

# Rerunning the import must find every manifest entry already in the store:
# proves the boot import covered the whole payload and stayed idempotent.
log "assert: the whole embedded payload is in cri-o's store"
vssh /usr/bin/import-embedded-images.sh | { ! grep -q '^importing'; }

# Two extra names on the shipped portail image, so they share its image ID:
# a prune that deletes images rather than names would take portail with them.
# The named one is in a Deployment scaled to zero, as a site's manifests are
# when they lag the node: no container uses it, yet it must stay.
log "assert: the prune removes only embedded tags nothing ships or names"
has_tag() { vssh crictl images | awk -v r="${1%:*}" -v t="${1##*:}" '$1 == r && $2 == t {f=1} END {exit !f}'; }
# Deployment first: the timer may fire at any point here.
koc -n default create deployment prune-test --image=localhost/embedded/prune-test:named --replicas=0 >/dev/null
vssh skopeo copy -q "${store}${portail_ref}" "${store}localhost/embedded/prune-test:orphan"
vssh skopeo copy -q "${store}${portail_ref}" "${store}localhost/embedded/prune-test:named"
vssh systemctl start prune-embedded-images.service || {
    vssh journalctl -u prune-embedded-images --no-pager -b 2>&1 | tail -30 >&2; exit 1; }
! has_tag localhost/embedded/prune-test:orphan || {
    echo "ERROR: the prune kept a tag nothing ships or names" >&2; exit 1; }
has_tag localhost/embedded/prune-test:named || {
    echo "ERROR: the prune removed a tag a Deployment names" >&2; exit 1; }
has_tag "${portail_ref}" || {
    echo "ERROR: the prune removed the shipped ${portail_ref}" >&2; exit 1; }
vssh /usr/bin/import-embedded-images.sh | { ! grep -q '^importing'; }
if [ -n "${UPGRADE_FROM}" ]; then
    rollback_commit="$(vssh bootc status --json | jq -er '.status.rollback.ostree.checksum')"
    rollback_refs="$(vssh ostree cat --repo=/sysroot/ostree/repo "${rollback_commit}" /usr/lib/embedded-images/manifest \
        | awk '$2 ~ /^localhost\/embedded\// {print $2}')"
    [ -n "${rollback_refs}" ] || {
        echo "ERROR: the rollback deployment ships no localhost/embedded tag" >&2; exit 1; }
    booted_refs="$(vssh awk '{print $2}' /usr/lib/embedded-images/manifest)"
    rollback_only=0
    for ref in ${rollback_refs}; do
        has_tag "${ref}" || {
            echo "ERROR: the prune removed ${ref}, which the rollback deployment ships" >&2; exit 1; }
        grep -qxF "${ref}" <<<"${booted_refs}" || rollback_only=$((rollback_only + 1))
    done
    # Not an error: two releases with the same portail share every tag.
    log "the rollback deployment ships ${rollback_only} embedded tag(s) the booted one does not"
fi
koc -n default delete deployment prune-test >/dev/null
vssh crictl rmi localhost/embedded/prune-test:named >/dev/null

# The image's /etc/containers/storage.conf: build-time crio config cannot show
# what the booted cri-o made of it. After the skopeo calls above on purpose:
# every opener of the store, not only cri-o, must skip the home mount.
log "assert: overlay home not private, rootfs mounted nodev"
if vssh findmnt -n /var/lib/containers/storage/overlay >/dev/null; then
    echo "ERROR: the overlay home is a private mount: a store opened without skip_mount_home" >&2; exit 1
fi
rootfs_opts="$(vssh findmnt -n -l -t overlay -o TARGET,OPTIONS \
    | awk '$1 ~ "^/var/lib/containers/storage/overlay/" {print $2}')"
[ -n "${rootfs_opts}" ] && ! grep -qvw nodev <<<"${rootfs_opts}" || {
    echo "ERROR: container rootfs mounts without nodev: ${rootfs_opts:-none}" >&2; exit 1; }

# Functional probes reuse an image already on the node (the OVN-K image):
# no extra registry pull, no docker.io rate limits.
util_img="$(koc -n openshift-ovn-kubernetes get pods -o jsonpath='{.items[0].spec.containers[0].image}')"

# OpenShift's topology: the NIC is a port of br-ex, br-ex holds the node IP,
# OVN-K runs the shared gateway, and global forwarding stays off. On the
# upgrade lanes this proves a node from a no-uplink release converted.
log "assert: br-ex holds the node IP and the uplink, OVN-K runs the shared gateway"
node_ip="$(koc get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
uplink="$(vssh nmcli -g connection.interface-name connection show ovs-if-phys0)"
[ -n "${uplink}" ] && [ "$(vssh ovs-vsctl port-to-br "${uplink}")" = br-ex ] || {
    echo "ERROR: no uplink in br-ex (ovs-if-phys0 names '${uplink}')" >&2; exit 1; }
vssh ip -4 -o addr show dev br-ex | grep -qF " ${node_ip}/" || {
    echo "ERROR: br-ex does not hold the node IP ${node_ip}" >&2; exit 1; }
koc -n openshift-ovn-kubernetes get configmap ovnkube-config -o jsonpath='{.data.ovnkube\.conf}' \
    | grep -qx '\s*mode=shared' || { echo "ERROR: OVN-K is not in shared gateway mode" >&2; exit 1; }
[ "$(vssh sysctl -n net.ipv4.ip_forward)" = 0 ] || {
    echo "ERROR: global IPv4 forwarding is on, want OpenShift's Restricted" >&2; exit 1; }

# The kubernetes endpoint is the node IP: a pod reaches it through the
# management port, a host-network pod through the gateway router's hairpin.
# Both must be served the certificate that validates 10.43.0.1, not the
# external one that also names the node IP's host.
log "assert: pods and host-network pods validate the API certificate at 10.43.0.1"
koc create namespace o7-probe --dry-run=client -o yaml | koc apply -f - >/dev/null
koc label namespace o7-probe pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
# A pod in a new namespace is refused until its default ServiceAccount exists.
wait_for 120 "o7-probe's default ServiceAccount" koc -n o7-probe get serviceaccount default || exit 1
for host_network in false true; do
    koc apply -f - <<EOF >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: api-client-${host_network}
  namespace: o7-probe
spec:
  hostNetwork: ${host_network}
  restartPolicy: Never
  containers:
  - name: client
    image: ${util_img}
    command: ["sleep", "3600"]
EOF
    wait_pod_running "api-client-${host_network}" o7-probe
    koc -n o7-probe exec "api-client-${host_network}" -- python3 -c '
import ssl, urllib.request, urllib.error
ctx = ssl.create_default_context(cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")
try:
    urllib.request.urlopen("https://10.43.0.1/healthz", timeout=10, context=ctx)
except urllib.error.HTTPError:
    pass' || { echo "ERROR: hostNetwork=${host_network} pod failed TLS to 10.43.0.1" >&2; exit 1; }
done
koc delete namespace o7-probe --wait=false >/dev/null

# Separates a Pool that never comes up from a PVC that never binds, and
# keeps the pod wait below for provisioning alone.
pool_available() {
    koc get pools -o jsonpath='{range .items[*]}{.spec.vg}={.status.conditions[?(@.type=="Available")].status}{"\n"}{end}' \
        | grep -qx "${VG_NAME}=True"
}
wait_for 300 "Available r-drbd Pool on ${VG_NAME}" pool_available || {
    vssh systemctl status microshift-r-drbd-default-pool --no-pager >&2 || true
    koc get pools -o yaml >&2 || true
    koc -n r-drbd-system get pods >&2 || true
    exit 1
}

log "assert: r-drbd-local is the only default StorageClass"
defaults="$(koc get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}')"
[ "${defaults}" = "r-drbd-local" ] || {
    echo "ERROR: default StorageClasses are '${defaults}', expected r-drbd-local alone" >&2
    exit 1
}

# No storageClassName: the claim must land on the default class.
log "assert: the default class provisions and mounts a PVC (write + read back)"
koc apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: pvc-probe
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Pod
metadata:
  name: pvc-probe
spec:
  restartPolicy: Never
  containers:
  - name: probe
    image: ${util_img}
    command: ["/bin/sh", "-c", "echo probe-ok > /mnt/pvc/probe && exec sleep 3600"]
    volumeMounts:
    - name: data
      mountPath: /mnt/pvc
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: pvc-probe
EOF
wait_pod_running pvc-probe
koc exec pvc-probe -- cat /mnt/pvc/probe | grep -q probe-ok

log "assert: an OVN-K layer2 secondary network attaches via multus"
koc apply -f - <<EOF
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: l2test
spec:
  config: '{"cniVersion": "0.3.1", "name": "l2test", "type": "ovn-k8s-cni-overlay", "topology": "layer2", "subnets": "10.100.200.0/24", "netAttachDefName": "default/l2test"}'
---
apiVersion: v1
kind: Pod
metadata:
  name: l2test-probe
  annotations:
    k8s.v1.cni.cncf.io/networks: l2test
spec:
  restartPolicy: Never
  containers:
  - name: probe
    image: ${util_img}
    command: ["sleep", "3600"]
EOF
wait_pod_running l2test-probe
koc exec l2test-probe -- ip -o addr show dev net1 | grep -q 'inet 10\.100\.200\.' || {
    echo "ERROR: net1 missing or got no address from the l2test subnet" >&2
    koc describe pod l2test-probe >&2 || true
    exit 1
}

# Reachable, cut by the policy, reachable again once it is gone: proves OVN
# enforces it, not that the API merely stores it.
log "assert: a MultiNetworkPolicy isolates a pod on the l2test network"
koc apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: l2test-server
  labels:
    app: l2test-server
  annotations:
    k8s.v1.cni.cncf.io/networks: l2test
spec:
  restartPolicy: Never
  containers:
  - name: server
    image: ${util_img}
    command: ["python3", "-m", "http.server", "8080"]
EOF
wait_pod_running l2test-server
server_ip="$(koc exec l2test-server -- ip -o -4 addr show dev net1 | awk '{print $4}' | cut -d/ -f1)"
[ -n "${server_ip}" ] || { echo "ERROR: l2test-server got no net1 address" >&2; exit 1; }
l2_reach() {
    koc exec l2test-probe -- python3 -c \
        'import socket, sys; socket.create_connection((sys.argv[1], 8080), 3)' "${target_ip}" \
        >/dev/null 2>&1
}
# Retries cover the server starting and OVN programming or removing ACLs.
l2_expect() {
    local want=$1 got
    for _ in $(seq 20); do
        if l2_reach; then got=yes; else got=no; fi
        [ "${got}" = "${want}" ] && return 0
        sleep 3
    done
    echo "ERROR: l2test-server reachable=${got}, want ${want} ($2)" >&2
    return 1
}
target_ip="${server_ip}"
l2_expect yes "before any policy"
koc apply -f - <<EOF
apiVersion: k8s.cni.cncf.io/v1beta1
kind: MultiNetworkPolicy
metadata:
  name: l2test-deny
  annotations:
    k8s.v1.cni.cncf.io/policy-for: default/l2test
spec:
  podSelector:
    matchLabels:
      app: l2test-server
  policyTypes: [Ingress]
EOF
l2_expect no "under a deny-all MultiNetworkPolicy"
koc delete multi-networkpolicy l2test-deny >/dev/null
l2_expect yes "after the policy is deleted"

# The same on the cluster network: an admin Deny holds with no NetworkPolicy
# in the namespace, and its removal restores the path.
log "assert: an AdminNetworkPolicy isolates a pod on the cluster network"
target_ip="$(koc get pod l2test-server -o jsonpath='{.status.podIP}')"
[ -n "${target_ip}" ] || { echo "ERROR: l2test-server has no pod IP" >&2; exit 1; }
l2_expect yes "on the cluster network, before any policy"
koc apply -f - <<EOF
apiVersion: policy.networking.k8s.io/v1alpha1
kind: AdminNetworkPolicy
metadata:
  name: anptest-deny
spec:
  priority: 10
  subject:
    pods:
      namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: default
      podSelector:
        matchLabels:
          app: l2test-server
  ingress:
  - name: deny-all
    action: Deny
    from:
    - namespaces: {}
EOF
l2_expect no "under an AdminNetworkPolicy Deny"
koc delete adminnetworkpolicy anptest-deny >/dev/null
l2_expect yes "after the AdminNetworkPolicy is deleted"

# reach NS POD IP PORT: a TCP connect from that pod, 3s timeout.
reach() {
    koc -n "$1" exec "$2" -- python3 -c \
        'import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 3)' "$3" "$4" \
        >/dev/null 2>&1
}
# expect WANT NS POD IP PORT WHAT: retries cover OVN programming the path.
expect() {
    local want=$1 got
    for _ in $(seq 20); do
        if reach "$2" "$3" "$4" "$5"; then got=yes; else got=no; fi
        [ "${got}" = "${want}" ] && return 0
        sleep 3
    done
    echo "ERROR: $2/$3 to $4:$5 reachable=${got}, want ${want} ($6)" >&2
    return 1
}

# On the default network: a node address cut off for one namespace only,
# and restored when the EgressFirewall goes.
log "assert: an EgressFirewall Deny cuts one namespace off a node address"
node_ip="$(koc get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
koc create namespace efw-probe --dry-run=client -o yaml | koc apply -f - >/dev/null
koc label namespace efw-probe pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
koc apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: efw-probe
spec:
  restartPolicy: Never
  containers:
  - name: client
    image: ${util_img}
    command: ["sleep", "3600"]
---
apiVersion: v1
kind: Pod
metadata:
  name: efw-target
spec:
  hostNetwork: true
  restartPolicy: Never
  containers:
  - name: server
    image: ${util_img}
    command: ["python3", "-m", "http.server", "18080"]
EOF
wait_pod_running client efw-probe
wait_pod_running efw-target
expect yes efw-probe client "${node_ip}" 18080 "before any EgressFirewall"
koc apply -f - <<EOF
apiVersion: k8s.ovn.org/v1
kind: EgressFirewall
metadata:
  name: default
  namespace: efw-probe
spec:
  egress:
  - type: Deny
    to:
      cidrSelector: ${node_ip}/32
EOF
expect no efw-probe client "${node_ip}" 18080 "under an EgressFirewall Deny"
expect yes default l2test-probe "${node_ip}" 18080 "from a namespace without one"
koc -n efw-probe delete egressfirewall default >/dev/null
expect yes efw-probe client "${node_ip}" 18080 "after the EgressFirewall is deleted"

# The same node address through AdminNetworkPolicy's own egress peers:
# networks (a CIDR) and nodes (a node selector).
log "assert: AdminNetworkPolicy networks and nodes peers cut a namespace off a node"
for peer in "networks: [\"${node_ip}/32\"]" "nodes: {matchExpressions: [{key: kubernetes.io/hostname, operator: Exists}]}"; do
    koc apply -f - <<EOF
apiVersion: policy.networking.k8s.io/v1alpha1
kind: AdminNetworkPolicy
metadata:
  name: anp-node-deny
spec:
  priority: 20
  subject:
    namespaces:
      matchLabels:
        kubernetes.io/metadata.name: efw-probe
  egress:
  - name: deny-node
    action: Deny
    to:
    - ${peer}
EOF
    expect no efw-probe client "${node_ip}" 18080 "under an ANP Deny to ${peer%%:*}"
    expect yes default l2test-probe "${node_ip}" 18080 "from a namespace outside the ANP subject"
    # The kubernetes Service DNATs to a node address: logged until it is
    # decided what a tenant egress Deny on nodes should do to API access.
    if reach efw-probe client kubernetes.default.svc.cluster.local 443; then api=yes; else api=no; fi
    log "observe: API Service from a namespace under an ANP Deny to ${peer%%:*}: ${api}"
    koc delete adminnetworkpolicy anp-node-deny >/dev/null
    expect yes efw-probe client "${node_ip}" 18080 "after the ANP is deleted"
done

# A tenant egress tier that keeps the API and nothing else on any host: allow
# the kubernetes endpoint (node IP, 6443), then deny every node. ANP rules
# apply after the Service DNAT, and the nodes peer covers the endpoint too,
# hence the allow first.
log "assert: the kubernetes endpoint is the node IP, as on OpenShift"
api_ip="$(koc -n default get endpointslices -l kubernetes.io/service-name=kubernetes \
    -o jsonpath='{.items[0].endpoints[0].addresses[0]}')"
[ "${api_ip}" = "${node_ip}" ] || { echo "ERROR: kubernetes endpoint ${api_ip}, node IP ${node_ip}" >&2; exit 1; }
log "assert: an ANP allowing the API endpoint and denying all nodes leaves tenants the API alone"
for port in 18080 10250 22 6443; do
    expect yes efw-probe client "${node_ip}" "${port}" "node port ${port} before the ANP"
done
koc apply -f - <<EOF
apiVersion: policy.networking.k8s.io/v1alpha1
kind: AdminNetworkPolicy
metadata:
  name: anp-api-only
spec:
  priority: 20
  subject:
    namespaces:
      matchLabels:
        kubernetes.io/metadata.name: efw-probe
  egress:
  - name: allow-api
    action: Allow
    to:
    - networks: ["${api_ip}/32"]
    ports:
    - portNumber:
        protocol: TCP
        port: 6443
  - name: deny-nodes
    action: Deny
    to:
    - nodes:
        matchExpressions:
        - key: kubernetes.io/hostname
          operator: Exists
EOF
expect yes efw-probe client kubernetes.default.svc.cluster.local 443 "the API Service under the API-only ANP"
expect yes efw-probe client "${node_ip}" 6443 "the API endpoint under the API-only ANP"
for target in "${node_ip} 18080" "${node_ip} 10250" "${node_ip} 22"; do
    # shellcheck disable=SC2086 # "IP PORT" splits into expect's two arguments
    expect no efw-probe client ${target} "${target} under the API-only ANP"
done
expect yes default l2test-probe "${node_ip}" 10250 "kubelet from a namespace outside the ANP subject"
koc delete adminnetworkpolicy anp-api-only >/dev/null

# The same tier with no IP in it: the API is 6443 on control-plane nodes, so a
# re-addressed node or a new controller needs no edit. Workers carry only
# node-role.kubernetes.io/worker.
log "assert: an ANP allowing 6443 on control-plane nodes and denying all nodes leaves tenants the API alone"
koc apply -f - <<EOF
apiVersion: policy.networking.k8s.io/v1alpha1
kind: AdminNetworkPolicy
metadata:
  name: anp-api-by-role
spec:
  priority: 20
  subject:
    namespaces:
      matchLabels:
        kubernetes.io/metadata.name: efw-probe
  egress:
  - name: allow-api
    action: Allow
    to:
    - nodes:
        matchExpressions:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
    ports:
    - portNumber:
        protocol: TCP
        port: 6443
  - name: deny-nodes
    action: Deny
    to:
    - nodes:
        matchExpressions:
        - key: kubernetes.io/hostname
          operator: Exists
EOF
expect yes efw-probe client kubernetes.default.svc.cluster.local 443 "the API Service under the API-by-role ANP"
expect yes efw-probe client "${node_ip}" 6443 "the API endpoint under the API-by-role ANP"
for target in "${node_ip} 18080" "${node_ip} 10250" "${node_ip} 22"; do
    # shellcheck disable=SC2086 # "IP PORT" splits into expect's two arguments
    expect no efw-probe client ${target} "${target} under the API-by-role ANP"
done
expect yes default l2test-probe "${node_ip}" 10250 "kubelet from a namespace outside the ANP subject"
koc delete adminnetworkpolicy anp-api-by-role >/dev/null

# A BaselineAdminNetworkPolicy Deny holds until a NetworkPolicy allows the
# traffic: the baseline is the default, a namespace's own policy overrides it.
log "assert: a NetworkPolicy overrides a BaselineAdminNetworkPolicy Deny"
koc apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: server
  namespace: efw-probe
  labels:
    app: server
spec:
  restartPolicy: Never
  containers:
  - name: server
    image: ${util_img}
    command: ["python3", "-m", "http.server", "8080"]
EOF
wait_pod_running server efw-probe
efw_server_ip="$(koc -n efw-probe get pod server -o jsonpath='{.status.podIP}')"
expect yes default l2test-probe "${efw_server_ip}" 8080 "before any baseline"
koc apply -f - <<EOF
apiVersion: policy.networking.k8s.io/v1alpha1
kind: BaselineAdminNetworkPolicy
metadata:
  name: default
spec:
  subject:
    namespaces:
      matchLabels:
        kubernetes.io/metadata.name: efw-probe
  ingress:
  - name: deny-all
    action: Deny
    from:
    - namespaces: {}
EOF
expect no default l2test-probe "${efw_server_ip}" 8080 "under a BaselineAdminNetworkPolicy Deny"
koc apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-default
  namespace: efw-probe
spec:
  podSelector: {}
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: default
EOF
expect yes default l2test-probe "${efw_server_ip}" 8080 "with a NetworkPolicy allowing it"
koc delete baselineadminnetworkpolicy default >/dev/null
koc -n efw-probe delete networkpolicy allow-default >/dev/null

# Multus namespace isolation (patches/0013): a pod attaches to its own
# namespace's NADs and to the global namespaces' (default here), never to
# another namespace's. The refusal comes at CNI ADD, as a sandbox error.
log "assert: Multus keeps NADs within their namespace"
for ns in mns-1 mns-2; do
    koc create namespace "${ns}" --dry-run=client -o yaml | koc apply -f - >/dev/null
    koc label namespace "${ns}" pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
done
koc apply -f - <<EOF
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: l2own
  namespace: mns-1
spec:
  config: '{"cniVersion": "0.3.1", "name": "l2own", "type": "ovn-k8s-cni-overlay", "topology": "layer2", "subnets": "10.100.201.0/24", "netAttachDefName": "mns-1/l2own"}'
EOF
# attach_pod NS NAME NETWORKS
attach_pod() {
    koc apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $2
  namespace: $1
  annotations:
    k8s.v1.cni.cncf.io/networks: $3
spec:
  restartPolicy: Never
  containers:
  - name: probe
    image: ${util_img}
    command: ["sleep", "3600"]
EOF
}
attach_pod mns-1 own l2own
attach_pod mns-2 global default/l2test
attach_pod mns-2 crossns mns-1/l2own
wait_pod_running own mns-1
wait_pod_running global mns-2
isolation_refused() {
    koc -n mns-2 get events --field-selector involvedObject.name=crossns \
        -o jsonpath='{.items[*].message}' | grep -q 'namespace isolation'
}
wait_for 120 "Multus to refuse mns-2/crossns its mns-1 NAD" isolation_refused || {
    koc -n mns-2 describe pod crossns >&2 || true
    exit 1
}
[ "$(koc -n mns-2 get pod crossns -o jsonpath='{.status.phase}')" != Running ] || {
    echo "ERROR: mns-2/crossns runs on another namespace's NAD" >&2
    exit 1
}
# Refused for good: it would hold every later settle check.
koc -n mns-2 delete pod crossns --wait=false >/dev/null

# host-device, from OpenShift's CNI plugins image and linked into /run/cni/bin
# at boot, moves a host link into a pod: a dummy here, an SR-IOV VF on a site.
# Multus refills /run/cni/bin with its own plugins when it restarts, so the
# link must outlive a Multus restart.
log "assert: host-device moves a host link into a pod, after a Multus restart"
vssh ip link add hd-probe type dummy
multus_pod() {
    koc -n openshift-multus get pods -l app=multus \
        -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{end}'
}
old_multus="$(multus_pod)"
koc -n openshift-multus delete pod -l app=multus >/dev/null
multus_replaced() { local p; p="$(multus_pod)"; [ -n "${p}" ] && [ "${p}" != "${old_multus}" ]; }
wait_for 180 "a new Multus pod past its init container" multus_replaced
vssh test -x /run/cni/bin/host-device || {
    vssh ls -l /run/cni/bin >&2 || true
    echo "ERROR: /run/cni/bin/host-device is gone after a Multus restart" >&2; exit 1; }
koc apply -f - <<EOF
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: hostdev
  namespace: mns-1
spec:
  config: '{"cniVersion": "0.3.1", "name": "hostdev", "type": "host-device", "device": "hd-probe"}'
EOF
attach_pod mns-1 hostdev hostdev
wait_pod_running hostdev mns-1
koc -n mns-1 exec hostdev -- ip -o link show net1 >/dev/null || {
    echo "ERROR: the hostdev pod has no net1" >&2; exit 1; }
if vssh ip link show hd-probe >/dev/null 2>&1; then
    echo "ERROR: hd-probe is still on the host" >&2; exit 1
fi
koc -n mns-1 delete pod hostdev >/dev/null
wait_for 60 "hd-probe back on the host" vssh ip link show hd-probe
vssh ip link del hd-probe

# Host-network clients reach a Service through a NetworkPolicy that admits
# only OVN-K's host-network namespace label, as a host-network Gateway data
# plane does. The shared gateway SNATs host traffic to the gateway router's
# join IP, local gateway to the management port's: OVN-K's host-network
# address set holds both. Without the label the host is refused.
log "assert: a NetworkPolicy admits host-network traffic by the host-network namespace label alone"
hn_label=policy-group.network.openshift.io/host-network
koc create namespace hn-probe --dry-run=client -o yaml | koc apply -f - >/dev/null
koc label namespace hn-probe pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
koc apply -f - <<EOF >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: server
  namespace: hn-probe
  labels:
    app: hn-server
spec:
  containers:
  - name: server
    image: ${util_img}
    command: ["python3", "-m", "http.server", "8080"]
---
apiVersion: v1
kind: Service
metadata:
  name: server
  namespace: hn-probe
spec:
  selector:
    app: hn-server
  ports:
  - port: 8080
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: host-network-only
  namespace: hn-probe
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          ${hn_label}: ""
EOF
wait_pod_running server hn-probe
hn_svc="$(koc -n hn-probe get service server -o jsonpath='{.spec.clusterIP}')"
host_reaches() { vssh curl -s -o /dev/null -m 3 "http://${hn_svc}:8080/"; }
host_refused() { ! host_reaches; }
wait_for 60 "the host to reach the Service under the host-network policy" host_reaches
koc label namespace openshift-host-network "${hn_label}-" >/dev/null
wait_for 60 "the host refused once the label is gone" host_refused || {
    koc label namespace openshift-host-network "${hn_label}=" --overwrite >/dev/null; exit 1; }
koc label namespace openshift-host-network "${hn_label}=" --overwrite >/dev/null
wait_for 60 "the host to reach the Service again with the label back" host_reaches
koc delete namespace hn-probe --wait=false >/dev/null

# probe_pods NS: an HTTP server and a client, on whatever network NS gives.
probe_pods() {
    koc apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: server
  namespace: $1
  labels:
    app: server
spec:
  restartPolicy: Never
  containers:
  - name: server
    image: ${util_img}
    command: ["python3", "-m", "http.server", "8080"]
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: $1
spec:
  restartPolicy: Never
  containers:
  - name: client
    image: ${util_img}
    command: ["sleep", "3600"]
EOF
    wait_pod_running server "$1"
    wait_pod_running client "$1"
}
udn_ip() {
    koc -n "$1" exec "$2" -- ip -o -4 addr show dev ovn-udn1 | awk '{print $4}' | cut -d/ -f1
}
# cudn NAME SELECTOR-VALUE SUBNET: a primary layer2 network over the
# namespaces labeled udn-probe=SELECTOR-VALUE.
cudn() {
    koc apply -f - <<EOF
apiVersion: k8s.ovn.org/v1
kind: ClusterUserDefinedNetwork
metadata:
  name: $1
spec:
  namespaceSelector:
    matchLabels:
      udn-probe: "$2"
  network:
    topology: Layer2
    layer2:
      role: Primary
      subnets: ["$3"]
      ipam:
        lifecycle: Persistent
EOF
}

# Isolation by construction: each namespace group on its own primary layer2
# network, unreachable from the other and from the default network, while
# DNS and the API (udn-allowed-default-services) still answer inside it.
log "assert: primary ClusterUserDefinedNetworks isolate their namespaces"
for n in 1 2; do
    koc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: udn-${n}
  labels:
    k8s.ovn.org/primary-user-defined-network: ""
    pod-security.kubernetes.io/enforce: privileged
    udn-probe: "${n}"
EOF
    cudn "udn-${n}" "${n}" "10.200.${n}.0/24"
done
for n in 1 2; do
    nad_rendered() { koc -n "udn-${n}" get network-attachment-definitions "udn-${n}" >/dev/null 2>&1; }
    wait_for 120 "CUDN udn-${n} rendered into its namespace" nad_rendered || {
        koc get clusteruserdefinednetwork "udn-${n}" -o yaml >&2 || true
        exit 1
    }
    probe_pods "udn-${n}"
done
udn1_ip="$(udn_ip udn-1 server)"
case "${udn1_ip}" in 10.200.1.*) ;; *)
    echo "ERROR: udn-1/server has '${udn1_ip}' on ovn-udn1, want 10.200.1.x" >&2
    koc -n udn-1 get pod server -o yaml >&2 || true
    exit 1 ;;
esac
udn1_pod_ip="$(koc -n udn-1 get pod server -o jsonpath='{.status.podIP}')"
expect yes udn-1 client "${udn1_ip}" 8080 "same primary network"
expect no udn-2 client "${udn1_ip}" 8080 "another primary network"
expect no udn-2 client "${udn1_pod_ip}" 8080 "another primary network, to the pod IP"
expect no default l2test-probe "${udn1_ip}" 8080 "the default network"
expect no default l2test-probe "${udn1_pod_ip}" 8080 "the default network, to the pod IP"
dns_resolves() {
    koc -n udn-1 exec client -- python3 -c \
        'import socket, sys; socket.getaddrinfo(sys.argv[1], 443)' kubernetes.default.svc.cluster.local \
        >/dev/null 2>&1
}
observe() { if "$@"; then echo yes; else echo no; fi; }
# Facts for a primary network that resolves nothing: each hop on its own, and
# the same query with the host firewall out of the way.
udn_dns_diag() {
    local dns_svc dns_pod
    dns_svc="$(koc -n openshift-dns get service dns-default -o jsonpath='{.spec.clusterIP}')"
    dns_pod="$(koc -n openshift-dns get pods -l dns.operator.openshift.io/daemonset-dns=default \
        -o jsonpath='{.items[0].status.podIP}')"
    koc -n udn-1 exec client -- cat /etc/resolv.conf >&2 || true
    echo "DNS Service ${dns_svc}:53 from udn-1: $(observe reach udn-1 client "${dns_svc}" 53)" >&2
    echo "DNS pod ${dns_pod}:5353 from udn-1: $(observe reach udn-1 client "${dns_pod}" 5353)" >&2
    echo "DNS Service ${dns_svc}:53 from the default network: $(observe reach default l2test-probe "${dns_svc}" 53)" >&2
    vssh sh -c 'for v in $(ip -br link show type vrf | cut -d" " -f1); do echo "== ${v}"; ip route show vrf "${v}"; done' >&2 || true
    vssh sh -c 'ip rule; sysctl net.ipv4.conf.all.rp_filter net.ipv4.conf.br-ex.rp_filter; for i in /proc/sys/net/ipv4/conf/ovn-k8s-mp*; do echo "$(basename "$i") rp_filter=$(cat "$i/rp_filter")"; done' >&2 || true
    dns_resolves || true
    vssh sh -c "ovs-appctl dpctl/dump-flows -m | grep -e '${dns_svc}' -e '${dns_pod}' | head -20" >&2 || true
    vssh sh -c 'ovs-ofctl dump-flows br-ex | grep -e "169.254.0" -e "10.43.0.0" | cut -c1-260 | head -40' >&2 || true
    local nb=(koc -n openshift-ovn-kubernetes exec ds/ovnkube-node -c nbdb -- ovn-nbctl --no-leader-only)
    "${nb[@]}" ls-lb-list cluster_udn_udn.1_ovn_layer2_switch >&2 || true
    "${nb[@]}" lr-lb-list GR_cluster_udn_udn.1_localhost.localdomain >&2 || true
    "${nb[@]}" lr-nat-list GR_cluster_udn_udn.1_localhost.localdomain >&2 || true
    "${nb[@]}" lr-route-list GR_cluster_udn_udn.1_localhost.localdomain >&2 || true
    "${nb[@]}" lr-policy-list GR_cluster_udn_udn.1_localhost.localdomain >&2 || true
    vssh systemctl stop firewalld.service
    echo "cluster DNS from udn-1 with firewalld stopped: $(observe dns_resolves)" >&2
    vssh systemctl start firewalld.service
}
# Recorded, not fatal at once: the checks after these still run, so one VM
# boot reports every primary-network result. The section fails at its end.
udn_failed=""
wait_for 60 "cluster DNS from a primary network" dns_resolves || { udn_dns_diag; udn_failed="${udn_failed} dns"; }
api_svc_ip="$(koc -n default get service kubernetes -o jsonpath='{.spec.clusterIP}')"
expect yes udn-1 client "${api_svc_ip}" 443 "the API Service from a primary network" || udn_failed="${udn_failed} api"

# OVN-K lets only kubelet's cgroup (kubelet-cgroup-path, microshift.service)
# through to a primary-network pod: a readiness probe passes, a root shell on
# the same node does not get in.
log "assert: kubelet probes reach a primary-network pod, other host processes do not"
koc apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: probed
  namespace: udn-1
spec:
  restartPolicy: Never
  containers:
  - name: server
    image: ${util_img}
    command: ["python3", "-m", "http.server", "8080"]
    readinessProbe:
      httpGet:
        port: 8080
      periodSeconds: 5
EOF
probed_ready() {
    [ "$(koc -n udn-1 get pod probed -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]
}
wait_for 180 "udn-1/probed Ready through its HTTP readiness probe" probed_ready || {
    koc -n udn-1 describe pod probed >&2 || true
    exit 1
}
probed_ip="$(koc -n udn-1 get pod probed -o jsonpath='{.status.podIP}')"
if vssh curl -fsS -o /dev/null --max-time 3 "http://${probed_ip}:8080/"; then
    echo "ERROR: a shell on the node reaches udn-1/probed at ${probed_ip}" >&2
    exit 1
fi

# How an edge reaches a Service inside a primary network (Uniwatt ask 5): a
# LoadBalancer with externalTrafficPolicy Local whose NodePort is the port
# QEMU forwards from the runner. The pod must see the client's own address,
# the slirp gateway: the edge's PROXY v2 trust check depends on it.
# multinode-test shows the same through a worker's NodePort. ClusterIP,
# NodePort and the LoadBalancer port from the host and the default network
# stay logged, not asserted. This traffic meets OVN on br-ex before firewalld.
koc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Service
metadata:
  name: server
  namespace: udn-1
spec:
  type: LoadBalancer
  externalTrafficPolicy: Local
  selector:
    app: server
  ports:
  - port: 30482
    targetPort: 8080
    nodePort: 30480
EOF
svc_ip="$(koc -n udn-1 get service server -o jsonpath='{.spec.clusterIP}')"
node_port=30480
expect yes udn-1 client "${svc_ip}" 30482 "its own Service" || udn_failed="${udn_failed} own-service"
node_get() { vssh curl -fsS -o /dev/null --max-time 3 "http://$1/"; }
log "observe: UDN Service ClusterIP from the host network: $(observe node_get "${svc_ip}:30482")"
log "observe: UDN Service ClusterIP from the default network: $(observe reach default l2test-probe "${svc_ip}" 30482)"
log "observe: UDN Service NodePort from the host network: $(observe node_get "${node_ip}:${node_port}")"
log "observe: UDN Service NodePort from the default network: $(observe reach default l2test-probe "${node_ip}" "${node_port}")"
lb_assigned() { [ -n "$(koc -n udn-1 get service server -o jsonpath='{.status.loadBalancer.ingress[0].ip}')" ]; }
outside_get() { curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:${NODEPORT_FWD}/from-outside"; }
# Logged: through slirp's forward the client is the node's own gateway, which
# the UDN NodePort did not answer on one node (it answers from the host
# network). multinode-test asserts the real path: a worker's NodePort on a
# bridge keeps the client's address.
if wait_for 60 "the LoadBalancer Service an ingress address" lb_assigned; then
    log "observe: the LoadBalancer port from the host network: $(observe node_get "${node_ip}:30482")"
    if outside_get || outside_get; then
        seen="$(koc -n udn-1 logs server | awk '/GET \/from-outside/ {print $1}' | sort -u | xargs)"
        log "observe: through slirp's forward to the NodePort, the pod saw '${seen}'"
    else
        log "observe: through slirp's forward to the NodePort: no answer"
    fi
else
    udn_failed="${udn_failed} lb-ingress"
fi

# The cluster manager keeps an IPAMClaim's address for whichever pod names
# it, which is how a VM keeps its IP across restarts and migrations. The
# annotation is what KubeVirt's ipam controller sets on virt-launcher pods.
log "assert: an IPAMClaim keeps a pod's address on a primary network"
koc apply -f - <<EOF
apiVersion: k8s.cni.cncf.io/v1alpha1
kind: IPAMClaim
metadata:
  name: claimed
  namespace: udn-1
spec:
  network: cluster_udn_udn-1
  interface: ovn-udn1
EOF
# Prints the pod's address; errexit does not reach into $(...), so it returns.
claimed_pod() {
    koc apply -f - >/dev/null <<EOF || return 1
apiVersion: v1
kind: Pod
metadata:
  name: claimed
  namespace: udn-1
  annotations:
    k8s.ovn.org/primary-udn-ipamclaim: claimed
spec:
  restartPolicy: Never
  containers:
  - name: claimed
    image: ${util_img}
    command: ["sleep", "3600"]
EOF
    wait_pod_running claimed udn-1 || return 1
    udn_ip udn-1 claimed
}
first_ip="$(claimed_pod)"
claim_ips="$(koc -n udn-1 get ipamclaim claimed -o jsonpath='{.status.ips[*]}')"
[ "${claim_ips%/*}" = "${first_ip}" ] || {
    echo "ERROR: IPAMClaim holds '${claim_ips}', the pod has '${first_ip}'" >&2
    koc -n udn-1 get ipamclaim claimed -o yaml >&2 || true
    exit 1
}
koc -n udn-1 delete pod claimed --wait=true >/dev/null
second_ip="$(claimed_pod)"
[ "${second_ip}" = "${first_ip}" ] || {
    echo "ERROR: a recreated pod got ${second_ip}, its claim holds ${first_ip}" >&2
    exit 1
}

# Uniwatt's tenant shape on a primary network (O6 asks 1 to 4 and 9),
# recorded like the checks above. The node listener on 18080 is efw-target.
rec() { local id=$1; shift; "$@" || udn_failed="${udn_failed} ${id}"; }
# UDN host isolation, which Uniwatt relies on to protect the node: a
# primary-network pod reaches no host port on its own node, while the API
# Service and DNS answer (asserted above). Tenant egress policy runs across
# nodes in multinode-test: OVN-K's AdminNetworkPolicy never applies to a
# primary network's traffic (its controller reads default-network pod
# addresses only), EgressFirewall does.
log "assert: a primary-network pod reaches no host port on its own node"
for port in 18080 6443 10250 22; do
    rec "own-node-${port}" expect no udn-1 client "${node_ip}" "${port}" "own node port ${port} from a primary network"
done

# Ask 4: a project CUDN that excludes net=own runs beside a namespace on its
# own primary UserDefinedNetwork; both run, neither reaches the other.
log "assert: a CUDN excluding net=own runs beside a namespace on its own primary UDN"
for n in a b; do
    extra=""
    [ "${n}" = b ] && extra="    net: own"
    koc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: udn-4${n}
  labels:
    k8s.ovn.org/primary-user-defined-network: ""
    pod-security.kubernetes.io/enforce: privileged
    p: a
${extra}
EOF
done
koc apply -f - >/dev/null <<EOF
apiVersion: k8s.ovn.org/v1
kind: ClusterUserDefinedNetwork
metadata:
  name: udn-4
spec:
  namespaceSelector:
    matchLabels:
      p: a
    matchExpressions:
    - key: net
      operator: NotIn
      values: [own]
  network:
    topology: Layer2
    layer2:
      role: Primary
      subnets: ["10.200.4.0/24"]
---
apiVersion: k8s.ovn.org/v1
kind: UserDefinedNetwork
metadata:
  name: own
  namespace: udn-4b
spec:
  topology: Layer2
  layer2:
    role: Primary
    subnets: ["10.200.5.0/24"]
EOF
udn4_nads() {
    koc -n udn-4a get network-attachment-definitions udn-4 >/dev/null 2>&1 &&
        koc -n udn-4b get network-attachment-definitions own >/dev/null 2>&1
}
if wait_for 120 "udn-4a on the CUDN and udn-4b on its own UDN" udn4_nads; then
    probe_pods udn-4a
    probe_pods udn-4b
    ip4a="$(udn_ip udn-4a server)"
    ip4b="$(udn_ip udn-4b server)"
    case "${ip4a}/${ip4b}" in 10.200.4.*/10.200.5.*) ;; *)
        echo "ERROR: udn-4a/server has '${ip4a}', udn-4b/server '${ip4b}'; want 10.200.4.x and 10.200.5.x" >&2
        udn_failed="${udn_failed} cudn-notin-addresses" ;;
    esac
    rec cudn-notin-own expect yes udn-4a client "${ip4a}" 8080 "its own CUDN"
    rec cudn-notin-a-b expect no udn-4a client "${ip4b}" 8080 "the CUDN to the namespace on its own UDN"
    rec cudn-notin-b-a expect no udn-4b client "${ip4a}" 8080 "the namespace on its own UDN to the CUDN"
else
    koc -n udn-4b get network-attachment-definitions -o name >&2 || true
    koc get clusteruserdefinednetwork udn-4 -o jsonpath='{.status.conditions}' >&2 || true
    udn_failed="${udn_failed} cudn-notin"
fi

# Ask 9: a deny-all ingress NetworkPolicy leaves kubelet probes through, and
# status.podIP is the default-network address, where portail binds its admin
# port (multinode-test checks who else reaches it).
log "assert: kubelet probes pass a deny-all ingress NetworkPolicy on a primary network"
koc apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: deny-admin
  namespace: udn-1
spec:
  podSelector:
    matchLabels:
      app: admin
  policyTypes: [Ingress]
---
apiVersion: v1
kind: Pod
metadata:
  name: admin
  namespace: udn-1
  labels:
    app: admin
spec:
  restartPolicy: Never
  containers:
  - name: admin
    image: ${util_img}
    env:
    - name: POD_IP
      valueFrom:
        fieldRef:
          fieldPath: status.podIP
    command: ["/bin/bash", "-c", "exec python3 -m http.server 19099 --bind \"\${POD_IP}\""]
    readinessProbe:
      httpGet:
        port: 19099
      periodSeconds: 5
EOF
admin_ready() {
    [ "$(koc -n udn-1 get pod admin -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]
}
if wait_for 180 "udn-1/admin Ready under a deny-all ingress policy" admin_ready; then
    admin_pod_ip="$(koc -n udn-1 get pod admin -o jsonpath='{.status.podIP}')"
    admin_udn_ip="$(udn_ip udn-1 admin)"
    log "observe: udn-1/admin status.podIP ${admin_pod_ip}, ovn-udn1 ${admin_udn_ip}"
    case "${admin_pod_ip}" in 10.42.*) ;; *)
        echo "ERROR: status.podIP is '${admin_pod_ip}', want the default network (10.42.x)" >&2
        udn_failed="${udn_failed} podip-network" ;;
    esac
    [ "${admin_pod_ip}" != "${admin_udn_ip}" ] || udn_failed="${udn_failed} podip-is-udn"
else
    koc -n udn-1 describe pod admin >&2 || true
    udn_failed="${udn_failed} probe-under-deny"
fi
koc -n udn-1 delete networkpolicy deny-admin >/dev/null

[ -z "${udn_failed}" ] || { echo "ERROR: primary network checks failed:${udn_failed}" >&2; exit 1; }

log "assert: the embedded portail image starts from cri-o's store (pull policy Never)"
portail_ref="$(vssh awk '{print $2}' /usr/lib/embedded-images/manifest | grep '/portail:' | head -1)"
koc apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: portail-probe
spec:
  restartPolicy: Never
  containers:
  - name: portail
    image: ${portail_ref}
    imagePullPolicy: Never
EOF
# Portail needs site config to be useful; the claim under test is that
# kubelet can start a container from the embedded image without any
# registry, so only failures of that mechanism are rejected.
ok=false
for _ in $(seq 24); do
    state="$(koc get pod portail-probe -o jsonpath='{.status.containerStatuses[0].state}' 2>/dev/null || true)"
    case "${state}" in
        *ErrImageNeverPull*|*CannotRun*|*CreateContainerError*|*StartError*)
            echo "ERROR: embedded portail image did not start: ${state}" >&2
            koc describe pod portail-probe >&2 || true
            exit 1 ;;
        *running*|*terminated*) ok=true; break ;;
    esac
    sleep 5
done
${ok} || {
    echo "ERROR: portail container never started" >&2
    koc describe pod portail-probe >&2 || true
    exit 1
}

# On the upgrade path the previous release may have run the router: the
# candidate must delete it. With it gone, the greenboot gate below is the
# regression cover for patch 0005, the quiet-journal check for 0003.
no_router() {
    local ns
    ns="$(koc get namespace openshift-ingress --ignore-not-found -o name)" && [ -z "${ns}" ]
}
wait_for 180 "router-free cluster (openshift-ingress gone)" no_router || {
    koc -n openshift-ingress get all >&2 || true
    exit 1
}

# The kustomizer applies the CRDs after the core is up and retries, so the
# first attempts can race it.
routes_accepted() {
    koc apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1alpha2
kind: TCPRoute
metadata:
  name: tcproute-probe
spec:
  parentRefs:
  - name: probe
  rules:
  - backendRefs:
    - name: probe
      port: 9
---
apiVersion: gateway.networking.k8s.io/v1alpha2
kind: UDPRoute
metadata:
  name: udproute-probe
spec:
  parentRefs:
  - name: probe
  rules:
  - backendRefs:
    - name: probe
      port: 9
EOF
}
wait_for 180 "TCPRoute and UDPRoute accepted" routes_accepted || {
    koc get crd -o name | grep gateway.networking >&2 || true
    vssh journalctl -u microshift --no-pager | grep -i kustomiz | tail -20 >&2 || true
    exit 1
}

# portail at the embedded version, installed from its own deploy/install as a
# site does (da2). On 443, an HTTPS listener terminates *.gw.test while a TLS
# listener passes the exact idm.gw.test through, chosen by SNI: Named mode
# with Kanidm relies on the pair. The client is the runner, through QEMU's
# forward to the node's 443, where MicroShift's LoadBalancer controller puts
# the Gateway's Service.
log "assert: portail on 443 terminates HTTPS for *.gw.test and passes idm.gw.test through"
gw="${WORKDIR}/portail"
mkdir -p "${gw}"
portail_tag="${portail_ref%%@*}"
portail_tag="${portail_tag##*:}"
for f in crds/gatewayparameters.yaml crds/ratelimitpolicy.yaml install/namespace.yaml \
        install/rbac.yaml install/controller.yaml install/gatewayclass.yaml; do
    curl -fsSL --retry 3 -o "${gw}/${f##*/}" \
        "https://raw.githubusercontent.com/epheo/portail/v${portail_tag}/deploy/${f}"
done
# Upstream names the registry image, untagged: the node holds only the
# embedded copy, for the controller and the data planes it provisions.
sed -i -e "s|image: ghcr.io/epheo/portail\(:.*\)\?$|image: ${portail_ref}|" \
    -e "s|args: \[controller\]|args: [controller, --dataplane-image=${portail_ref}]|" "${gw}/controller.yaml"
grep -qF "image: ${portail_ref}" "${gw}/controller.yaml" &&
    grep -qF "args: [controller, --dataplane-image=${portail_ref}]" "${gw}/controller.yaml" || {
    echo "ERROR: portail's deploy/install/controller.yaml changed shape: set the embedded image by hand" >&2
    exit 1
}
yamls() { local f; for f; do echo ---; cat "${gw}/${f}"; done; }
yamls gatewayparameters.yaml ratelimitpolicy.yaml | koc apply --server-side -f - >/dev/null
koc wait --for=condition=Established --timeout=60s \
    crd/gatewayparameters.portail.epheo.eu crd/ratelimitpolicies.portail.epheo.eu >/dev/null
yamls namespace.yaml rbac.yaml controller.yaml gatewayclass.yaml | koc apply --server-side -f - >/dev/null

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=*.gw.test" \
    -addext "subjectAltName=DNS:*.gw.test" -keyout "${gw}/gw.key" -out "${gw}/gw.crt" 2>/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=idm.gw.test \
    -addext "subjectAltName=DNS:idm.gw.test" -keyout "${gw}/idm.key" -out "${gw}/idm.crt" 2>/dev/null
# One plain HTTP backend for the terminated name, one TLS backend with its own
# certificate for the passed-through one.
gw_server="$(sed 's/^/      /' <<'PY'
import http.server, ssl, sys
body = sys.argv[1].encode() + b"\n"
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
s = http.server.ThreadingHTTPServer(("", int(sys.argv[2])), H)
if len(sys.argv) > 3:
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    c.load_cert_chain(sys.argv[3] + "/tls.crt", sys.argv[3] + "/tls.key")
    # The handshake in the request thread: a silent client blocks only itself.
    s.socket = c.wrap_socket(s.socket, server_side=True, do_handshake_on_connect=False)
s.serve_forever()
PY
)"
koc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: gw-probe
  labels:
    pod-security.kubernetes.io/enforce: privileged
---
apiVersion: v1
kind: Secret
metadata:
  name: gw-tls
  namespace: portail-system
type: kubernetes.io/tls
data:
  tls.crt: $(base64 -w0 "${gw}/gw.crt")
  tls.key: $(base64 -w0 "${gw}/gw.key")
---
apiVersion: v1
kind: Secret
metadata:
  name: idm-tls
  namespace: gw-probe
type: kubernetes.io/tls
data:
  tls.crt: $(base64 -w0 "${gw}/idm.crt")
  tls.key: $(base64 -w0 "${gw}/idm.key")
---
apiVersion: v1
kind: Pod
metadata:
  name: backends
  namespace: gw-probe
  labels:
    app: gw-backends
spec:
  containers:
  - name: web
    image: ${util_img}
    command:
    - python3
    - -c
    - |
${gw_server}
    - web
    - "8080"
  - name: idm
    image: ${util_img}
    command:
    - python3
    - -c
    - |
${gw_server}
    - idm
    - "8443"
    - /tls
    volumeMounts:
    - name: idm-tls
      mountPath: /tls
  volumes:
  - name: idm-tls
    secret:
      secretName: idm-tls
---
apiVersion: v1
kind: Service
metadata:
  name: web
  namespace: gw-probe
spec:
  selector:
    app: gw-backends
  ports:
  - port: 80
    targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: idm
  namespace: gw-probe
spec:
  selector:
    app: gw-backends
  ports:
  - port: 443
    targetPort: 8443
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: edge-probe
  namespace: portail-system
spec:
  gatewayClassName: portail
  listeners:
  - name: https
    port: 443
    protocol: HTTPS
    hostname: "*.gw.test"
    tls:
      mode: Terminate
      certificateRefs:
      - name: gw-tls
    allowedRoutes:
      namespaces:
        from: All
  - name: idm
    port: 443
    protocol: TLS
    hostname: idm.gw.test
    tls:
      mode: Passthrough
    allowedRoutes:
      namespaces:
        from: All
      kinds:
      - kind: TLSRoute
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: web
  namespace: gw-probe
spec:
  parentRefs:
  - name: edge-probe
    namespace: portail-system
    sectionName: https
  hostnames:
  - app.gw.test
  rules:
  - backendRefs:
    - name: web
      port: 80
---
apiVersion: gateway.networking.k8s.io/v1alpha2
kind: TLSRoute
metadata:
  name: idm
  namespace: gw-probe
spec:
  parentRefs:
  - name: edge-probe
    namespace: portail-system
    sectionName: idm
  hostnames:
  - idm.gw.test
  rules:
  - backendRefs:
    - name: idm
      port: 443
EOF

gw_diag() {
    koc -n portail-system get gateway edge-probe -o yaml >&2 || true
    koc -n gw-probe get httproute,tlsroute -o yaml >&2 || true
    koc -n portail-system get pods,services -o wide >&2 || true
    koc -n gw-probe get pods -o wide >&2 || true
    koc -n portail-system logs deployment/portail-controller --tail=50 >&2 || true
    koc -n portail-system logs deployment/portail-edge-probe --tail=50 >&2 || true
    log "observe: app.gw.test from the node: $(observe vssh curl -ksS -o /dev/null --max-time 5 \
        --resolve "app.gw.test:443:${node_ip}" https://app.gw.test/)"
}
gw_lb_is_node() {
    [ "$(koc -n portail-system get service portail-edge-probe \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}')" = "${node_ip}" ]
}
wait_for 300 "the Gateway's LoadBalancer Service at the node IP ${node_ip}" gw_lb_is_node || { gw_diag; exit 1; }
# Each name verifies only against its own certificate: the Gateway's proves
# portail terminated, idm's proves the backend did, which only it holds.
gw_get() { # gw_get HOST CA
    curl -fsS --max-time 5 --cacert "$2" --resolve "$1:${GATEWAY_FWD}:127.0.0.1" \
        -H "Host: $1" "https://$1:${GATEWAY_FWD}/"
}
gw_serves() {
    [ "$(gw_get app.gw.test "${gw}/gw.crt")" = web ] && [ "$(gw_get idm.gw.test "${gw}/idm.crt")" = idm ]
}
wait_for 180 "app.gw.test terminated by portail, idm.gw.test passed through, both on 443" gw_serves || {
    log "observe: app.gw.test: $(gw_get app.gw.test "${gw}/gw.crt" 2>&1 | tail -1)"
    log "observe: idm.gw.test: $(gw_get idm.gw.test "${gw}/idm.crt" 2>&1 | tail -1)"
    gw_diag
    exit 1
}

log "assert: RBAC answers as OpenShift 5.0's, experimental routes too (src/rbac)"
koc create rolebinding rbac-probe-view --clusterrole=view --user=rbac-viewer -n default \
    --dry-run=client -o yaml | koc apply -f - >/dev/null
koc create rolebinding rbac-probe-edit --clusterrole=edit --user=rbac-editor -n default \
    --dry-run=client -o yaml | koc apply -f - >/dev/null
koc create rolebinding rbac-probe-admin --clusterrole=admin --user=rbac-admin -n default \
    --dry-run=client -o yaml | koc apply -f - >/dev/null
# The aggregation controller folds the pieces into basic-user, view, edit
# and admin after manifests.d applies them.
can() { [ "$(koc auth can-i "$@" 2>/dev/null)" = yes ]; }
rbac_parity() {
    can list storageclasses.storage.k8s.io --as=rbac-anyone --as-group=system:authenticated &&
        can list volumesnapshotclasses.snapshot.storage.k8s.io --as=rbac-anyone --as-group=system:authenticated &&
        can list httproutes.gateway.networking.k8s.io -n default --as=rbac-viewer &&
        ! can create httproutes.gateway.networking.k8s.io -n default --as=rbac-viewer &&
        can create httproutes.gateway.networking.k8s.io -n default --as=rbac-editor &&
        can create tlsroutes.gateway.networking.k8s.io -n default --as=rbac-editor &&
        can create tcproutes.gateway.networking.k8s.io -n default --as=rbac-editor &&
        can list udproutes.gateway.networking.k8s.io -n default --as=rbac-viewer &&
        can list network-attachment-definitions.k8s.cni.cncf.io -n default --as=rbac-admin &&
        ! can list network-attachment-definitions.k8s.cni.cncf.io -n default --as=rbac-editor &&
        # OpenShift leaves EgressFirewall to cluster admins; dotvirt grants it
        # to project admins with a role of its own, which relies on this.
        ! can create egressfirewalls.k8s.ovn.org -n default --as=rbac-admin &&
        can create userdefinednetworks.k8s.ovn.org -n default --as=rbac-editor &&
        can list userdefinednetworks.k8s.ovn.org -n default --as=rbac-viewer &&
        ! can create userdefinednetworks.k8s.ovn.org -n default --as=rbac-viewer &&
        # OVN-K's host-network-namespace, whose label NetworkPolicies admit
        # host-network sources by (a host-network Gateway data plane).
        koc get namespace -l policy-group.network.openshift.io/host-network -o name | grep -qx namespace/openshift-host-network
}
wait_for 180 "RBAC answers as OpenShift's" rbac_parity || {
    koc get clusterrole basic-user view edit admin -o name >&2 || true
    vssh journalctl -u microshift --no-pager | grep -i kustomiz | tail -20 >&2 || true
    exit 1
}

# CVE-2020-8554: a Service's spec.externalIPs would let a project claim any
# address. OpenShift's ExternalIPRanger, with no allowed CIDR, refuses them to
# anyone who cannot create services/externalips; a project admin cannot.
log "assert: a project admin can create a Service, but not one with externalIPs"
eip_service() { # eip_service EXTERNAL_IPS_JSON: a server-side dry run as rbac-admin
    koc -n default create --dry-run=server --as=rbac-admin -o name -f - <<EOF
{"apiVersion": "v1", "kind": "Service", "metadata": {"name": "eip-probe"},
 "spec": {"ports": [{"port": 80}], "externalIPs": $1}}
EOF
}
eip_service '[]' >/dev/null
if out="$(eip_service '["192.0.2.10"]' 2>&1)"; then
    echo "ERROR: rbac-admin set spec.externalIPs: ${out}" >&2; exit 1
fi
grep -qi 'externalIP' <<<"${out}" || { echo "ERROR: unexpected refusal: ${out}" >&2; exit 1; }

# OVN-K reads the label at namespace creation only: adding or removing it
# later would move running pods' network under them.
log "assert: a namespace's primary-network label is frozen once it exists"
label_frozen() {
    local out
    out="$(koc label namespace efw-probe k8s.ovn.org/primary-user-defined-network= --dry-run=server 2>&1 || true)"
    grep -q 'cannot be added/removed' <<<"${out}"
}
wait_for 60 "the primary-network label to be refused on efw-probe" label_frozen || {
    koc get validatingadmissionpolicy,validatingadmissionpolicybinding >&2 || true
    exit 1
}

# apiServer.authenticationConfig (patches/0014), as a site layer sets it: a
# file and a config.d drop-in. Keys and tokens are made on this host; the
# issuer serves discovery and keys from a host-network pod, which the
# apiserver reaches as it would a site's identity provider.
log "assert: the apiserver takes JWTs through apiServer.authenticationConfig"
oidc="${WORKDIR}/oidc"
mkdir -p "${oidc}"
iss="https://${node_ip}:18443"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=oidc-probe \
    -addext "subjectAltName=IP:${node_ip}" -keyout "${oidc}/tls.key" -out "${oidc}/tls.crt" 2>/dev/null
openssl genrsa -out "${oidc}/jwt.key" 2048 2>/dev/null
python3 -I - "${oidc}" "${iss}" <<'PY'
import base64, json, subprocess, sys, time
d, iss = sys.argv[1], sys.argv[2]
def b64(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()
mod = subprocess.run(["openssl", "rsa", "-in", f"{d}/jwt.key", "-noout", "-modulus"],
                     check=True, capture_output=True, text=True).stdout.strip().split("=", 1)[1]
with open(f"{d}/jwks.json", "w") as f:
    json.dump({"keys": [{"kty": "RSA", "alg": "RS256", "use": "sig", "kid": "probe",
                         "n": b64(bytes.fromhex(mod)), "e": "AQAB"}]}, f)
with open(f"{d}/discovery.json", "w") as f:
    json.dump({"issuer": iss, "jwks_uri": iss + "/jwks",
               "id_token_signing_alg_values_supported": ["RS256"]}, f)
now = int(time.time())
head = b64(json.dumps({"alg": "RS256", "kid": "probe", "typ": "JWT"}).encode())
body = b64(json.dumps({"iss": iss, "aud": "microshift-probe", "sub": "probe-alice",
                       "preferred_username": "alice", "groups": ["/team-a"],
                       "iat": now, "exp": now + 7200}).encode())
sig = subprocess.run(["openssl", "dgst", "-sha256", "-sign", f"{d}/jwt.key"],
                     input=f"{head}.{body}".encode(), check=True, capture_output=True).stdout
with open(f"{d}/token", "w") as f:
    f.write(f"{head}.{body}.{b64(sig)}")
PY
cat > "${oidc}/server.py" <<'PY'
import http.server, ssl
docs = {"/.well-known/openid-configuration": open("/issuer/discovery.json", "rb").read(),
        "/jwks": open("/issuer/jwks.json", "rb").read()}
class Handler(http.server.BaseHTTPRequestHandler):
    # Keep-alive: the client closes, so it never sees the server drop TLS
    # without a close_notify, which OpenSSL 3 clients report as an error.
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        body = docs.get(self.path, b"")
        self.send_response(200 if body else 404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
server = http.server.ThreadingHTTPServer(("", 18443), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("/issuer/tls.crt", "/issuer/tls.key")
server.socket = ctx.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
# auth_config PREFIX: the site's file, mapping claims under PREFIX. A claim
# is typed any in CEL: dyn() makes the groups list one map() can range over.
auth_config() {
    cat <<EOF
apiVersion: apiserver.config.k8s.io/v1
kind: AuthenticationConfiguration
jwt:
- issuer:
    url: ${iss}
    audiences: [microshift-probe, another-audience]
    audienceMatchPolicy: MatchAny
    certificateAuthority: |
$(sed 's/^/      /' "${oidc}/tls.crt")
  claimMappings:
    username:
      expression: '"$1" + claims.preferred_username'
    groups:
      expression: 'dyn(claims.groups).map(g, "$1" + g)'
EOF
}
# A token, not the admin client certificate, which would win over it.
whoami_as() {
    vssh oc --kubeconfig=/dev/null --server=https://127.0.0.1:6443 --insecure-skip-tls-verify \
        --token="$1" auth whoami -o json
}
# oidc_user PREFIX: the probe token maps to PREFIXalice in group PREFIX/team-a.
oidc_user() {
    local who
    who="$(whoami_as "$(cat "${oidc}/token")" 2>/dev/null)" || return 1
    [ "$(jq -r .status.userInfo.username <<<"${who}")" = "$1alice" ] &&
        jq -e --arg g "$1/team-a" '.status.userInfo.groups | index($g) and index("system:authenticated")' \
            <<<"${who}" >/dev/null
}
auth_config kc: | vssh tee /etc/microshift/oidc-probe.yaml >/dev/null
printf 'apiServer:\n  authenticationConfig: /etc/microshift/oidc-probe.yaml\n' \
    | vssh tee /etc/microshift/config.d/90-oidc-probe.yaml >/dev/null
# The issuer pod does not exist yet: the apiserver must start without it.
vssh systemctl restart microshift.service
wait_microshift
settled() { [ -z "$(unsettled_pods)" ] && rollouts_done; }
wait_for 600 "pods settled after the restart" settled || { unsettled_pods >&2; exit 1; }
if oidc_user kc:; then
    echo "ERROR: the probe token authenticates while its issuer is down" >&2
    exit 1
fi

koc create namespace oidc-probe --dry-run=client -o yaml | koc apply -f - >/dev/null
koc label namespace oidc-probe pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
# Controllers just restarted: a pod in a new namespace is refused until its
# default ServiceAccount exists.
wait_for 120 "oidc-probe's default ServiceAccount" koc -n oidc-probe get serviceaccount default || exit 1
for f in tls.crt tls.key discovery.json jwks.json server.py; do
    vssh tee "/var/tmp/oidc-probe-${f}" < "${oidc}/${f}" >/dev/null
done
koc -n oidc-probe create secret generic issuer \
    --from-file=tls.crt=/var/tmp/oidc-probe-tls.crt --from-file=tls.key=/var/tmp/oidc-probe-tls.key \
    --from-file=discovery.json=/var/tmp/oidc-probe-discovery.json \
    --from-file=jwks.json=/var/tmp/oidc-probe-jwks.json --from-file=server.py=/var/tmp/oidc-probe-server.py >/dev/null
koc apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: issuer
  namespace: oidc-probe
spec:
  hostNetwork: true
  restartPolicy: Never
  containers:
  - name: issuer
    image: ${util_img}
    command: ["python3", "/issuer/server.py"]
    volumeMounts:
    - name: issuer
      mountPath: /issuer
  volumes:
  - name: issuer
    secret:
      secretName: issuer
EOF
wait_pod_running issuer oidc-probe
wait_for 180 "the probe token to authenticate as kc:alice in kc:/team-a" oidc_user kc: || {
    whoami_as "$(cat "${oidc}/token")" >&2 || true
    vssh journalctl -u microshift --no-pager | grep -i -e jwt -e oidc -e authenticat | tail -20 >&2 || true
    exit 1
}

log "assert: client certificates and ServiceAccount tokens still authenticate"
koc get node >/dev/null
sa_user="$(whoami_as "$(koc -n default create token default --duration=10m)" | jq -r .status.userInfo.username)"
[ "${sa_user}" = system:serviceaccount:default:default ] || {
    echo "ERROR: a ServiceAccount token authenticates as '${sa_user}'" >&2
    exit 1
}

log "assert: an edit to the authentication file applies without a restart"
pid="$(vssh systemctl show -p MainPID --value microshift.service)"
auth_config kc2: | vssh sh -c 'cat > /etc/microshift/oidc-probe.yaml.new && mv /etc/microshift/oidc-probe.yaml.new /etc/microshift/oidc-probe.yaml'
wait_for 180 "the probe token to authenticate as kc2:alice" oidc_user kc2: || exit 1
[ "$(vssh systemctl show -p MainPID --value microshift.service)" = "${pid}" ] || {
    echo "ERROR: microshift.service restarted while the file was edited" >&2
    exit 1
}

if [ -n "${UPGRADE_FROM}" ]; then
    log "assert: data survived the upgrade (/var file + etcd object)"
    vssh cat /var/upgrade-marker | grep -q pre-upgrade
    koc get configmap upgrade-marker -o jsonpath='{.data.probe}' | grep -q pre-upgrade

    # A rollback can only restore what the candidate backed up, and a version
    # file still at the old release means the data was never migrated.
    want_version="${USHIFT_GITREF%%-*}"
    log "assert: data version is ${want_version} (was ${pre_version})"
    post_version="$(vssh jq -r .version /var/lib/microshift/version)"
    [ "${post_version}" = "${want_version}" ] || {
        echo "ERROR: data version is '${post_version}', expected '${want_version}'" >&2
        exit 1
    }

    log "assert: the pre-upgrade data was backed up as ${pre_backup}"
    vssh test -d "/var/lib/microshift-backups/${pre_backup}" || {
        echo "ERROR: no backup of the pre-upgrade data" >&2
        vssh ls -la /var/lib/microshift-backups >&2 || true
        exit 1
    }
fi

# The log line alone is implementation-specific; boot_success=1 in grubenv
# below is the actual contract.
wait_for 300 "greenboot GREEN on this boot" greenboot_green || {
    vssh journalctl -b -u greenboot-healthcheck --no-pager | tail -30 || true
    exit 1
}

log "assert: grubenv records boot_success=1"
vssh grub2-editenv list | grep -q 'boot_success=1'

# multinode-test proves the follow itself; this is the controller's half on
# every lane, read with a kubelet's credential as a worker reads it.
want_image="$(vssh bootc status --json | jq -r '.status.booted.image
    | (.image.image | sub("@.*$"; "") | sub(":[^:/]*$"; "")) + "@" + .imageDigest')"
published_image() {
    [ "$(vssh oc --kubeconfig /var/lib/microshift/resources/kubelet/kubeconfig \
        -n kube-public get configmap microshift-update -o jsonpath='{.data.image}')" = "${want_image}" ]
}
wait_for 180 "kube-public/microshift-update to name ${want_image}" published_image || {
    vssh journalctl -b -u microshift-update-publish --no-pager | tail -20 || true
    exit 1
}

log "assert: a node's own credential names it, reads the Volumes, and may take the free update lock"
NODE_KCFG=/var/lib/microshift/resources/kubelet/kubeconfig
vssh oc --kubeconfig "${NODE_KCFG}" auth whoami -o jsonpath='{.status.userInfo.username}' \
    | grep '^system:node:' >/dev/null
vssh oc --kubeconfig "${NODE_KCFG}" get volumes.r-drbd.io -o name >/dev/null
lock_holder="$(vssh oc --kubeconfig "${NODE_KCFG}" -n kube-public get configmap microshift-update-lock \
    -o jsonpath='{.data.holder}')"
[ -z "${lock_holder}" ] || { echo "ERROR: the update lock is held by '${lock_holder}'" >&2; exit 1; }
# A server dry run passes admission too: auth can-i would miss NodeRestriction,
# which refuses a node every Lease but its own.
vssh sh -c "oc --kubeconfig ${NODE_KCFG} -n kube-public get configmap microshift-update-lock -o json \
    | oc --kubeconfig ${NODE_KCFG} replace --dry-run=server -f -" >/dev/null

log "assert: no failed systemd units"
failed="$(vssh systemctl --failed --no-legend | wc -l)"
[ "${failed}" -eq 0 ] || {
    echo "ERROR: ${failed} systemd unit(s) failed:" >&2
    vssh systemctl --failed >&2 || true
    exit 1
}

# Regression cover for patches 0002/0003 ("logs are signal, not noise"):
# both fail as runaway journal volume, and both could silently return if a
# bump lets a patch apply cleanly against code that moved. 500 lines/2m is
# about 10x quiet steady state and 100x under a hot loop. No message-text
# greps: wording changes across the auto-bumped z-streams. The fresh lane
# runs the same binary, so the upgrade lanes skip the 2m wait.
if [ -z "${UPGRADE_FROM}" ]; then
    log "assert: journal is quiet at steady state (2m window)"
    sleep 120
    lines="$(vssh journalctl --since=-2min --no-pager | wc -l)"
    [ "${lines}" -lt 500 ] || {
        echo "ERROR: ${lines} journal lines in 2m, log noise regression?" >&2
        vssh journalctl --since=-2min --no-pager | tail -40 || true
        exit 1
    }
fi

# patches/0015: without a default route the node IP must stay br-ex's across
# a reboot, when Open vSwitch recreates br-ex and OVN-K's ports in any order.
# Only the fresh lane runs without one: restrict=on drops slirp's gateway.
if [ -z "${UPGRADE_FROM}" ]; then
    log "assert: across a reboot without a default route, the node IP stays br-ex's"
    # Captured first: an ssh failure must fail the check, not read as empty.
    routes="$(vssh ip -4 route show default)" || { echo "ERROR: cannot read the VM's routes" >&2; exit 1; }
    [ -z "${routes}" ] || {
        echo "ERROR: the fresh lane has a default route; it no longer covers the fallback" >&2; exit 1; }
    reboot_boot_id="$(vssh cat /proc/sys/kernel/random/boot_id)"
    rebooted() {
        local id
        id="$(vssh cat /proc/sys/kernel/random/boot_id)"
        [ -n "${id}" ] && [ "${id}" != "${reboot_boot_id}" ]
    }
    mp0_addressed() { vssh ip -4 -o addr show dev ovn-k8s-mp0 | grep -q ' inet '; }
    vssh reboot || true
    wait_for 600 "VM back from the reboot" rebooted
    wait_microshift
    wait_for 300 "OVN-K's management port address on this boot" mp0_addressed
    # sysconfwatch compares the node IP every 5s and restarts MicroShift on a change.
    sleep 30
    node_ip="$(koc get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
    vssh ip -4 -o addr show dev br-ex | grep -qF " ${node_ip}/" || {
        echo "ERROR: after the reboot the node IP is ${node_ip}, not br-ex's" >&2; exit 1; }
    journal="$(vssh journalctl -b -u microshift.service --no-pager)" || {
        echo "ERROR: cannot read MicroShift's journal" >&2; exit 1; }
    # sysconfwatch restarts on a changed node IP and on none found.
    restarts="$(grep -cE 'IP address has changed|Cannot find a host IP' <<<"${journal}" || true)"
    [ "${restarts}" = 0 ] || {
        echo "ERROR: MicroShift restarted ${restarts} time(s) for its node IP after the reboot" >&2; exit 1; }
fi

log "VM ${UPGRADE_FROM:+UPGRADE }TEST PASSED"
