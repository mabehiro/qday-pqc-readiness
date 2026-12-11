# rhdp/ — the Q-Day lab on Red Hat Demo Platform

The lab: four RHEL hosts in AWS, managed by **Ansible Automation Platform 2.7** on a single-node
**OpenShift 4.22** cluster, plus the bank's settlement service on that cluster. `setup.sh` builds the
hosts, sets up AAP to manage them, and runs the setup playbooks there as AAP jobs. **Nothing installs
Ansible:** the playbooks run in the AAP the cluster already has.

Two ways to run it:

- **A Field Sourced Content order** (below): RHDP deploys the cluster and AAP, Argo CD deploys the
  chart in [`fsc/`](fsc/), and a Job in the cluster runs `setup.sh`. You paste the AWS keys once, in
  the Showroom guide. Nothing to install on your laptop.
- **`setup.sh` from a shell** ([Set up from a shell](#set-up-from-a-shell)): on any machine with
  `oc` logged in to an OpenShift 4.22 cluster that runs AAP 2.7, and AWS keys for an account.

## On a Field Sourced Content order

Order **OpenShift (dedicated)** on AWS, single node, OpenShift 4.22, with the **AAP** base workload
and an **Open Environment** AWS account, and fill in:

| Field | Value |
|---|---|
| GitOps repository URL | `https://github.com/mabehiro/qday-pqc-readiness.git` |
| GitOps path | `rhdp/fsc` |
| GitOps revision | `main` |
| Deploy Showroom | ✔ (it builds the guide from this repo's `content/`) |

When the order is ready, open its Showroom and follow the guide from step 1: it pastes the order's
AWS keys into the Secret `qday-aws`, and the Job `qday-setup` (namespace `qday`) runs
`setup.sh all` in about 9 minutes. The Job keeps the hosts' SSH key and inventory in the Secret
`qday-state`, so a rerun (Sync in Argo CD, after a stop/start) reuses the hosts.

- `fsc/`: the Helm chart Argo CD deploys: namespace, the Job and its service account, and access
  for the Showroom terminal to the `qday` namespace and the AAP admin password.
- `fsc-run.sh`: what the Job runs: waits for the keys, restores the saved state, runs `setup.sh all`,
  saves the state.
- `fsc-pull.sh`: **runs on your laptop**. Copies the SSH key and inventory from the cluster, so
  `live-wireshark.sh` works there (the guide's step 7).

## Set up from a shell

- `oc` logged in to an **OpenShift 4.22** cluster (the ingress negotiates X25519MLKEM768 from 4.22)
  that runs **AAP 2.7** in the namespace `aap` (`AAP_NS` to change it).
- AWS keys for an account the hosts can be built in. `setup.sh` asks for them, or reads
  `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`.

```bash
git clone https://github.com/mabehiro/qday-pqc-readiness.git qday && cd qday
bash rhdp/setup.sh all
```

or stage by stage. Each stage is safe to run again:

| Stage | What it does |
|---|---|
| `aws-cli` | Installs the AWS CLI in `~/.local` (no sudo) |
| `aws-login` | Asks for the sandbox keys and region from the order page |
| `vms` | Builds the 4 RHEL hosts (`aws-up.sh`) and the tap's traffic mirror (`tap-mirror.sh`). If they exist, refreshes their IPs |
| `aap` | In the order's AAP: the project (this repo, the branch you cloned), the hosts' SSH key as a credential, the inventory "Q-Day fleet", and five setup job templates. Lets the cluster's egress IP SSH to the hosts (`aap-reach.sh`) |
| `configure` | Runs the setup templates as AAP jobs: bootstrap (film-safe hostnames, `/etc/hosts`, openssl), bank workload, baseline check "before" |
| `tap` | Runs `pqc-demo/playbooks/05-tap.yml` as an AAP job: a VXLAN interface `qday-mirror` on the tap unwraps the traffic mirror, then a 20-second check shows the tap sees the bank's handshakes |
| `bank-app` | The bank's settlement service on OpenShift (`pqc-demo/openshift/qbank.yaml`) behind an edge route with the film-safe host `qbank.apps.sno-a.qday.lab` and its own certificate, so neither the SNI nor the certificate names the real cluster. Checks the route answers |
| `check` | Sanity checks as AAP jobs: baseline "before" on every host, the tap check, and the route check (`06-route-check.yml`): from qday-modern-a, one transaction to the bank's route must answer `accepted` with ServerHello **4588** (X25519MLKEM768), with nothing configured on the cluster |

When `check` passes, the lab is ready: **continue with [DEMO.md](DEMO.md)** — the demo job templates
you add in AAP, the tap, and the order to run things in.

Generated files go to `~/.qday-rhdp/` (`QDAY_STATE` to change it), outside the repo: the hosts' SSH key, AWS
resource IDs, the inventory with public IPs, and job output.

**Hosts:**

| Host | OS | Role |
|---|---|---|
| `qday-legacy-a` | RHEL 9.8 | Bank client: a transaction every few seconds |
| `qday-legacy-b` | RHEL 9.8 | Bank server (httpd), the traffic the tap archives |
| `qday-modern-a` | RHEL 10.2 | Already hybrid post-quantum; runs the discovery probes |
| `qday-tap` | RHEL 10.2 | Receives a mirror of legacy-b's traffic (VXLAN, UDP 4789) |

## After a stop/start

RHDP stops the hosts on a schedule, and they come back with new public IPs. Run
`bash rhdp/setup.sh refresh` (on an FSC order: Sync in Argo CD). It refreshes the IPs and lets this
machine's current public IP SSH to the hosts (`vms`; `live-wireshark.sh` needs that), puts them in the AAP inventory and
re-checks AAP's SSH access (`aap`), then runs `check`. Hostnames, `/etc/hosts`, the bank's timer and
the tap's `qday-mirror` interface survive the restart.

## The cluster upgrade

Only for a cluster that arrives on OpenShift 4.20 or 4.21. An FSC order is on 4.22 from the start.

```bash
bash rhdp/cluster-upgrade.sh check                     # versions, channels, blockers
TARGET=4.21.34 bash rhdp/cluster-upgrade.sh upgrade    # hop 1, ~70 min
bash rhdp/cluster-upgrade.sh odf                       # ODF to stable-4.21, which lifts its 4.21 cap
TARGET=4.22.15 bash rhdp/cluster-upgrade.sh upgrade    # hop 2
```

Run `check` before each step, and watch progress with `bash rhdp/cluster-status.sh`. It runs
alongside the `setup.sh` stages up to `aap`.

## Tear down

`bash rhdp/aws-down.sh` lists what it would remove; `bash rhdp/aws-down.sh delete` removes it. It
touches only resources tagged `qday=qday-rhdp`, never the order's own. Then retire the order in RHDP.

## Files

- `setup.sh`: the stages above. `lib.sh` and `aap-lib.sh` hold shared settings and the AAP API calls.
- `aws-up.sh`, `aws-down.sh`, `inventory-refresh.sh`, `tap-mirror.sh`, `aap-reach.sh`: the AWS
  steps `setup.sh` calls; each one also runs on its own, read-only by default.
- `cluster-upgrade.sh`, `cluster-status.sh`: the cluster upgrade.
- `DEMO.md`: the demo itself, once `setup.sh` is done.
- `fsc/`, `fsc-run.sh`, `fsc-pull.sh`: the Field Sourced Content order (above).
- `live-wireshark.sh`: **runs on your laptop**. Opens Wireshark on the tap's live capture. See
  `DEMO.md`, or step 7 of the Showroom guide.
