#!/bin/bash
# add:    point dnf at the CentOS Stream compose this base image was built
#         from, next to the mirror.
# remove: drop it again; the shipped image keeps the base's repos only.
# age:    log how old the base is; warn in CI once it looks stalled.
#
# A fresh base carries builds the mirror trails by days. dnf then resolves to
# the mirror's older builds: kernel-devel for the base kernel is missing, and
# installs downgrade base packages out of step with their libraries
# (src/rpm/base-rpms.sh). The compose's packages carry the same CentOS key.
set -euo pipefail

REPO=/etc/yum.repos.d/base-compose.repo
STALE_DAYS=30

compose_id() {
    local compose
    compose="$(sed -n 's/.*"redhat.compose-id": "\([^"]*\)".*/\1/p' /usr/share/buildinfo/labels.json)"
    [ -n "${compose}" ] || {
        echo "ERROR: no redhat.compose-id in /usr/share/buildinfo/labels.json" >&2
        exit 1
    }
    echo "${compose}"
}

case "${1:-}" in
add)
    compose="$(compose_id)"
    # CentOS-Stream-10-20261110.0 lives under stream-10/.
    major="$(echo "${compose}" | sed -n 's/^CentOS-Stream-\([0-9]*\)-.*/\1/p')"
    url="https://composes.stream.centos.org/stream-${major}/production/${compose}/compose"
    # Composes are kept about two weeks; an older base is behind the mirror,
    # which the base stage's upgrade covers. Only a 404 means gone: on any
    # other failure the repos stay, so a compose the build needs is not
    # dropped by a network blip.
    code="$(curl -sS -o /dev/null -w '%{http_code}' --retry 3 \
        "${url}/BaseOS/$(uname -m)/os/repodata/repomd.xml" || true)"
    if [ "${code}" = 404 ]; then
        echo "base compose ${compose} is gone from composes.stream.centos.org: dnf takes the mirror alone"
        rm -f "${REPO}"
        exit 0
    fi
    for r in BaseOS AppStream; do
        printf '%s\n' "[base-compose-${r,,}]" \
            "name=${r} of ${compose}, the compose this base was built from" \
            "baseurl=${url}/${r}/\$basearch/os/" \
            'gpgcheck=1' \
            'gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-centosofficial-SHA256' \
            'skip_if_unavailable=1' ''
    done > "${REPO}"
    ;;
remove)
    rm -f "${REPO}"
    ;;
age)
    compose="$(compose_id)"
    day="$(echo "${compose}" | sed -n 's/^CentOS-Stream-[0-9]*-\([0-9]\{8\}\)\..*/\1/p')"
    [ -n "${day}" ] || { echo "base compose ${compose}: no date in its id"; exit 0; }
    days=$(( ($(date -u +%s) - $(date -u -d "${day}" +%s)) / 86400 ))
    echo "base compose ${compose}, ${days} days old"
    # Past a month, the upgrade layer carries much of the OS: time to build
    # the base from the repos (bootc-base-imagectl build-rootfs) instead.
    if [ "${days}" -gt "${STALE_DAYS}" ]; then
        echo "::warning::base image is ${days} days old (${compose}); centos-bootc has not published since"
    fi
    ;;
*)
    echo "Usage: $0 add|remove|age" >&2
    exit 1
    ;;
esac
