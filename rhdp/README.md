# rhdp/ — the Q-Day lab on Red Hat Demo Platform

Deploys the Q-Day lab on an RHDP **"Ansible Product Demos"** order. The order provides a
single-node OpenShift cluster running AAP 2.7, a bastion with `oc` already logged in, and an AWS
sandbox. `setup.sh` adds four RHEL hosts to the sandbox, sets up the order's AAP to manage them,
and runs the setup playbooks there as AAP jobs. **Nothing installs Ansible:** the playbooks run in
the AAP the order already has.

## Before you start

- An RHDP "Ansible Product Demos" order. From its page you need the bastion SSH login and the AWS
  sandbox credentials.
- The cluster on **OpenShift 4.22**, where the ingress negotiates X25519MLKEM768. A new order
  arrives on 4.20; see [The cluster upgrade](#the-cluster-upgrade).

## Set up

On the bastion:

```bash
git clone <this repo> qday && cd qday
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

Generated files go to `~/.qday-rhdp/` on the bastion, outside the repo: the hosts' SSH key, AWS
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
`bash rhdp/setup.sh refresh`: it refreshes the IPs and lets the bastion's current public IP SSH to
the hosts (`vms`; `live-wireshark.sh` needs that), puts them in the AAP inventory and
re-checks AAP's SSH access (`aap`), then runs `check`. Hostnames, `/etc/hosts`, the bank's timer and
the tap's `qday-mirror` interface survive the restart.

## The cluster upgrade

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
- `live-wireshark.sh`: **runs on your Mac**. Opens Wireshark on the tap's live capture, through the
  bastion. See `DEMO.md`.
