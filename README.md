# Opinionated build of upstream MicroShift and OKD

From-source distribution of [MicroShift](https://github.com/openshift/microshift)
as a bootc OS image: CentOS Stream 10, native el10 RPMs.

Published at `ghcr.io/epheo/microshift`.

## The opinions

| Opinion | How |
|---|---|
| OVN-Kubernetes is the CNI | `microshift-networking` installed; no kindnet |
| The node's NIC is in br-ex, as on OpenShift | OpenShift's own `configure-ovs.sh`, NetworkManager and OVS settings, vendored from the payload's machine-config-operator (`src/ovs`), move the NIC holding the node IP, and its IP configuration, into br-ex at boot. `patches/0015` runs OVN-Kubernetes' shared gateway with OpenShift's `ipForwarding: Restricted`, and makes the node IP the kubernetes endpoint: pod egress leaves through OVN, never the host's routes. A node needs that NIC managed by NetworkManager; booted as a container, the image gives the runtime's NIC that profile itself (`microshift-container-nic`), so a container gets the same br-ex |
| OVN secondary networks work out of the box | `patches/0001` adds `enable-multi-network=true` to the ovnkube-config template at the source |
| Secondary networks take policies | `patches/0010` adds `enable-multi-networkpolicy=true` and the MultiNetworkPolicy CRD (taken at build time from the payload's cluster-network-operator) to MicroShift's own CRD list, applied before OVN starts: OVN-Kubernetes waits for it at start |
| Cluster-wide policies | `patches/0011` adds `enable-admin-network-policy=true`, the AdminNetworkPolicy and BaselineAdminNetworkPolicy CRDs (taken at build time from the payload's cluster-network-operator) to MicroShift's CRD list, and the OVN controller's rights to read them and write their status: a namespace's NetworkPolicy cannot override an admin Deny |
| Per-namespace egress rules | `patches/0012` turns on `enable-egress-firewall` and adds the EgressFirewall CRD (taken at build time from the payload's cluster-network-operator) to MicroShift's CRD list. CIDRs and DNS names work; wildcard names need DNSNameResolver, off here as in OpenShift 5.0's default |
| Multus enabled | `microshift-multus` (config.d toggle + cri-o default-network drop-in) |
| Primary networks per project | `patches/0016` turns on `enable-network-segmentation`, `enable-preconfigured-udn-addresses` and the cluster manager's `--enable-persistent-ips`, adds the UserDefinedNetwork, ClusterUserDefinedNetwork and IPAMClaim CRDs, and lets primary networks reach MicroShift's DNS Service. `patches/0017` moves OVN-K to OpenShift's masquerade subnets (`169.254.0.0/17`, `fd69::/112`), which hold one masquerade address per user-defined network; the firewall trusts `169.254.0.0/17`. `src/rbac` vendors OpenShift's UDN rights for edit and view and the policy that freezes `k8s.ovn.org/primary-user-defined-network` once a namespace exists. The 5.0 OVN-K needs one fix for MicroShift: `kubelet-cgroup-path` (ovn-kubernetes #6735, OpenShift 5.1), so kubelet probes reach primary-network pods from microshift.service. `src/ovn/build-ovnkube.sh` rebuilds the payload's own `ovnkube` with it and every OVN-K container runs that build. The script fails the build once the payload carries the fix, at the 5.1 crossing |
| Sign-in through a site's identity provider | `patches/0014` adds `apiServer.authenticationConfig`: the absolute path of a structured AuthenticationConfiguration file (JWT issuers, audiences, claim mappings), passed to kube-apiserver as `--authentication-config` and reloaded when it changes. A site layer ships the file and a `config.d` drop-in. Client certificates and ServiceAccount tokens keep working; the file must not configure `anonymous`, which MicroShift sets |
| Pods attach only to their namespace's networks | `patches/0013` runs Multus with namespace isolation, as OpenShift does: a pod may name NADs in its own namespace or in `network.multus.globalNamespaces` (default OpenShift's: `default`, `openshift-multus`, `openshift-sriov-network-operator`, `openshift-cnv`). A non-empty list replaces it; to share none, name an admin-only namespace such as `openshift-multus`, since Multus reads an empty list as `default` |
| A host NIC can go to a pod | the `host-device` CNI plugin, taken at build from the payload's own container-networking-plugins image (`src/cni`) and linked into Multus' `/run/cni/bin` at boot: a NetworkAttachmentDefinition hands a pod an SR-IOV VF or any host link |
| r-drbd is the storage driver | [r-drbd](https://github.com/epheo/r-drbd) (DRBD 9 on thin LVM) with its DRBD module built for the image kernel; local volumes on one node, replicated ones on three. See [Storage](#storage) |
| Air-gapped by default | the full MicroShift payload is embedded as a shared-blob OCI layout and imported into cri-o at boot — first boot needs no registry |
| [portail](https://github.com/epheo/portail) is the edge | its image is embedded and imported the same way; the router is off and the Gateway API experimental CRDs (TCPRoute, UDPRoute) ship with the image, see [The edge](#the-edge) |
| Updates must be safe | greenboot MicroShift health gate stays enabled; bootc rollback does the rest; no node retries an image greenboot rolled back, and workers follow the image the controller booted green, see [Multinode](#multinode-experimental) |
| Logs are signal, not noise | `patches/0002` (etcd logs every request at warn — missing threshold default) and `patches/0003` (router status watcher hot-loops when `ingress.status: Removed`) |
| Terminated pod GC is tunable | `patches/0009` adds `kubeControllerManager.terminatedPodGCThreshold`, the pod garbage collector's threshold (default unchanged, 12500). Graceful node shutdown leaves each pod it stops as `Error` until then, harmless since its replacement runs: set it lower where they pile up |
| Every image can be controller or worker | `microshift-profile` selects the role; `patches/0006`-`0008` add a worker mode where nodes hold no signing keys and OVN runs one interconnect zone per node |
| The firewall is on and role-scoped | firewalld enabled with `microshift-controlplane`/`microshift-node` services; etcd is never exposed |
| Headless and quiet | `bluetooth.service` and `fwupd-refresh.timer` masked; Red Hat client stack (`rhc`, `insights-client`, `subscription-manager`) removed: no radio daemon, no daily LVFS fetch, no registration nag or phone-home |
| Container mounts propagate, as on OpenShift | `/etc/containers/storage.conf` names the overlay driver and sets `skip_mount_home`, as OpenShift's machine-config-operator writes it. The el9 cri-o reads no `storage.conf.d`, where containers-common 6.x moved the driver: without this file it applies no overlay option, `nodev` included, and mounts its overlay home private, so a shim in its own mount namespace (Kata's runtime-rs) gets an empty rootfs |
| Native el10 | RPMs are built in a CentOS Stream 10 buildroot |

Everything site-specific (IPs, VLANs, NADs, hardware quirks, extra embedded
images) belongs in a derived image, not here. Site layers can drop additional
OCI archives + manifest lines under `/usr/lib/embedded-images/` and the boot
import service picks them up.
On the control plane, 30 minutes after each boot, `prune-embedded-images.timer`
removes the `localhost/embedded/*` tags that neither the booted, rollback nor
staged deployment ships and that no pod or workload template names.
It does not see names held elsewhere: ReplicationControllers, bare ReplicaSets,
KubeVirt containerDisks, operator environment variables.
A pinned deployment (`ostree admin pin`) re-imports its own tags when it boots.

## Storage

[r-drbd](https://github.com/epheo/r-drbd) provides block storage: local
volumes (`r-drbd-local`, one replica) on any node, synchronously replicated
ones (`r-drbd-replicated`) on three nodes, snapshots, and expansion. Its
manifests (`src/r-drbd/base`) and the DRBD module are pinned in `versions.env`.

Storage works out of the box on the same shape TopoLVM used: create volume
group `myvg1` with a thin pool named `thin`, and on its next start the node
declares it as an r-drbd Pool and makes `r-drbd-local` the default
StorageClass. Any other layout is declared as a Pool by the site; see r-drbd's
[pools](https://github.com/epheo/r-drbd/blob/main/docs/pools.md). Workers'
Pools are always declared by the site.

```sh
vgcreate myvg1 /dev/sdb
lvcreate --type thin-pool -l 90%FREE -n thin myvg1
```

Upgrading a node that ran TopoLVM changes nothing on its own: without a thin
pool in `myvg1`, no Pool is declared, TopoLVM keeps running and serving its
volumes, and stays the default class. To move, back up the volumes, create the
thin pool, restore onto `r-drbd-local`, then remove TopoLVM
(`oc delete namespace topolvm-system`, its CSIDriver and StorageClass).

### Secure Boot

Secure Boot loads only signed modules, and the DRBD module is built here.
CI signs it with the project key, the `KMOD_SIGNING_KEY` secret: one PEM
holding the key and its certificate. The certificate ships as
`/usr/lib/amorce/mok.der`: the installer queues it with
`mokutil --import`, and MokManager asks once, at the next start, for the
password the installer shows. Builds without the secret (forks, or
`make image` without `KMOD_KEY=key.pem`) ship unsigned modules and no
certificate, and need Secure Boot off.

The kernel trusts an enrolled key for modules only in its `.machine`
keyring, which takes CA certificates that sign certificates and nothing
else (`CONFIG_INTEGRITY_CA_MACHINE_KEYRING_MAX`). Make the key once, offline,
and keep it there:

```sh
openssl req -x509 -new -nodes -newkey rsa:3072 -sha256 -days 36500 \
    -subj "/CN=epheo microshift kernel modules/" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign" \
    -keyout key.pem -out cert.pem
cat key.pem cert.pem | gh secret set KMOD_SIGNING_KEY --env kmod-signing
```

- The secret lives in environment `kmod-signing`, whose deployment branches are `main` only, with no required reviewers (every build on `main` would wait): pull requests build unsigned.
- No repository secret may share its name: a job outside the environment reads that one, so pull requests would get it.
- A build on `main` without it fails: an unsigned module would not load on Secure Boot nodes, and every update would roll back.
- The key is for good: a new one means enrolling it through MokManager at every node's console; until then their updates roll back.

## The edge

portail replaces the OpenShift router.
`/etc/microshift/config.d/00-ingress-removed.yaml` turns the router off.
Upgrading an install that ran the router deletes it on the next start.
Drop-ins override `/etc/microshift/config.yaml`: to bring the router back, set `ingress.status: Managed` in a drop-in that sorts after `00-ingress-removed.yaml`.
The router image stays embedded, so that works air-gapped.

The Gateway API CRDs ship with the image, experimental channel, pinned in `versions.env`: only that channel still serves TLSRoute, TCPRoute and UDPRoute at their alpha versions, which portail 0.3.0 watches.
They apply from `/usr/lib/microshift/manifests.d/000-gateway-api`, before any site kustomization, so site Gateways and routes find them.
Site layers must not ship their own copy: MicroShift re-applies every kustomization at each start, and the last one wins.

## How it builds

Three container stages, driven by `make` and pinned by `versions.env`:

1. **`packaging/srpm.Containerfile`** — clone `openshift/microshift` at the
   pinned ART tag, apply `patches/*.patch`, swap the pinned OCP payload image
   digests for the public OKD SCOS payload (`quay.io/okd/scos-release`),
   drop the subpackages it cannot build, build the SRPM.
2. **`packaging/rpm.Containerfile`** — rebuild the SRPM into el10 RPMs in a
   CentOS Stream 10 buildroot (`microshift_variant community`).
3. **`packaging/bootc.Containerfile`** — upgrade `centos-bootc:stream10` to
   today's CentOS Stream (it can stall upstream), build the DRBD module for
   that kernel, install the RPM selection and r-drbd, embed the MicroShift
   payload and portail, enable the boot import service and greenboot.

Runtime dependencies (cri-o, openvswitch, openshift-clients, …) come from the
public `mirror.openshift.com` dependencies repo of the pinned minor (el9
builds). Payload images come from the OKD release: public, no pull secret.

```sh
make srpm rpm image        # build everything (rootless podman is fine)
sudo make smoke            # quick check: boot as a privileged container, assert opinions
sudo make vm-test          # acceptance: bootc-image-builder -> qcow2 -> QEMU boot,
                           # asserts opinions + real bootc deployment + greenboot GREEN
sudo make vm-test-upgrade  # the same assertions after a real update: boot the
                           # previously published image, bootc switch to the
                           # candidate, reboot
sudo make multinode-test   # two-VM worker join: bootc deploy + firewalld +
                           # greenboot + the same cross-node dataplane asserts,
                           # then a controller update the worker follows
make version               # print the version string of the built RPMs
```

`vm-test` is the CI gate — it validates what the container smoke cannot:
bootloader, ostree deployment, boot ordering, greenboot actually gating
the boot, and the air-gapped contract (the fresh-install VM has zero
egress). Its opinion assertions are functional, not existence checks:
- the default r-drbd Pool comes up and a PVC with no class is provisioned and written;
- an OVN-K layer2 secondary network is attached through a
  NetworkAttachmentDefinition, a MultiNetworkPolicy cuts a pod off it, and
  removing the policy restores it;
- an AdminNetworkPolicy Deny does the same on the cluster network;
- an EgressFirewall Deny cuts one namespace off a node address, and
  removing it restores the path;
- AdminNetworkPolicy egress Denies to a networks peer and to a nodes peer
  do the same, and a NetworkPolicy overrides a BaselineAdminNetworkPolicy
  Deny;
- Multus attaches a pod to its own namespace's NAD and to `default`'s, and
  refuses another namespace's;
- two primary ClusterUserDefinedNetworks isolate their namespaces from each
  other and from the default network, each still reaches DNS and the API,
  a kubelet readiness probe reaches a primary-network pod while a shell on
  the node does not, and an IPAMClaim keeps a pod's address across a
  recreate;
- with `apiServer.authenticationConfig` set from a drop-in, MicroShift
  starts while the JWT issuer is down, a token from it then authenticates
  with a mapped username and groups, client certificates and ServiceAccount
  tokens still work, and an edit to the file applies without a restart;
- the router is not deployed;
- the embedded portail image starts from cri-o's store with pull policy
  Never, and a re-pointed embedded tag is re-imported;
- the prune removes an embedded tag nothing ships or names, and keeps one a
  scaled-to-zero Deployment names, the shipped tags, and on the upgrade
  lanes the rollback deployment's;
- the API accepts TCPRoute and UDPRoute objects;
- portail, installed from its own `deploy/install` at the embedded version,
  gets the node IP for its Gateway's LoadBalancer Service, and on 443
  terminates HTTPS for `*.gw.test` while passing `idm.gw.test` through to a
  backend that holds its own certificate, chosen by SNI, for a client
  outside the node;
- steady-state journal volume is capped (regression cover for the log-noise
  patches, which could silently go dead on a bump while still applying
  cleanly).

`vm-test-upgrade` runs the same suite on the update path every existing
install takes (boot the last published release, `bootc switch` to the
candidate, reboot), and also asserts that a file on `/var` and an etcd object
survived, that the data version moved to the candidate's, and that the
pre-upgrade data was backed up for a rollback. The upgrade itself is gated
before anything publishes. `smoke` remains the fast inner loop for local
iteration.

CI builds the image once per commit; `vm-test`, both upgrade lanes,
`multinode-test` and `smoke` (the image booted as a plain privileged podman
container, as dotvirt's CI runs it) then run in parallel on it, and
publishing waits for all of them. The VM lanes take QEMU and dnsmasq from a
Fedora image built with the candidate (`make ci-tools`), nothing from the
runner's Ubuntu packages. The RPM stages are reused from cache while their inputs (pins,
`patches/`, their Containerfiles and scripts, the buildroot image) are
unchanged.

## Versioning

Image tags: `<microshift-version>_g<commit>_<okd-tag>_epheo.<rev>`, with
every dash turned into an underscore, e.g.
`4.22.20_202610260627.p0_g9879ed9a_4.22.0_okd_scos.10_epheo.20`, plus the
moving tags `<minor>` (e.g. `4.22`) and `latest`. `EPHEO_REV` in
`versions.env` tracks changes to the patch/opinion set itself.

A minor tag stops moving once main crosses to the next minor: it gets no more
z-streams and no more weekly rebuilds. Follow `latest`, or a minor tag only as
long as you accept that.

## Release cadence

The build workflow checks daily for new z-stream tags, OKD stable payload
tags, and portail releases. A bump is committed to the `auto/bump` branch,
never straight to main: the same run builds it, VM-tests it, upgrade-tests it
from the previous release and the previous minor, and only then fast-forwards
main to it and publishes. A weekly run rebuilds even with unchanged pins to
pick up package-level (CVE) fixes. Minor (and any future major) crossings are
automatic too, one minor per run, gated on one condition: a stable OKD payload
of the new minor must exist. There is no manual step in the release process:
the CI gate is the judge. A bump that breaks the build leaves main on the last
green pins, opens an "auto-bump-red" issue, and fails again daily, in seconds,
until an input or main moves (for example once `patches/` is rebased).

A node configured with custom feature gates (`featureSet: CustomNoUpgrade`)
refuses to start after any minor or major change, and greenboot rolls it
back: such a node must not follow `latest`.

## Multinode (experimental)

Upstream's community multinode joins every node as a full control plane
replica, CA private keys included — and its OVN manifests still describe
the central-mode architecture that ovn-kubernetes removed, so a second
node of any kind never gets networking. This distribution ships a worker
role instead (`patches/0006`, `0007`): `microshift run --worker` starts
only the node services, the kubelet bootstraps its client cert from the
bootstrap kubeconfig and obtains its serving cert through a CSR approved
by a small controller on the control plane, and `add-node --worker`
takes only the kubelet client CA bundle the control plane publishes, so a
worker never holds signing material.
`patches/0008` replaces the multinode OVN manifests with its own to match
the shipped binary: every node runs its own interconnect zone (local OVN
databases, northd, ovn-controller, zone controller), the control plane keeps only
the cluster manager, and ovnkube authenticates with a service account
instead of a mounted kubeadmin kubeconfig. Zone pods get OpenShift's
node-limited role, not the controller's: a worker can write pod and node
status, and ConfigMaps only in `openshift-ovn-kubernetes`. Workers boot from the same
embedded payload, so joins are air-gapped too. One image serves both
roles:

```sh
# on the controller (default profile): a join kubeconfig, valid 1h
# (--duration); --address is the node IP (default) or a name its apiserver
# certificate covers
microshift worker-join-kubeconfig [--address <controller-addr>] > join.kubeconfig

# on each worker
microshift-profile worker
microshift add-node --worker --kubeconfig /path/to/join.kubeconfig
```

The join kubeconfig holds a token for `kube-system/microshift-worker-join`:
it can request node client certificates and read the kubelet client CA
bundle, nothing else. Until it expires it can request a certificate for any
node name, so delete it after the join. `add-node` removes its own copy when
it exits, whether the join succeeded or not (a failed join is simply
re-run). After the join the kubelet holds only its own rotating cert, and
workers keep their kubelet client CA current
from the CA the control plane publishes, so control-plane CA rotation does not
require a re-join. The greenboot gate stays enabled on workers: `microshift
healthcheck` detects the role and gates on the node being Ready in the cluster.

Updates: the controller leads, workers follow.
- The controller updates on bootc's own timer, like a single node.
- Once a boot is green, it publishes the image it booted, by digest, in
  `kube-public/microshift-update`.
- Every 5 minutes a worker switches to that image when it runs another one
  (`microshift-update-follow.timer`); bootc's own timer stays idle on workers.
- So a worker updates minutes after the controller and never before it, as
  the Kubernetes version skew policy requires, and never to an image the
  controller rolled back.
- Workers pull from the controller's repository: an air-gapped site that
  mirrors it sets a `registries.conf` mirror.
- Before it reboots into an update, the controller announces it: workers
  download it meanwhile, staged so that no reboot applies it before their
  turn. Until a worker has rebooted into it, its DaemonSet pods wait for
  images it does not hold yet, unless it can pull them: a timer run and a
  reboot, plus the turns of the workers before it.
- Any node records an image greenboot rolled back in
  `/var/lib/microshift-update/rolled-back`, and its updates skip that image
  until another one is published. A manual `bootc upgrade --apply` or
  `bootc switch` still applies it.
- A worker tracks a digest: after `microshift-profile controller`,
  `bootc switch` it to a tag to update on its own.
- One node at a time, the controller included: a node takes the lock
  `kube-public/microshift-update-lock` before it reboots into an update, and
  releases it as soon as it boots green again. A node that never comes back
  loses it after an hour.
- And only while no r-drbd Volume is Degraded or Provisioning: a second
  replica down could take a replicated volume below quorum. This is r-drbd's
  own rule for planned maintenance; a dead node therefore holds back every
  automatic update until its Volumes recover or are evicted.
- Backstop: a worker refuses to start a kubelet newer than the controller's
  apiserver, and greenboot rolls it back.

The firewall follows the profile (workers expose only kubelet and Geneve).
Note that upgrading a pre-existing install to this revision enables firewalld
if it was inactive: a site relying on previously open ports must add explicit
firewalld rules. Multinode remains upstream-unsupported and single-controller:
losing the controller means losing the cluster. Cluster-to-cluster (C2CC) routes reach pods
on the controller only: each worker is its own OVN zone, and the route manager
programs the controller's.

`multinode-test` gates the topology on two QEMU VMs: what the join token
and the worker's accounts may do, no signing material on the worker,
cross-node pod-to-pod, pod-to-service and cluster DNS on a real bootc
deployment with firewalld running and greenboot green on both roles, then a
controller update the worker follows by digest once the update lock is free,
and the update gate skipping a rolled-back image.

## Installer

The console installer (epheo/amorce) writes install media for
this image and any image built FROM it; this image's
`io.github.epheo.installer.*` labels offer it as the MicroShift purpose.
It only drives this image's own mechanisms, so an install without it
(`bootc install`, bootc-image-builder) loses nothing:

- Data disks: it wipes the disks chosen for data and records them in
  `/etc/amorce/data-disks.json`; at the first start
  `microshift-r-drbd-data-disks` runs the [Storage](#storage) recipe on
  them, once, and the default Pool follows. A plan of another layout is left
  to the image that asked for it (stornas mirrors pairs).
  It waits up to a minute for slow disks to appear, and tries again at the
  next start without them. A volume group it made but left bare (a start
  that stopped before the thin pool) gets the thin pool; any other `myvg1`
  stays untouched.
- Workers: a worker's installer masks MicroShift, so it never starts as a
  controller; its console then runs `microshift-profile worker`, unmasks and
  enables MicroShift, and `microshift add-node --worker` with a join
  kubeconfig the controller makes (`worker-join-kubeconfig`).
- Secure Boot: it enrolls the module certificate ([Secure Boot](#secure-boot)).
  Unsigned builds carry `io.github.epheo.installer.secure-boot=off`, which
  the installer warns about.
- Console: the image ships amorce's installed console (`AMORCE_IMAGE`,
  pinned by digest, bumped by hand), updated by bootc with everything else.
  It takes tty1: logins move behind enter or to alt+F2, the serial getty
  stays. Firewalld's `amorce` service opens 9190 (the site's reports and
  joins) and 2222 (the console over SSH, root's keys) in the public zone.
  An updated node whose public zone was changed locally, a worker for one,
  keeps its own zone: add `amorce` there by hand.

## Patch policy

`patches/` is a series applied on pristine upstream tags. Keep it short,
prefer asset/config patches over code patches, and upstream what can be
upstreamed. Every patch is rebase debt paid on each new pin.

Each patch is a `git format-patch` mail: its subject and body say why it
exists, what upstream does instead, and what test covers it. Work on the
series as commits, never by editing the files:

```sh
scripts/patches.sh tree /tmp/ushift     # upstream at the pin + one commit per patch
# edit in /tmp/ushift with plain git: commit --fixup + rebase -i --autosquash, reword...
scripts/patches.sh export /tmp/ushift   # write the commits back to patches/
scripts/patches.sh check                # apply on a pristine tag, as the SRPM stage does
```

After a bump to a new tag, `tree` stops at the first patch that no longer
applies (`git am --3way`, with the old base fetched for the 3-way merge):
resolve, `git am --continue`, then `export`. CI keeps applying with plain
`git apply`, so a patch that only applies by 3-way still fails the build.

microshift-etcd builds against its own vendored copy of MicroShift's `pkg/`.
The last patch regenerates it (`go mod vendor` in `etcd/`): redo it whenever
a patch changes `pkg/config` or `pkg/util`, or etcd runs on stale config code.

`export` writes a file that is mostly an upstream file as a copy plus hunks
(`--find-copies-harder -C75%`): the zones DaemonSet in `patches/0008` is
upstream's single-node master DaemonSet with the zone changes on top, so
upstream fixes to that file reach it on the next pin, and only a change
under one of the hunks needs a hand rebase.

## Credits

The build approach and several scripts under `src/` are adapted from
[microshift-io/microshift](https://github.com/microshift-io/microshift)
(see `src/VENDORED.md`). MicroShift itself is Apache-2.0 by Red Hat.
