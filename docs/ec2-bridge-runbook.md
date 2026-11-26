# EC2 VPN Bridge — Runbook

Reference for the temporary OpenVPN bridge (`Jobpac-EC2`) that carries the JobPac
export's DB traffic to on-prem. Use it to understand, verify, rebuild, move, or
decommission the bridge.

> **STATUS UPDATE 2026-11-26 — the scheduler now uses the NATIVE path, not this bridge.**
> Davichi's BGP now advertises `10.128.13.0/24` (3 accepted routes per tunnel since
> ~05:10 UTC). The scheduled task runs in `private-a` (`subnet-0f858044b18fd76e6`,
> `10.100.10.0/24`, Davichi's route table `rtb-08f4310958a251a2b`) with a public IP;
> we added `0.0.0.0/0 -> igw-0a95fb683b29a9cd1` to that table (`aws_route.private_a_igw`)
> so the task reaches ECR/Logs/Secrets/SES. DB traffic uses the VGW route.
> Verified: 3-table export from `private-a` succeeded (JDBC OK). Task from `public-a`
> (`10.100.1.x`) does NOT work natively — Sophos only trusts `10.100.10.0/24`.
> **Rollback to this bridge:** in `infra/main.tf` set the scheduler subnet back to
> `aws_subnet.bridge_temp.id`, `terraform apply`. The bridge itself is untouched.
> Do not remove the `0.0.0.0/0` route from Davichi's table without telling us.
> Throughput note: large tables (e.g. `BFMVARNS`) run ~12 rows/s on BOTH paths — a
> table/AS400 limit, not the bridge. Schedule is `cron(0 16 ...)` in Australia/Brisbane
> = 16:00 Brisbane (NOT 2 AM as older text says).

> Last verified live: **2026-11-16** (AWS CLI + SSH, read-only). Bridge healthy, all
> DB ports reachable, nightly exports succeeding.

---

## 1. Why it exists

The Site-to-Site VPN (`vpn-013c1a33af035de66`) is up, but on-prem (Sophos, managed by
**Davichi**) only advertises `10.220.210.0/24` over BGP — not the DB subnet
`10.128.13.0/24`. Until that is fixed, DB traffic goes through an EC2 running the
same OpenVPN client used for manual access, NAT-ing the Fargate task's traffic into
the tunnel.

Temporary and additive: the original Site-to-Site path (VGW, CGW, VPN connection,
existing route tables' on-prem routes) is untouched.

---

## 2. Traffic flow

```
Fargate task  (bridge subnet 10.100.1.192/26)
   │  rtb-0ae5216fe6a9ef8ef: 10.128.13.0/24 → eni-063e3e5850ec553e6
   ▼
Jobpac-EC2  10.100.1.136 (ens5)
   │  ip_forward=1, source/dest check OFF
   │  iptables MASQUERADE → source becomes 10.81.234.131
   ▼
tun0 ── OpenVPN ──► vpnaccess.nwciqld.com:8443/udp (Sophos, 110.145.247.182)
   ▼
JobPac DB 10.128.13.219  (TCP 449, 8471, 8476)

Return: DB → tun0 → Jobpac-EC2 → [manual route 10.100.1.192/26 via ens5] → task
```

S3 (gateway endpoint) and SES/ECR/Secrets Manager/CloudWatch (IGW + public IP) do
**not** go through the bridge.

---

## 3. Inventory

### AWS (Terraform — `infra/temp_vpn_bridge.tf`, tag `Purpose=jobpac-export-temp-vpn-bridge`)

| Resource | ID / value | Notes |
|---|---|---|
| VPC | `vpc-09665980de9df9cab` (`vpc-jobpac`) | CIDRs `10.1.0.0/24` (unused) + `10.100.1.0/24` (full) + `10.100.10.0/24` (added 2026-11-19, Davichi) |
| private-a | `subnet-0f4c7caffe9446b9d` `10.100.10.0/26` ap-southeast-2a | Moved from `10.100.1.0/26` on 2026-11-19 (subnet recreated). **Bridge test subnet**: associated with the bridge route table (`rtb-0ae5216fe6a9ef8ef`) and allowed on `sg-00887205897db4152`. Tested 2026-11-19: Fargate task `10.100.10.27` reached `10.128.13.219` on 449/8471/8476 (3/3 probes each, ~26 ms) with no EC2 return-route change. Scheduler still uses the bridge subnet. |
| private-b | `subnet-0888f1690bf7bc9f9` `10.100.10.64/26` ap-southeast-2b | Moved from `10.100.1.64/26` on 2026-11-19 (subnet recreated). Same as private-a |
| Bridge subnet | `subnet-0a97fa38922fc00a6` `10.100.1.192/26` ap-southeast-2a | Task runs here |
| Bridge route table | `rtb-0ae5216fe6a9ef8ef` | `10.128.13.0/24 → eni-063e3e5850ec553e6`, `0.0.0.0/0 → igw-0a95fb683b29a9cd1`, S3 endpoint |
| Bridge SG | `sg-00887205897db4152` (on EC2) | In: 449/8471/8476 from bridge subnet. Out: UDP 8443, TCP 80, UDP 53 |
| Task SG | `sg-04ad480df46a87f0e` | On task **and** EC2. Out: 449/8471/8476 to on-prem, 443, 587 |
| IAM role / profile | `jobpac-export-bridge-temp` | `secretsmanager:GetSecretValue` on the 2 VPN secrets only |
| S3 endpoint | `vpce-04d7a166aed0f00cd` | Includes bridge route table |
| Scheduler | `jobpac-export` → bridge subnet | `main.tf`, marked TEMPORARY |

**Hardcoded in Terraform** (must change if the EC2/VPC changes): `vpc_id`,
`route_table_id`, `vpn_gateway_id` (`variables.tf`); ENI `eni-063e3e5850ec553e6`
(`temp_vpn_bridge.tf`); subnet CIDRs and `10.128.13.0/24` (`main.tf`).

### EC2 (hand-built — NOT in Terraform)

| Item | Value |
|---|---|
| Instance | `Jobpac-EC2` / `i-03e129838d814b4f7`, t3.micro, Ubuntu 26.04, x86_64 |
| Private / public IP | `10.100.1.136` (subnet public-a `subnet-05a0fc40e439cffd9`) / `3.25.213.45` (not an EIP — changes if stopped) |
| ENI | `eni-063e3e5850ec553e6` (MAC `02:04:69:01:12:95`) |
| SSH | `ssh -i ~/ssh-key/jobpac-ec2-key.pem ubuntu@3.25.213.45` |
| Packages | `openvpn` 2.7, `iptables-persistent`/`netfilter-persistent`, `awscli`, `jq` |

| Host config | Where | Survives reboot |
|---|---|---|
| Source/dest check disabled | AWS instance attribute | ✅ |
| OpenVPN client `openvpn-client@jobpac` (enabled) | `/etc/openvpn/client/jobpac.conf` + `pass.txt` (root, 600) | ✅ |
| `ip-win32 dynamic` commented out | line 1 of `jobpac.conf` | ✅ |
| IP forwarding | `/etc/sysctl.d/99-jobpac-bridge.conf` | ✅ |
| `-t nat -A POSTROUTING -o tun0 -j MASQUERADE` | `/etc/iptables/rules.v4` | ✅ |
| Return route `10.100.1.192/26 via 10.100.1.129 dev ens5` | live only (`ip route add`) | ❌ **NOT persisted** |

### On-prem / VPN

| Item | Value |
|---|---|
| VPN server | `vpnaccess.nwciqld.com:8443/udp` (Sophos, Davichi-managed) |
| Tunnel IP | `10.81.234.131` — trusted by on-prem; persists per certificate |
| Routes pushed by Sophos | `10.128.13.0/24`, `10.220.210.0/24`, **`10.100.1.0/24`** (whole VPC range) |
| Secrets | `prod/jobpac/openvpn-config` (raw `.ovpn`), `prod/jobpac/openvpn-authpass` (raw, 2 lines: user / pass) |
| DB | `10.128.13.219`, ports 449 (Central/port mapper), 8471 (Database), 8476 (Sign-On) |

---

## 4. Why each piece is needed (gotchas)

1. **Separate subnet/route table** — existing route tables already route
   `10.128.13.0/24` to the VGW; one destination can't have two targets.
2. **`ip-win32 dynamic`** — Windows-only directive in the exported `.ovpn`; breaks the
   Linux client. Comment it out.
3. **Return route** — Sophos pushes `10.100.1.0/24` into the tunnel, which swallows
   replies to the task subnet. The more-specific `10.100.1.192/26 via ens5` fixes it.
4. **MASQUERADE** — Sophos drops traffic from non-pool source IPs (e.g. the task's
   `10.100.1.x`). NAT makes it originate from `10.81.234.131`.
5. **Port 8476** — jt400 contacts the Sign-On Server (port mapper on 449 replies
   `8476`) before the database server. Missing it = silent hang. Permanent fix, keep it
   even after the bridge is gone.
6. **Route target must be in the same VPC** — the task's route table can only point
   at an ENI in its own VPC. Moving the EC2 to another VPC means moving the task too.

---

## 5. Health check

From the laptop:

```bash
export AWS_PROFILE=NWCI-Prod AWS_REGION=ap-southeast-2
aws ec2 describe-instances --instance-ids i-03e129838d814b4f7 \
  --query 'Reservations[].Instances[].[State.Name,PrivateIpAddress,SourceDestCheck]'
aws ec2 describe-route-tables --route-table-ids rtb-0ae5216fe6a9ef8ef \
  --query 'RouteTables[].Routes[].[DestinationCidrBlock,NetworkInterfaceId||GatewayId,State]'
aws s3 ls s3://nwci-pbi-bucket/jobpac-export/ | tail -3     # latest run folders
```

On the EC2:

```bash
systemctl is-active openvpn-client@jobpac
ip -4 addr show tun0 | grep inet          # expect 10.81.234.131
ip route | grep -E '10\.100|10\.128'      # expect 10.100.1.192/26 via ens5 + 10.128.13.0/24 via tun0
sysctl -n net.ipv4.ip_forward             # 1
sudo iptables -t nat -S POSTROUTING       # MASQUERADE on tun0
for p in 449 8471 8476; do timeout 5 bash -c "</dev/tcp/10.128.13.219/$p" && echo "$p open" || echo "$p FAIL"; done
```

End-to-end: manual task run in the bridge subnet

```bash
aws ecs run-task --cluster jobpac-export --launch-type FARGATE \
  --task-definition jobpac-export \
  --network-configuration 'awsvpcConfiguration={subnets=[subnet-0a97fa38922fc00a6],securityGroups=[sg-04ad480df46a87f0e],assignPublicIp=ENABLED}'
# then watch /ecs/jobpac-export in CloudWatch Logs
```

---

## 6. Persist the return route (outstanding TODO)

Netplan merges definitions with the same ID across files, so add a separate file
rather than editing the cloud-init one:

```bash
sudo tee /etc/netplan/60-jobpac-bridge.yaml >/dev/null <<'EOF'
network:
  version: 2
  ethernets:
    ens5:
      routes:
        - to: 10.100.1.192/26
          via: 10.100.1.129
EOF
sudo chmod 600 /etc/netplan/60-jobpac-bridge.yaml
sudo netplan try        # auto-reverts if SSH drops
ip route | grep 10.100.1.192
```

If the task subnet moves (see §9), change `to:` accordingly, or drop this file
entirely if the task subnet is outside `10.100.1.0/24`.

---

## 7. Rebuild the bridge from scratch (new instance)

Use when the EC2 is lost, replaced, or Davichi moves it.

**AWS side**
1. Launch Ubuntu (t3.micro is enough, but see §10) in a **public subnet of the same
   VPC as the task**, with a public IP and outbound internet.
2. Attach SGs: `sg-04ad480df46a87f0e` + bridge SG (new VPC → new SGs via Terraform).
3. Attach instance profile `jobpac-export-bridge-temp`.
4. Disable source/dest check:
   `aws ec2 modify-instance-attribute --instance-id <id> --no-source-dest-check`
5. Update `eni-063e3e5850ec553e6` in `infra/temp_vpn_bridge.tf` to the new ENI;
   `terraform plan` / `apply`.

**On the host**
```bash
sudo apt-get update && sudo apt-get install -y openvpn iptables-persistent awscli jq

# VPN config + credentials from Secrets Manager
sudo install -d -m 755 /etc/openvpn/client
aws secretsmanager get-secret-value --region ap-southeast-2 --secret-id prod/jobpac/openvpn-config \
  --query SecretString --output text | sudo tee /etc/openvpn/client/jobpac.conf >/dev/null
aws secretsmanager get-secret-value --region ap-southeast-2 --secret-id prod/jobpac/openvpn-authpass \
  --query SecretString --output text | sudo tee /etc/openvpn/client/pass.txt >/dev/null
sudo chmod 600 /etc/openvpn/client/jobpac.conf /etc/openvpn/client/pass.txt
sudo sed -i 's/^\s*ip-win32/# ip-win32/' /etc/openvpn/client/jobpac.conf   # Windows-only directive
sudo grep -n auth-user-pass /etc/openvpn/client/jobpac.conf   # must say: auth-user-pass pass.txt

sudo systemctl enable --now openvpn-client@jobpac
ip -4 addr show tun0                       # check tunnel IP (expect 10.81.234.131)

# Forwarding + NAT
echo 'net.ipv4.ip_forward=1' | sudo tee /etc/sysctl.d/99-jobpac-bridge.conf
sudo sysctl --system
sudo iptables -t nat -A POSTROUTING -o tun0 -j MASQUERADE
sudo netfilter-persistent save

# Return route — see §6 (adjust subnet + VPC router IP = subnet base + 1)
```

Then run the health check (§5) and a manual task run before trusting the schedule.

If the tunnel IP is **not** `10.81.234.131`: restart the client to retry; if it
persists (e.g. new certificate from Davichi), ask Davichi to trust the new IP.

---

## 8. Troubleshooting

| Symptom | Likely cause | Check / fix |
|---|---|---|
| Task fails connecting, EC2 can reach DB | Return route missing (reboot) | `ip route \| grep 10.100.1.192`; re-add, persist (§6) |
| Packets reach tun0, no replies | Source IP not trusted | MASQUERADE present? tunnel IP = `10.81.234.131`? |
| JDBC hangs after port 449 | 8476 blocked | Task SG + bridge SG must allow 8476 |
| `tun0` missing | OpenVPN down / creds changed | `journalctl -u openvpn-client@jobpac -n 50`; refresh secrets |
| Route in bridge RT shows `blackhole` | ENI deleted / instance replaced | Update ENI in Terraform (§7 step 5) |
| Slow large tables (~40 min `JHSJBHJP`) | t3.micro / VPN throughput | Consider larger instance; check CPU credits |

Failure email (SES) is sent automatically when any table fails.

---

## 9. Subnet options (if the VPC is reworked)

| Option | Summary | Verdict |
|---|---|---|
| A. Keep `10.100.1.192/26` | No change; depends on manual return route | OK if EC2 untouched; persist route |
| **B. Task subnet in `10.1.0.0/24`** (e.g. `10.1.0.64/26`) | Sophos doesn't push `10.1.0.0/24` → no manual return route needed | **Recommended while bridge exists** — confirm no on-prem overlap with Davichi |
| C. Task in EC2's subnet (public-a) | Needs public RT changed to ENI — breaks "don't touch S2S path", affects box-folder-sync | Avoid |
| **D. Native Site-to-Site** | Task in `public_a`, VGW routes already exist | **End goal** — needs Davichi to advertise `10.128.13.0/24` via BGP |
| E. Add new VPC CIDR | Only if more space needed; avoid overlap with on-prem and `10.81.234.0/24` | As needed |

Note: Sophos pushes only `10.100.1.0/24` into the VPN client, not `10.100.10.0/24`, so a task in the new `10.100.10.x` subnets would need no manual return route on the EC2 — but it still needs a DB route (ENI or VGW) and the items below.

Any task subnet needs: DB route (ENI or VGW), `0.0.0.0/0 → IGW` + public IP, S3
endpoint association, bridge SG ingress from its CIDR, and a return path on the EC2.

---

## 10. Davichi VPC change — checklist

**Ask Davichi**
- [ ] New VPC, or changes inside `vpc-jobpac`? New instance or moved/re-IP'd?
- [ ] New CIDRs / subnets? Is `10.1.0.0/24` free on-prem?
- [ ] Will the OpenVPN profile/cert, pool, or pushed routes change? Will `10.81.234.131` stay trusted?
- [ ] Will `10.128.13.0/24` be advertised over Site-to-Site BGP (enables option D)?
- [ ] DB IP or ports (449/8471/8476) changing?
- [ ] Will they touch `rtb-08f4310958a251a2b` (`sophos-davichi-private`), the VGW, or SGs `sg-04ad480df46a87f0e` / `sg-00887205897db4152`?
- [ ] Change window — avoid Mon–Fri 16:00 UTC (export) and 13:30 / 23:30 UTC (box-folder-sync, which runs in public-a `subnet-05a0fc40e439cffd9`).

**Before**
- [ ] Persist return route (§6)
- [ ] Note current state (§5 health check output)

**After**
- [x] 2026-11-19: `10.100.10.0/24` added to the VPC; `private_a`/`private_b` CIDRs updated in `main.tf` and applied (plan clean afterwards)
- [ ] BGP: Davichi says Sophos is updated, but as of 2026-11-19 AWS still shows 1 accepted route per tunnel (`10.220.210.0/24` only) — ask for `advertised-routes` output; success = 2 accepted routes
- [ ] Update remaining Terraform IDs/CIDRs (`variables.tf`, ENI in `temp_vpn_bridge.tf`, scheduler subnet in `main.tf`)
- [ ] `terraform plan` — check for drift in Davichi-owned route table
- [ ] Redo host config if instance is new (§7)
- [ ] Health check + manual `run-task` (§5) before the next 2 AM run
- [ ] Check box-folder-sync still runs

---

## 11. Decommission (once Site-to-Site carries `10.128.13.0/24`)

1. `main.tf`: scheduler subnet back to `aws_subnet.public_a.id`.
2. Delete `infra/temp_vpn_bridge.tf`; remove `aws_route_table.bridge_temp.id` from
   `aws_vpc_endpoint.s3.route_table_ids`; `terraform apply`.
3. EC2: re-enable source/dest check, detach `jobpac-export-bridge-temp` profile,
   remove MASQUERADE + return route (and `/etc/netplan/60-jobpac-bridge.yaml`),
   `systemctl disable --now openvpn-client@jobpac`.
4. Decide whether to keep `Jobpac-EC2` (predates this project).
5. Keep `jobpac_db_ports = [449, 8471, 8476]`.

---

## 12. What Davichi may change (reviewed 2026-11-16)

Jobpac-EC2 is used only as the bridge (listening: SSH + local DNS; no other
services, crons, or users). Unattended-upgrades on, auto-reboot **off**.

### 🟢 Safe — no impact on the export

| Item | Note |
|---|---|
| Site-to-Site VPN, VGW `vgw-051bc5684227443e2`, CGW, BGP | Bridge doesn't use them. Advertising `10.128.13.0/24` is welcome (lets us retire the bridge) |
| Route table `rtb-08f4310958a251a2b` (`sophos-davichi-private`), private-a/b subnets | Not on the current path. Tell us so Terraform stays in sync |
| Detached VGW `vgw-03094d1cb7c47bc46`, Azure CGW, other VPCs | Unrelated |
| Tightening SSH (port 22 is open to `0.0.0.0/0` on `sg-04ad480df46a87f0e`) | Recommended — just keep an allowed IP for us |
| OS patching (no reboot) | Fine |

### 🟡 OK with coordination — we must update something

| Change | What breaks / what we do |
|---|---|
| Reboot or stop/start EC2 (incl. resizing the instance) | Return route lost → **persist §6 first**. Public IP changes (no EIP) |
| Rebuild EC2 / new AMI / new ENI | Redo §7; update ENI in Terraform |
| Change EC2 subnet or private IP | ENI route + return-route gateway (`10.100.1.129`) change |
| Change VPC CIDR / subnet layout | Re-carve subnets (§9); Sophos pushed routes must match |
| Change routes Sophos pushes to the VPN client | Stop pushing `10.100.1.0/24` = fine; pushing `10.1.0.0/24` would break option B |
| Rotate VPN username/password | Update secret `prod/jobpac/openvpn-authpass` before rotating |
| Reissue `.ovpn` profile / client cert | Update `prod/jobpac/openvpn-config`; comment out `ip-win32`; tunnel IP must stay trusted |
| Renew/replace Sophos appliance certificate | Client pins `verify-x509-name … CN=SophosApplianceCertificate_C1A0A4BJPDK2D09` → tunnel fails until config updated |
| Sophos cipher changes | Client config sets `cipher AES-128-CBC`; check with us before dropping it |
| DB IP change | Update `prod/jobpac/db2` secret (+ CIDR in Terraform if subnet changes) |
| Detach IAM profile `jobpac-export-bridge-temp` | No immediate break (secrets already on disk); needed for any rebuild/refresh |

### 🔴 Do not change — breaks the export immediately (unless part of an agreed cutover)

| Item | Why |
|---|---|
| Move Jobpac-EC2 out of `vpc-jobpac`, or delete ENI `eni-063e3e5850ec553e6` | Task route target disappears |
| Re-enable source/dest check | EC2 stops forwarding |
| Remove `sg-00887205897db4152` / `sg-04ad480df46a87f0e` from EC2, or ports 449/8471/8476 | JDBC blocked |
| Bridge subnet `subnet-0a97fa38922fc00a6` / route table `rtb-0ae5216fe6a9ef8ef` | The task runs there |
| IGW `igw-0a95fb683b29a9cd1`, S3 endpoint `vpce-04d7a166aed0f00cd` | Task needs them for S3, SES, ECR, Secrets Manager, logs |
| public-a `subnet-05a0fc40e439cffd9` | EC2 and box-folder-sync live there |
| On EC2: stop `openvpn-client@jobpac`, remove MASQUERADE, `ip_forward`, return route | Bridge stops working |
| On Sophos: un-trust `10.81.234.131`, revoke the VPN user/cert, block 449/8471/8476 from the VPN pool | DB unreachable |

### Review findings (not urgent, worth fixing)

- Return route still not persisted (§6) — the #1 risk.
- SSH open to the world on a shared SG.
- SSM agent installed but IAM profile lacks `AmazonSSMManagedInstanceCore` — adding it would allow shell access without SSH (useful for Davichi too).
- No EIP — public IP changes on stop/start (only affects SSH, not the tunnel).
- Single instance, single AZ, t3.micro — no redundancy; tunnel health only noticed via the failure email at run time.
