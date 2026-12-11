# Q-Day: Post-Quantum Readiness Across the Hybrid Fleet

*A Red Hat One 2027 DemoJam entry.*

## What is Q-Day?

Almost every encrypted connection on the internet starts with a **key exchange**: client and
server agree on a secret key, and that key encrypts everything that follows. Today's key exchanges
(elliptic curves such as x25519) are safe against every computer that exists. They are **not** safe
against a large enough quantum computer, which could recover the key from a recording of the
handshake.

**Q-Day** is the name for the day such a machine exists. Nobody knows when that will be. What
matters is that it doesn't need to have happened yet for the risk to be real. An attacker can
record encrypted traffic **today**, store it, and decrypt it **once the machine exists**. This is
called **harvest now, decrypt later**. Any data that must stay secret for longer than it takes
Q-Day to arrive (bank records, health data, contracts, state secrets) is already exposed if its key
exchange is classical.

The fix exists today: **hybrid post-quantum key exchange**. The two sides combine classical x25519
with **ML-KEM**, the post-quantum algorithm NIST standardised as FIPS 203. An attacker would have to
break both. In this lab, RHEL 10 uses it by default, RHEL 9.8 turns it on with one crypto-policy
change, and the OpenShift 4.22 ingress negotiates it with nothing configured (see
[What we found](#what-we-found)).

![Q-Day at a glance: a passive tap records TLS before and after the fix. Before, the key exchange is classical x25519 (group 29) and harvestable; after, it is hybrid X25519MLKEM768 (group 4588). The demo discovers, remediates and proves it. Scope: key exchange only.](docs/img/qday-overview.png)

*An illustration, not lab output. The real handshakes are under [What we found](#what-we-found).*

## The use case

A fictional bank, **Q-Day Bank**, runs a hybrid fleet: RHEL 9 and RHEL 10 servers, plus an
OpenShift cluster. Its payment gateway sends settlement transactions to a backend every few seconds.
Someone is quietly recording that traffic.

Its regulator asks the question every security team will face: ***which of our systems are
exposed, and how fast can you fix them?*** This demo answers it in four moves:

1. **See the harvest:** the bank's traffic, recorded, and proven classical on the wire.
2. **Find the exposure:** an **Ansible Automation Platform** job sweeps the whole fleet (RHEL hosts,
   the OpenShift ingress and API) and ranks every endpoint by exposure and by how long its data
   must stay secret.
3. **Fix it:** one AAP job moves the exposed RHEL 9 tier to hybrid post-quantum key exchange
   (**X25519MLKEM768**). It changes the system crypto policy only: no code changes, no reboot.
4. **Prove it, and face what's already gone:** the same transaction now negotiates post-quantum on
   the wire. The traffic recorded *before* the fix is still classical, and fixing today does not
   protect it.

**Platforms:** RHEL 9.8 and 10.2 · Ansible Automation Platform 2.7 · OpenShift 4.22

## Reading the handshake: 29 and 4588

Every TLS handshake starts with the client listing the key-exchange methods it supports (the
**ClientHello**) and the server picking one (the **ServerHello**). Each method has a number
assigned by IANA. The whole demo comes down to which number the server picks:

| Number | Hex | Name | What it is | Quantum-safe? |
|---|---|---|---|---|
| **29** | `0x001d` | **x25519** | Classical elliptic-curve key exchange, today's normal default | ❌ A future quantum computer could recover the key from a recording |
| **4588** | `0x11ec` | **X25519MLKEM768** | **Hybrid**: x25519 **plus** ML-KEM-768 (FIPS 203), combined | ✅ An attacker must break **both**; ML-KEM resists quantum attacks |

In a ClientHello list, look for `0x11ec`: if it's there, the client offers hybrid. In a
ServerHello, `29` means classical and harvestable, and `4588` means hybrid post-quantum. The
neighbours `0x11eb` and `0x11ed` are other hybrid options (P-256 and P-384 with ML-KEM).

### What it looks like in Wireshark: before the fix

The bank's traffic as the tap recorded it, filtered to `tls.handshake.type == 1 || tls.handshake.type == 2`,
with the key-share **Group** added as a column. Every row says `x25519`.

**ClientHello:** the payment gateway sends only a classical key share. Under **Extension: key_share
→ Key Share Entry**, the group is `x25519 (29)` with a 32-byte key.

![Wireshark, before the fix: the ClientHello's key_share entry is x25519 (29), 32-byte key](docs/img/before-clienthello-x25519.png)

**ServerHello:** the settlement backend chooses `x25519 (29)`. This is the session key a future
quantum computer could recover from the recording.

![Wireshark, before the fix: the ServerHello's key_share entry is x25519 (29)](docs/img/before-serverhello-x25519.png)

### After the fix

The same transaction after the RHEL 9 tier moved to `DEFAULT:PQ`. The Group column now reads
`X25519MLKEM768`.

**ClientHello:** the payment gateway now sends **two** key shares. The first is `X25519MLKEM768 (4588)`
with a **1216-byte** key: x25519's 32 bytes plus the 1184-byte ML-KEM-768 public key. The second is
plain `x25519 (29)`, a fallback for servers that don't support hybrid yet. The whole ClientHello
grows from 583 to 1647 bytes.

![Wireshark, after the fix: the ClientHello carries an X25519MLKEM768 (4588) key share of 1216 bytes, plus an x25519 fallback](docs/img/after-clienthello-x25519mlkem768.png)

**ServerHello:** the settlement backend now chooses `X25519MLKEM768 (4588)`, answering with a
**1120-byte** key share (x25519's 32 bytes plus the 1088-byte ML-KEM-768 ciphertext). The session
key now depends on ML-KEM too, so a recording of this handshake is no longer harvestable.

![Wireshark, after the fix: the ServerHello's key_share entry is X25519MLKEM768 (4588), 1120 bytes](docs/img/after-serverhello-x25519mlkem768.png)

## What changes, and what doesn't

Only traffic that touches the RHEL 9 tier changes. RHEL 10 and OpenShift were already
post-quantum before the fix, but a RHEL 9 client calling OpenShift was not.

| Traffic | Client → server | Before the fix | After the fix | Changes? |
|---|---|---|---|---|
| **The bank's transactions**, every 5 s | `qday-legacy-a` → `qday-legacy-b`:443 | Client offers classical only; server picks **29** | Client offers `0x11ec`; server picks **4588** | ✅ Yes: both ends change |
| Discovery probe to the settlement backend | `qday-modern-a` → `qday-legacy-b`:443 | Scanner offers `0x11ec`, server still picks **29** | **4588** | ✅ Yes: the server side |
| The payment gateway as a client | `qday-legacy-a`'s crypto policy | `DEFAULT`: classical only | `DEFAULT:PQ`: offers ML-KEM | ✅ Yes (from its configuration) |
| **The payment gateway calling OpenShift** | `qday-legacy-a` → OpenShift :443 (the same route) | Client offers classical only; the ingress picks **29** | Client offers `0x11ec`; the ingress picks **4588** | ✅ Yes: the client side only |
| Discovery probe to the customer portal | `qday-modern-a` → `qday-modern-a`:443 | **4588** | **4588** | 🛡️ Already post-quantum: RHEL 10's default |
| The payments API, through the ingress | `qday-modern-a` → OpenShift :443 | **4588** | **4588** | 🛡️ Already post-quantum: the OpenShift ingress default |
| The cluster API | `qday-modern-a` → OpenShift :6443 | **4588** | **4588** | 🛡️ Already post-quantum: OpenShift's default |
| **The archive recorded before the fix** | the bank's transactions, on the tap | **29** | still **29** | ❌ **Never**: already recorded, stays exposed |

✅ fixed by the change · 🛡️ already post-quantum, nothing to do · ❌ already recorded; no fix reaches it.

The two rows through the ingress (`OpenShift :443`) show the same ingress giving different answers. It picks **4588** whenever
the client offers it: always from RHEL 10, and from the RHEL 9 gateway once its policy is
`DEFAULT:PQ`. Before that it picks **29**, because a server can only choose from the groups the
client offers. Nothing on the cluster changed. Both were measured on the wire, with one transaction
decoded per run.

## Where to look during the demo

The demo moves between two screens: a **terminal on the tap**, where the wire evidence is, and the
**AAP web UI**, where the fleet is managed.

| # | Beat | Where | What to look at |
|---|---|---|---|
| 1 | The harvest | Tap terminal: `tcpdump` | The packet counter climbing. This is the bank's traffic being recorded |
| 2 | Proof it's harvestable | Tap terminal: `tshark` decode | ClientHello: no `0x11ec` in the list. ServerHello: **29** |
| 3 | Find the exposure | AAP: **Discover** job log | The ranked table at the end: the RHEL 9 rows say **HARVESTABLE**, on top, and the RHEL 10 and OpenShift rows already say **POST-QUANTUM (4588)** |
| 4 | One change, fleet-wide | AAP: **Remediate** job log | `DEFAULT -> DEFAULT:PQ` on both RHEL 9 hosts, `restarted: httpd` |
| 5 | Proof it worked | Tap terminal: the same capture and decode | ClientHello now starts with `0x11ec`. ServerHello: **4588**. The same transaction, now hybrid |
| 6 | The fleet agrees | AAP: **Check** and **Discover** job logs | Check passes for `after`. No HARVESTABLE rows left |
| 7 | OpenShift was already there | AAP: route check job log | `ServerHello selected X25519MLKEM768 (4588)`, with nothing configured on the cluster |
| 8 | What's already gone | Tap terminal: the archive | The recording made before the fix decodes to **29**, still classical. Fixing today does not protect it |

## Three rules this demo keeps

1. **Key exchange, not signatures.** Hybrid ML-KEM key exchange is what RHEL and OpenShift
   negotiate today. Post-quantum certificates are not broadly issued, so every certificate here is
   classical, on purpose. The demo protects sessions against future decryption; it doesn't claim
   post-quantum authentication.
2. **Nothing is decrypted.** No cryptographically relevant quantum computer exists. The demo shows
   traffic archived and waiting, never a simulated "quantum break".
3. **Every claim is shown on the wire.** The evidence is a handshake decode (`tshark` on a
   capture), not a job's summary line or a slide. Anyone can reproduce it with this repo.

The bank, its hosts and its data are fictional. Every packet comes from the lab this repo builds.

## How it's built

| Component | Role |
|---|---|
| `qday-legacy-a` — RHEL 9.8 | The bank's payment gateway: a client making one settlement transaction every few seconds |
| `qday-legacy-b` — RHEL 9.8 | The settlement backend: httpd over TLS. The tier that gets remediated |
| `qday-modern-a` — RHEL 10.2 | The customer portal; already hybrid. Runs the discovery probes |
| `qday-tap` — RHEL 10.2 | The "attacker": receives a mirror of legacy-b's traffic and archives it |
| OpenShift 4.22 (single node) | The payments API, behind an edge route with a film-safe hostname |
| Ansible Automation Platform 2.7 | Runs discovery, remediation and checks as job templates |

```
 qday-legacy-a ──TLS──▶ qday-legacy-b          qday-modern-a ──probes──▶ every endpoint
   (client)        │      (server)               (scanner)               incl. OpenShift
                   │ mirror (VXLAN)
                   ▼
               qday-tap  ── the archive              AAP ──SSH──▶ all hosts
```

## Deploy it

On Red Hat Demo Platform, order **Field Sourced Content: OpenShift (dedicated)** on AWS, single node,
OpenShift 4.22, with the **AAP** base workload and an **Open Environment** AWS account, and fill in:

| Field | Value |
|---|---|
| GitOps repository URL | `https://github.com/mabehiro/qday-pqc-readiness.git` |
| GitOps path | `rhdp/fsc` |
| GitOps revision | `main` |
| Deploy Showroom | ✔ |

Argo CD deploys the chart in `rhdp/fsc/`: a Job that builds the four RHEL hosts in the order's AWS
account and configures them through the **AAP the order already runs**: nothing installs Ansible.
Open the order's Showroom and follow the guide from step 1, which hands the Job the AWS keys. The
lab is ready in about 9 minutes.

Without the catalog, `bash rhdp/setup.sh all` does the same from any shell with `oc` logged in to
an OpenShift 4.22 cluster that runs AAP 2.7. Details, stages and teardown:
**[rhdp/README.md](rhdp/README.md)**.

## Run the demo

The **Showroom guide** (`content/`, built by RHDP next to a terminal) walks through it: harvest the
bank's traffic on the tap, Discover, Remediate, prove it on the wire, reset. The command-line
version, with the decode each step should show, is **[rhdp/DEMO.md](rhdp/DEMO.md)**.

## What we found

Observed in this lab with the versions above. These are observations, not support statements:
check the product documentation for what is supported in your environment.

- **RHEL 10.2** negotiates X25519MLKEM768 on the stock `DEFAULT` crypto policy. Nothing to change.
- **RHEL 9.8** stays classical on `DEFAULT`. The `DEFAULT:PQ` subpolicy enables hybrid key
  exchange, and **both ends need it**: a 9.8 server on `DEFAULT` selects x25519 even when the
  client offers ML-KEM.
- **A crypto policy applies to processes started after the change.** `systemctl reload httpd` is
  not enough; httpd must be restarted. The remediation restarts it.
- **The OpenShift 4.22 ingress** (non-FIPS) selected X25519MLKEM768 for an edge route with nothing
  configured on the cluster. On 4.21 the ingress was classical, while the API server already
  negotiated X25519MLKEM768.

## What's in this repo

| Path | What it is |
|---|---|
| `rhdp/` | Deploy on RHDP: the Field Sourced Content chart (`fsc/`), `setup.sh`, the demo guide (`DEMO.md`), teardown |
| `content/`, `site.yml`, `ui-config.yml` | The Showroom guide (Antora) RHDP shows next to the lab's terminal |
| `pqc-demo/playbooks/` | Bootstrap, bank workload, tap, discovery (`30-discover.yml`), remediation (`40-remediate.yml`), checks |
| `pqc-demo/playbooks/roles/pqc_inventory/` | The reusable part: post-quantum exposure discovery for a RHEL + OpenShift fleet |
| `pqc-demo/openshift/` | The bank's payments API on OpenShift |
| `scripts/` | Capture and decode: one transaction (`b8-check.sh`), the tap check and the archive |

## Team

- **Motohiro Abe** ([@mabehiro](https://github.com/mabehiro))
- **Ashish Aggarwal** ([@ashisha2307](https://github.com/ashisha2307))
- **Mahalakshmi Vijayakumar** ([@mahalakshmiviju](https://github.com/mahalakshmiviju))

## License

See [LICENSE](LICENSE).
