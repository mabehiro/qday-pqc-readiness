# Running the Q-Day demo on RHDP

After `bash rhdp/setup.sh all` ends with `check` passing, the lab is ready. This page is the demo
itself: the four demo templates `setup.sh` made in AAP, the tap, and the order to run things in.

**Three rules hold the demo honest; keep them when you present it.**

1. **The scope is key exchange, not signatures.** Hybrid ML-KEM key exchange is what RHEL and
   OpenShift negotiate today. Post-quantum certificates are not broadly issued; the certificates
   here are classical, on purpose.
2. **Nothing is decrypted.** No cryptographically relevant quantum computer exists. The demo shows
   traffic archived and waiting, never a "break".
3. **Every claim is shown on the wire.** The proof is the handshake decode (`tshark` on a
   capture), not a job's output or a slide.

## 1. Into AAP

In the shell where `setup.sh` ran:

```bash
echo "https://$(oc get route -n aap aap -o jsonpath='{.spec.host}')"
oc get secret -n aap aap-admin-password -o jsonpath='{.data.password}' | base64 -d; echo
```

Log in as `admin`. `setup.sh` already made the project **Q-Day PQC demo**, the inventory **Q-Day
fleet**, the credential **Q-Day lab SSH**, the templates named **Setup — …**, and the four demo
templates below.

## 2. The four demo templates

These are the templates launched on camera. `setup.sh aap` (and `refresh`) creates them and
updates them by name, so nothing is added by hand.

They carry the label **Q-Day demo**; the Setup templates carry **Q-Day setup**. The order's own
templates (`APD | …`, `Demo Job Template`) share the list, so **before filming, filter by the label**:

1. **Automation Execution → Templates**.
2. In the filter bar, switch the first drop-down from **Search** to **Labels**.
3. Open the second drop-down and tick **Q-Day demo**.

The list shows exactly the four, each with the `Q-Day demo` chip, sorted by name: Check, Discover,
Remediate, Revert. **Clear all filters** brings the rest back; filter by **Q-Day setup** to find
the Setup templates.

![Templates filtered by the Q-Day demo label: Check, Discover, Remediate and Revert](img/templates-q-day-demo.png)

| Template | What it does | When | What to look for |
|---|---|---|---|
| **Discover — post-quantum exposure** | Probes every host, and the cluster's ingress and API, for the key exchange it negotiates; ranks what is harvestable | Steps 3 and 6 | The launch dialog's one question shows dots. The job log ends in the ranked table: `HARVESTABLE` rows first before remediation, none after |
| **Remediate — legacy tier to DEFAULT:PQ** | Moves the RHEL 9.8 legacy tier to the `DEFAULT:PQ` crypto policy and restarts httpd. No survey: one click | Step 4 | `DEFAULT -> DEFAULT:PQ` on `qday-legacy-a` and `qday-legacy-b`, httpd restarted (a policy applies to processes started after the change) |
| **Check — crypto policy** | Asserts every host's crypto policy matches the expected state | Step 6 (`after`); between takes (`before`) | Pick `before` or `after` at launch; the job passes |
| **Revert — legacy tier to DEFAULT (rehearsal)** | The same playbook as Remediate, pinned to `DEFAULT` | Between takes only, never on camera | `DEFAULT:PQ -> DEFAULT` on both legacy hosts |

They all run on the whole `Q-Day fleet` with the `Q-Day lab SSH` credential, with privilege
escalation on. Verbosity is **0**, because at 1 or above discovery prints the cluster's API IP. There is
no limit, because a limit drops hosts and their rows vanish from the table. Concurrent jobs are off,
so a double click can't start two runs. Discover gets the cluster's API address as the default
of a Password survey: the job's extra variables show `$encrypted$`, and the address never
appears on screen.

## 3. Onto the tap

The tap receives a copy of `qday-legacy-b`'s traffic. `setup.sh tap` unwrapped it onto the
interface **`qday-mirror`**: capture there, never on `any`. Only a named interface goes
promiscuous, and the mirrored packets are addressed to other hosts. From the shell where `setup.sh` ran:

```bash
ssh -i ~/.qday-rhdp/qday-rhdp.pem ec2-user@$(sed -nE 's/.*qday-tap: \{ ansible_host: ([0-9.]+).*/\1/p' ~/.qday-rhdp/inventory.yml)
sudo -i          # a root login shell: tcpdump writes its capture files from here
```

`/tmp/b9-tap-check.sh` and `/tmp/b9-capture.sh` are already there; `setup.sh check` puts them back
after a restart.

**The "before" archive, once, before anything is remediated:**

```bash
bash /tmp/b9-capture.sh 30 qday-mirror       # 30 minutes of the bank's traffic, frozen in /var/lib/qday-archive
```

It refuses to run if an archive exists, and refuses to keep one that holds a post-quantum
handshake. It is never re-recorded after remediation: that would be staging.

## 4. The demo, in order

