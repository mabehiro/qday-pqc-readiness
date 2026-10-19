# pqc_inventory — which of your TLS endpoints are harvestable today?

A risk-ranked inventory of TLS key exchange across a RHEL fleet and OpenShift endpoints. It
answers one question: **which traffic, recorded today, stays readable to whoever recorded it once a
cryptographically relevant quantum computer exists?** It ranks the answer by how long the data
must stay secret.

It is **read-only** on every host. It reads configuration, lists listeners, and makes one TLS
handshake per endpoint, like any client.

Run it with `playbooks/30-discover.yml`.

## How it works

1. **Facts, on every target.** The crypto policy (`update-crypto-policies --show`), the `Groups`
   line from `/etc/crypto-policies/back-ends/opensslcnf.config` (what the policy actually enables;
   the policy's name doesn't tell you), the openssl version, and every TCP listener not bound to
   loopback (`ss -tlnp`).
2. **Probes, from one scanner.** For every listener, plus any `qday_extra_endpoints`, the scanner
   makes one handshake that **offers hybrid post-quantum key exchange** (`X25519MLKEM768`,
   `0x11ec`). It captures that handshake and decodes the ServerHello. The group the server selects
   is what any modern client gets from it.
3. **Clients, from their policy.** A client whose policy has no ML-KEM never offers it, so every
   outbound handshake it makes is classical, even to a server that supports hybrid. Client rows
   come from the `Groups` line, and the report says their basis is configuration, not a capture.
4. **Rank.** HARVESTABLE rows first, longest-lived data first. Then POST-QUANTUM, NOT TLS
   (a listener with no ServerHello), UNREACHED (no SYN-ACK in the capture) and CAPTURE FAILED.
   CAPTURE FAILED means the probe's capture holds no packets, so the row proves nothing either way.
   A pcap with no packets is still 24 bytes of header, so the probe counts packets, not bytes. The
   probe also waits for tcpdump to report `listening on` before it connects.

Output goes to `reports/discovery-<date>-<time>Z/` on the control node, one directory per run. The
play refuses to write into a directory that already exists, so two runs can't mix. It contains
`discovery.txt` (the table as printed in the job log), `discovery.md`, `discovery.csv`, and one
pcap per probe. Each server row names its pcap, so every claim in the table can be re-decoded independently.

## Inputs

| Variable | What it is |
|---|---|
| `qday_data_profile` | `"<host>:<port>"` or `"<host>:client"` → `{service, data, years}`. **`years` is how long the data must stay secret.** It's an input a data owner sets, not something the role measures. An endpoint without an entry is ranked as unclassified, at the bottom of its status group. |
| `qday_extra_endpoints` | Endpoints that no inventory host lists by itself, such as an OpenShift route or API: `{host, port, connect, sni}`. An entry with an empty `connect` is skipped. |
| inventory group `scanner` | One host that probes. It must **offer** hybrid ML-KEM: RHEL 10.1+ on its stock `DEFAULT` policy. |
| inventory group `clients` | Hosts ranked as clients by their policy. |
| `pqi_skip_ports` | Default `[22]`. |

## Caveats, stated rather than hidden

- **A scanner's own crypto stack bounds what it can observe.** A scanner that can't offer ML-KEM
  (macOS's LibreSSL, RHEL 9 on `DEFAULT`) sees every server as classical. The role **fails** if any
  probe's ClientHello lacks `0x11ec`, instead of printing a table that says everything is exposed.
- **A probe shows capability, not observed traffic.** It shows what the server selects when offered
  hybrid. What real clients negotiate also depends on those clients. That's why client rows exist,
  and a passive capture (a tap) would add what was actually observed.
- **Scope is TLS key exchange.** Not signatures or certificates, which is a separate problem, and
  PQ certificates aren't broadly issued yet.
- **Known gaps.** SSH key exchange (port 22 is skipped). Non-TLS protocols. TLS behind STARTTLS.
  Clients that aren't in the inventory. Endpoints that need client certificates, which probe as
  failed handshakes.
- **RULE 0 for the demo lab.** The probe discards `openssl s_client`'s output unread, because it
  prints the server certificate's subject. Every SNI sent is a film-safe name. The pcaps carry lab
  IPs, so they must be rewritten or dropped before any public snapshot.

## Reuse outside this lab

Replace the inventory, `qday_data_profile` and `qday_extra_endpoints`. Keep the scanner on a
PQ-capable stack. Nothing in the role is specific to the bank.