| # | Where | Do | Shows |
|---|---|---|---|
| 1 | tap | `sudo rm -f /tmp/harvest.pcap` off camera, then `sudo tcpdump -i qday-mirror -nn -v -U -w /tmp/harvest.pcap "tcp port 443 and host qday-legacy-a and host qday-legacy-b"` | The bank's traffic being recorded: the packet counter climbs (`-v` prints it) |
| 2 | tap | `tshark -r /tmp/harvest.pcap -Y 'tls.handshake.type == 1' -T fields -e tls.handshake.extensions_supported_group` then the same with `type == 2` and `-e tls.handshake.extensions_key_share_group` | ClientHello offers only classical groups (`0x001d,…`, no `0x11ec`); ServerHello **29** (x25519). Harvestable |
| 3 | AAP | Launch **Discover** | The ranked table: `qday-legacy-b:443` and `qday-legacy-a (client)` HARVESTABLE on top |
| 4 | AAP | Launch **Remediate** | Both RHEL 9.8 hosts `DEFAULT -> DEFAULT:PQ`, httpd restarted (a crypto policy applies to processes started after the change) |
| 5 | tap | Capture again to `/tmp/after.pcap` (same filter), decode as in 2 | `0x11ec` offered; ServerHello **4588** = X25519MLKEM768. Same transaction, now hybrid |
| 6 | AAP | Launch **Check** (`after`), then **Discover** | Config agrees; no HARVESTABLE rows left |
| 7 | AAP | Launch **Setup — route check (hybrid)** | From RHEL 10.2 to the OpenShift route: ServerHello **4588**, with nothing configured on the cluster. The discovery table's `sno-a` rows say the same for the ingress and the API |
| 8 | tap | `ls -lh /var/lib/qday-archive/` and decode it as in 2 | The archive recorded before remediation is still there, still classical: data already taken stays exposed |

**Between takes:** launch **Revert**, then **Check** (`before`). The lab is back where it started.
The archive is not touched.

## Once, off camera: the legacy client to OpenShift

Step 7 shows the ingress selects **4588** for a RHEL 10.2 client. The README also reports what it
selects for the RHEL 9.8 client, and that row comes from a measurement, not from inference. Launch
**Setup — route check from the legacy client** twice:

1. **Before** step 4 (the lab on `DEFAULT`; **Check** `before` passes).
2. **After** step 4 (**Check** `after` passes).

Each run makes one transaction from `qday-legacy-a` to the bank's route and decodes the handshake.
The job ends with `ServerHello selected …` and the policy on the client. It records the group and
fails only if the bank doesn't answer. The bank's 5-second timer pauses for those few seconds and
starts again. The tap mirrors `qday-legacy-b` only, so the archive never sees this connection.
Keep both job outputs as they are; they are the before/after proof.

## Optional: watch it live in Wireshark on your Mac

`rhdp/live-wireshark.sh` runs **on your Mac** (with Wireshark installed). It streams the tap's
capture into Wireshark: nothing is stored or installed on the tap.

If `setup.sh` ran on this Mac, go straight to the tap (same `QDAY_STATE` as for `setup.sh`):

```bash
bash rhdp/live-wireshark.sh --test   # 15 s: "OK: … bytes" if the path works
bash rhdp/live-wireshark.sh          # Wireshark, live
```

If `setup.sh` ran on the order's bastion, go through it, with the login and port from the order page:

```bash
bash rhdp/live-wireshark.sh lab-user@<bastion-host> <port> --test
bash rhdp/live-wireshark.sh lab-user@<bastion-host> <port>
```

Wireshark opens showing ServerHellos only, with its usual columns (Source, Destination, Protocol)
plus **Group**. A new
row arrives every ~5 s with `29`. Launch **Remediate**, and once httpd restarts, new rows show
`4588`. Close Wireshark to stop. The `tshark` decode in §4 stays the proof; this is the live view.

If `--test` fails, its message names the hop that failed and what to run.

Display filters, to type into Wireshark's filter bar in place of the ServerHello one:

| Shows | Filter |
|---|---|
| Both sides of each handshake (ClientHello, ServerHello) | `tls.handshake.type == 1 \|\| tls.handshake.type == 2` |
| Server chose classical, x25519 | `tls.handshake.extensions_key_share_group == 29` |
| Server chose hybrid, X25519MLKEM768 | `tls.handshake.type == 2 && tls.handshake.extensions_key_share_group == 4588` |
| Client offers ML-KEM | `tls.handshake.extensions_supported_group == 0x11ec` |

`key_share_group` is decimal (29, 4588) and `supported_group` is hex (`0x11ec` = 4588). To add the
Group column by hand (for example, when opening a saved pcap): select a Server Hello, expand
key_share → Key Share Entry → Group, right-click, then *Apply as Column*. After Remediate, ClientHellos
are visibly bigger: about 1.6 KB with the ML-KEM key share, against 583 bytes classical.

## After a stop/start

`bash rhdp/setup.sh refresh` where `setup.sh` ran (on an FSC order: Sync in Argo CD). The demo templates you added keep working: they use
the same inventory, which `refresh` updates.
