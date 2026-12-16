# Security Hardening (Public/Private Networking) — Implementation Plan

Goal: set a clear line between **public** services (exposed via cloudflare tunnels, such as minecraft) and **private** services (Vaultwarden, Grafana, Pi-hole, RCON admin, k3s API, SSH). Then harden each layer (edge, host, cluster, workload, GitOps) so that adding a new public service is a checklist, not a new risk.

**Status: planning only. Nothing in this doc is deployed yet.**

Findings below were gathered on 2026-12-06 from the repo, the live cluster
(`kubectl`), `alpha` over SSH, and the Cloudflare API (read-only).

## Threat model (what we are defending against)

1. **Internet → public service → lateral movement.** A public app
   (a modded Minecraft server with ~100 third-party jars today, a website
   tomorrow) gets popped and is used to reach Vaultwarden, the k8s API,
   secrets, or the LAN.
2. **Internet → accidental exposure.** A private service becomes publicly
   reachable by mistake: a router port-forward, UPnP, a relay mod, a too-broad
   tunnel rule, or a Host-header trick through a shared ingress.
3. **LAN/tailnet → cluster.** Any device on `10.0.0.0/24` (IoT, guests) or any
   tailnet member can reach every node port, because of the subnet router plus
   `trustedInterfaces = ["tailscale0"]`.
4. **Supply chain / GitOps.** The repo is **public** (GitHub API returns 200
   unauthenticated). Whoever controls `main` controls the cluster through Flux.

## Current state — findings

Severity reflects exposure *after* the website goes public.

| # | Sev | Finding | Evidence |
|---|-----|---------|----------|
| F1 | **High** | **`e4mc` mod installed on the server.** e4mc's purpose is to publish a server to the internet through its own public relay (`*.e4mc.link`), bypassing the Cloudflare tunnel entirely. It is currently failing auth (~190 `authentication failed` errors in the logs), but it keeps retrying. | `k8s/apps/minecraft.yaml:153`, `kubectl logs deploy/minecraft` |
| F2 | **High** | **SSH password login is effectively still on.** `PasswordAuthentication no`, but `KbdInteractiveAuthentication yes` + `UsePAM yes`, and both `cooper` and `root` have passwords set (`passwd -S` → `P`). PAM keyboard-interactive accepts the password. | `sshd -T`, `nix/configuration.nix:31-34` |
| F3 | **High** | **Minecraft whitelist off.** `white-list=false` and `enforce-whitelist=false`, and the tunnel has no Cloudflare Access policy. Anyone with a Microsoft account who knows `minecraft.cglavin50.com` can join. | `/data/server.properties`, `minecraftServer.whitelist: ""` |
| F4 | **High** | **Zero NetworkPolicies outside `flux-system`.** They would be enforced (kube-router `KUBE-ROUTER-*` chains exist), but none exist, so the Minecraft pod can reach Vaultwarden, RCON, Loki/MinIO, Grafana, the k8s API and the whole LAN. | `kubectl get networkpolicy -A` |
| F5 | **High** | **Vaultwarden `SIGNUPS_ALLOWED=true`.** Any LAN or tailnet device can register an account. | `k8s/apps/vaultwarden.yaml:63-64` |
| F6 | Med | **The NixOS firewall does not protect LoadBalancer/NodePort services.** klipper-lb (`svclb-*`) and kube-proxy DNAT in `PREROUTING` (`CNI-HOSTPORT-DNAT`, `KUBE-SERVICES`), which runs before `nixos-fw` (INPUT). Traefik 80/443, Minecraft 25565, Pi-hole 53 and the Pi-hole NodePorts (incl. DHCP 67/udp) are reachable LAN-wide whatever `networking.firewall` says. | `iptables -t nat -S PREROUTING`, `kubectl get svc -A` |
| F7 | Med | **k3s control-plane ports are open to the whole LAN.** 2379/2380 (etcd), 6443, 10250, 9100 are in `allowedTCPPorts`, and flannel VXLAN 8472/udp is unauthenticated and unencrypted. A LAN device can inject packets into the pod network. | `nix/k3s-config.nix`, `iptables -S nixos-fw` |
| F8 | Med | **The tailnet gets the entire LAN plus every node port.** alpha advertises `10.0.0.0/24`, and `tailscale0` is a trusted interface. No Tailscale ACL policy is in the repo. The Discord bot holds a `TAILSCALE_KEY`. If it adds users to the tailnet, those users inherit all of this. | `nix/alpha.nix:18-23`, `nix/configuration.nix:27`, `k8s/apps/discord-bot.yaml:33-37` |
| F9 | Med | **Public DNS wildcard `*.cglavin50.com` and apex `A 10.0.0.50`** (unproxied). This leaks the internal topology, and it collides with putting the website on the apex. Pi-hole also overrides `cglavin50.com → 10.0.0.50`, so LAN clients would never reach a public apex site. | `tofu/cloudflare.tf:2-20`, `pihole.yaml:43-46` |
| F10 | Med | **cloudflared is 2 years stale** (`2024.12.2`; it logs that `2026.12.0` is available daily). The tunnel token is passed via `args` (`--token $(TUNNEL_TOKEN)`), so it shows up in the process cmdline. There is no `securityContext`. | `cloudflared.yaml:42-48` |
| F11 | Med | **k3s secrets encryption at rest is disabled.** Secrets sit in etcd/SQLite in plaintext. | `k3s secrets-encrypt status` |
| F12 | Med | **No Pod Security Admission labels** on any app namespace, and few `securityContext`s: Minecraft runs as non-root, cloudflared/Vaultwarden/discord-bot are unset. Every pod automounts a ServiceAccount token. | `kubectl get ns --show-labels` |
| F13 | Med | **Traefik serves plain HTTP on :80** with no redirect. The `rcon.cglavin50.com` Ingress (a full server console) has no `tls`, so it answers over HTTP too. There is no IP allowlist on internal routes, so one router port-forward would expose everything. | traefik args, `minecraft.yaml:243-248` |
| F14 | Low | **Cloudflare zone hardening is not codified.** DNSSEC is disabled. The tofu token can't even read zone settings (403), so SSL mode, minimum TLS, HSTS and WAF state are unknown and unmanaged. | Cloudflare API |
| F15 | Low | **Plaintext secrets in local tofu state** (tunnel token, `kubernetes_secret_v1`). The file is gitignored but unencrypted on disk. | `tofu/terraform.tfstate` |
| F16 | Low | **Supply chain.** `cglavin50/homelab-discord-bot:latest`. Mods are fetched by URL with no hash, some `allowedVersionType: alpha`. Flux does no commit verification. The repo is public and `main` is the deploy trigger. | `discord-bot.yaml:21`, `minecraft.yaml:94,111`, `gotk-sync` |
| F17 | Low | Passwordless sudo, and `cooper` is a Nix `trusted-user` (both already `TODO` in the code). `AllowAgentForwarding`/`AllowTcpForwarding yes`, `PermitRootLogin prohibit-password`. | `nix/configuration.nix:42-50` |

What is already good: `online-mode=true` and `enforce-secure-profile=true` on
Minecraft. Vaultwarden `ADMIN_TOKEN` is an argon2 hash. cert-manager uses a
**separate** Cloudflare token from tofu. There is no host-level IPv6 exposure
(only the Tailscale ULA). Tailscale SSH is off. Secrets are SOPS-encrypted. CI
runs gitleaks.

---

## Target architecture

```mermaid
flowchart LR
  subgraph Internet
    U[Players / visitors]
  end
  subgraph Cloudflare
    A[Access policy<br/>minecraft only]
    W[WAF + rate limit<br/>website]
    T[Tunnel edge]
  end
  subgraph Cluster
    CF[cloudflared<br/>ns: cloudflared]
    MC[minecraft<br/>ns: gaming]
    WEB[website<br/>ns: public-web]
    TR[Traefik<br/>internal only]
    PRIV[vaultwarden / grafana /<br/>pihole / rcon]
  end
  subgraph Private
    L[LAN 10.0.0.0/24]
    TS[Tailnet]
  end
  U --> A --> T
  U --> W --> T
  T --> CF
  CF -- "tcp://minecraft.gaming:25565" --> MC
  CF -- "http://website.public-web:80" --> WEB
  CF -. "NetworkPolicy: denied" .-x TR
  L --> TR
  TS --> TR
  TR --> PRIV
  MC -. "NetworkPolicy: denied" .-x PRIV
  WEB -. "NetworkPolicy: denied" .-x PRIV
```

Invariants this plan enforces:

1. **The only inbound path from the internet is the Cloudflare tunnel.** No
   router port-forwards, no UPnP, no relay mods. cloudflared makes outbound
   connections only.
2. **Tunnel ingress rules point at a specific Service, never at Traefik.**
   Traefik is the private ingress. If the tunnel pointed at it, a
   `Host: vault.cglavin50.com` header from the internet would reach
   Vaultwarden. The catch-all stays `http_status:404`.
3. **Public workloads live in their own namespaces with default-deny
   NetworkPolicy.** Ingress is allowed only from `cloudflared`. Egress is
   allowed only to DNS and the internet (no RFC1918, no cluster CIDRs).
4. **Private hostnames are not in public DNS.** They resolve only via Pi-hole
   (LAN) and Tailscale split DNS (remote).
5. **Every host-level and LAN-reachable port has a stated reason** and the
   narrowest source range.

---

## Milestone 0 — Immediate fixes (do first, each is small)

- [x] **F1** Remove `e4mc` from `MODS` in `k8s/apps/minecraft.yaml`. It is a
      client-side "open to LAN → internet" mod and has no place on a dedicated
      server. Delete `/data/mods/e4mc-*.jar` if the image doesn't prune it.
  - Verify: `kubectl -n gaming logs deploy/minecraft | grep -c e4mc` → 0 after
    restart.
- [x] **F2** `nix/configuration.nix` `services.openssh.settings`:
      `KbdInteractiveAuthentication = false; PermitRootLogin = "no";
      AllowAgentForwarding = false; X11Forwarding = false;`
      Optionally `AllowUsers = ["cooper"]`. Also consider
      `users.mutableUsers = false` with `hashedPassword = "!"` for root.
  - Verify: `ssh -o PreferredAuthentications=keyboard-interactive,password
    -o PubkeyAuthentication=no cooper@10.0.0.50` → `Permission denied
    (publickey)`.
- [x] **F3** Turn on the whitelist: `minecraftServer.whitelist: "LongMan3,bossman629,…"`
      and add `extraEnv.ENFORCE_WHITELIST: "true"`. Use a list rather than
      `OVERRIDE_WHITELIST`, so `/whitelist add` in-game still works if you want
      that. Pick one source of truth.
  - Done as an **interim static list** (`LongMan3,bossman629` + `ENFORCE_WHITELIST`).
      The long-term source of truth is RCON via the Discord bot — see the
      "Follow-up" section below.
  - Verify: `server.properties` shows `white-list=true`,
    `enforce-whitelist=true`, and a non-listed account is rejected.
- [x] **F5** Vaultwarden: `SIGNUPS_ALLOWED=false`, keep `INVITATIONS_ALLOWED`
      (default true) so the admin panel can invite users. Also set
      `SHOW_PASSWORD_HINT=false`.
- [x] **F10** cloudflared: bump the image to the current release, pinned by
      digest. Drop `--token $(TUNNEL_TOKEN)` from `args`, because cloudflared
      reads `TUNNEL_TOKEN` from the env natively. Add
      `securityContext: {runAsNonRoot: true, runAsUser: 65532,
      readOnlyRootFilesystem: true, allowPrivilegeEscalation: false,
      capabilities: {drop: [ALL]}}`, `automountServiceAccountToken: false`,
      and a `--metrics 0.0.0.0:8000` arg so the existing `cloudflared-metrics`
      Service actually has a target.
- [ ] **Router audit (manual, outside this repo).** Confirm **zero**
      port-forwards to `10.0.0.50/60/70`, UPnP/NAT-PMP **disabled**, and the
      router admin UI not reachable from the WAN. Record the result here. This
      is the single assumption that keeps every LAN-only finding (F6, F7, F13)
      from being an internet finding.

## Follow-up: Discord-bot–managed whitelist (RCON)

Decision (2026-12-12): the whitelist is enforced **now** via an interim static
list, but the long-term source of truth is the live server (RCON), managed by
the homelab Discord bot (`!wl add/remove/list`) and in-game ops. This supersedes
a static chart list once the bot lands. Bot repo `cglavin50/homelab-discord-bot`
is private; spec below is at the RCON layer.

Interim (F3 enforced):
- [x] `minecraftServer.whitelist: "LongMan3,bossman629"`,
      `extraEnv.ENFORCE_WHITELIST: "true"`.
- [ ] Confirm whether itzg re-writes `whitelist.json` from the non-empty
      `whitelist` env on every start (it likely does today, so RCON-added
      players would be lost on restart until the source of truth flips —
      acceptable for the interim; baked into the migration note).

To land the bot-managed path:
- [ ] Bot: add an RCON client + `!wl add|remove|list` (admin/op role-gated).
      Add `RCON_HOST=minecraft-rcon.gaming.svc.cluster.local`, `RCON_PORT=25575`,
      `RCON_PASSWORD` (from `minecraft-rcon-secret`) to the bot's SOPS secret/env.
- [ ] Validate usernames `^[A-Za-z0-9_]{3,16}$` before sending to RCON (rejects
      command injection like `!wl add a; stop`); rate-limit.
- [ ] NetworkPolicy: open `gaming` RCON 25575 to `services/discord-bot` in
      `minecraft-ingress`, and add a matching narrow `services` egress (the bot's
      egress today allows only public internet).
- [ ] Depends on M4: strong random `rcon-password` before the bot is meaningful.
- [ ] Migration: once the bot is live, set `minecraftServer.whitelist` back to
      `""` and rely on RCON + the existing `whitelist.json` (`ENFORCE_WHITELIST`
      stays). Watch one restart to confirm entries survive.
- [ ] M7 tie-in: the "lost connection: You are not white-listed" alert is now
      reachable once enforcement is on.

## Milestone 1 — Public/private DNS and hostname split

Decision: **private services move under a dedicated subdomain**
(`*.home.cglavin50.com`) that never appears in public DNS. The apex and
explicit public names (`cglavin50.com`, `www`, `minecraft`) belong to the
tunnel. This removes F9's collision with the website and stops one wildcard
from meaning both "public" and "LAN".

- [x] `tofu/cloudflare.tf`: delete `cloudflare_dns_record.root` and
      `.wildcard` (and the `private_ip` var). cert-manager DNS01 does not need
      A records. It only writes `_acme-challenge` TXT.
      (Code landed 2026-12; `tofu apply` pending.)
- [x] `k8s/infrastructure/configs/cert-manager.yaml`: wildcard cert for
      `*.home.cglavin50.com` (`wildcard-home-tls`), still DNS01 via Cloudflare.
      Leave public hostnames to Cloudflare's edge cert, because traffic to
      them arrives via the tunnel, not via Traefik.
- [x] Rename internal routes: `vault.home…`, `grafana.home…`, `pihole.home…`,
      `rcon.home…`. Update Vaultwarden `DOMAIN` (clients must re-point; the
      vault data is unaffected).
      Grafana (`grafana.cglavin50.com` → `grafana.home…`) and rcon
      (`rcon.cglavin50.com` → `rcon.home…`) migrated 2026-12-15 alongside M2;
      vault and pihole were already on `*.home`. Vaultwarden `DOMAIN` is
      already `https://vault.home.cglavin50.com`.
- [x] Pi-hole: dnsmasq wildcard `address=/home.cglavin50.com/10.0.0.50` under
      `dnsmasq.customDnsEntries` (chart writes these verbatim into
      `02-custom.conf`, so full dnsmasq syntax is required). The old top-level
      `customDnsEntries` was on the wrong path AND in an invalid
      `"ip domain"` format — never effective; `*.cglavin50.com` was actually
      resolving via the (now-deleted) public wildcard. The stale `cglavin50.com`
      override is removed here.
- [x] Tailscale DNS as code (`tofu/tailscale.tf`): `tailscale_dns_preferences`
      (`magic_dns = true`) and `tailscale_dns_split_nameservers`
      (`home.cglavin50.com` → `10.0.0.50`, reachable over the subnet route), so
      remote tailnet clients resolve internal names without public records —
      **replaces the admin-console click**. `tofu import` the existing split
      DNS/preferences first so the first apply renders, not resets.
- Verify: `dig @1.1.1.1 vault.home.cglavin50.com` → NXDOMAIN,
  `dig @10.0.0.50 vault.home.cglavin50.com` → `10.0.0.50`, and the same from
  a tailnet device off-LAN (`dig @100.100.100.100 vault.home.cglavin50.com` →
  `10.0.0.50` once the split NS is live). `tofu plan` → no diff on all
  `tailscale_*` resources after a clean apply.

### Tailscale as code — migrate the rest of the tailnet into this repo

Goal: no Tailscale setting lives in the admin console or in the Discord bot's
hands. Everything is declared in `tofu/` via the `tailscale/tailscale`
provider (~> 0.30.0), so the repo is the single source of truth for the
tailnet — the same way Cloudflare already is.

- [ ] `tofu/providers.tf` + `variables.tf`: add
      `tailscale = { source = "tailscale/tailscale", version = "~> 0.30.0" }`;
      auth via `TAILSCALE_API_KEY` (SOPS-encrypted like the other tofu
      secrets). Scope the key to DNS/ACL/devices/keys so tofu can manage the
      whole tailnet.
- [ ] **Import before apply**: `tofu import` the live state — ACL JSON, split
      DNS, device tags, the subnet-route approval — so the first `tofu apply`
      is a no-op render, not a destructive rewrite.
- [ ] Devices & routing (retires the manual step in `nix/alpha.nix`,
      "# make sure to approve in the UI"):
      - `data "tailscale_device"` per node (alpha, bravo, charlie by name).
      - `tailscale_device_subnet_routes` on alpha → `10.0.0.0/24` (the route
        becomes declared, not click-approved).
      - Device tagging (`tag:homelab`) is **deferred to Milestone 3**, where the
        `tailscale_acl` must first declare the tag's owner — the API rejects an
        unowned tag (apply returned 400 "invalid or not permitted").
      - Optional `tailscale_device_authorization` for node pre-approval.
- [ ] `tailscale_acl` — policy content stays specced in Milestone 3; the
      provider/auth setup lands here. Groups: `admin` (you) vs everyone else
      (friends, the bot's devices): no implicit `10.0.0.0/24`, tagged nodes.
- [ ] Bot credentials (resolves open question 1 / F8) — **deferred to the
      Discord-bot rewrite.** When the bot is rewritten, move `TAILSCALE_KEY`
      out of the manual `discord-secret` and into tofu: `tailscale_oauth_client`
      with only the scopes the bot needs (`devices:core` for invite/approve;
      `keys` if it also issues auth keys), delivered to the cluster via the
      `kubernetes_secret_v1` pattern from `tofu/cloudflare.tf`. Until then, the
      M3 ACL is the control that keeps invited devices off the LAN.
- [ ] `tailscale_dns_nameservers` / `dns_search_paths` only if node DNS should
      not be Pi-hole (rides the optional M3 nameserver item) — otherwise
      untouched.
- Verify: from an off-LAN tailnet device the split DNS above resolves; `tofu
  plan` clean; the alpha.nix "approve in the UI" comment is gone; no settings
  remain console-only.

Tradeoff: one-time rename churn (bookmarks, Vaultwarden clients). The
alternative is keeping the flat names and adding explicit public records that
override the wildcard. That works, but it keeps public and private hostnames
in one namespace, which is the source of the Host-header and apex-collision
risks.

## Milestone 2 — Make Traefik explicitly private (F6, F13)

Configure the bundled Traefik via a k3s `HelmChartConfig`
(`k8s/infrastructure/configs/traefik-config.yaml`, `kube-system/traefik`):

- [x] `ports.web.redirections.entryPoint: {to: websecure, scheme: https,
      permanent: true}`.
      Implemented in `k8s/infrastructure/configs/traefik-config.yaml`. NB: the
      k3s-embedded traefik chart is the Rancher-packaged v40.x, whose value path
      is `ports.web.http.redirections.entryPoint` (nested under `http`), not the
      OSS `ports.web.redirections`. Validated by rendering that chart.
- [x] A `TLSOption` with `minVersion: VersionTLS12` and
      `sniStrict: true`, so unknown SNI gets no default cert.
      Named `internal-tls` (not `default`, to avoid clashing with the chart's
      rendered `default` TLSOption) in `traefik-middlewares.yaml`; referenced
      explicitly via `tls.options` on every internal IngressRoute.
- [x] Middleware `internal-only`: `ipAllowList.sourceRange: [10.0.0.0/24,
      100.64.0.0/10, fd7a:115c:a1e0::/48]`, applied to every internal
      IngressRoute. With `externalTrafficPolicy: Cluster`, the source IP is
      SNAT'd. `service.spec.externalTrafficPolicy: Local` is set in
      `traefik-config.yaml` so the allowlist sees real client IPs.
- [x] Middleware `secure-headers`: HSTS, `X-Content-Type-Options`,
      `Referrer-Policy`, `frame-deny`.
- [x] Convert the `minecraft-rcon` chart `Ingress` to an `IngressRoute` on
      `websecure` with `internal-only` (chart `ingress.enabled: false`; the
      `minecraft-rcon-rcon-web-admin` Service serves http 80→4326 and ws
      4327→4327). It no longer answers over HTTP.
- [x] Enable Traefik access logs (JSON to stdout). Alloy already ships pod
      logs to Loki.
      Value path is `logs.access` in the v40 Rancher chart.
- [x] Prune LAN-exposed services: `serviceDhcp.enabled: false` (Pi-hole does
      not serve DHCP; the NodePort was dead) and `serviceDns.type: ClusterIP`
      (the chart's NodePort DNS services were redundant —
      `pihole-dns-external` already covers LAN DNS on 53).
- [x] Decide on Minecraft `serviceType: LoadBalancer`: **kept** (2026-12-15).
      LAN/tailnet players connect directly to `10.0.0.x:25565`; the whitelist
      is the boundary. The flannel ipBlocks stay in `minecraft-ingress`.
- Verify: `curl -sI http://grafana.home.cglavin50.com` → 308.
  From a pod in a non-allowlisted range (e.g. a debug pod hitting Traefik's
  ClusterIP with the `Host` header), the response is 403.

## Milestone 3 — Host hardening (NixOS, F7, F8, F17)

- [ ] `nix/k3s-config.nix`: stop opening cluster ports to the whole LAN.
      Replace `allowedTCPPorts`/`allowedUDPPorts` with source-scoped rules in
      `networking.firewall.extraCommands` (iptables backend, as today):
      - 2379, 2380, 10250, 9100, 8472/udp (or 51820/udp, see below) → only
        from `10.0.0.50,10.0.0.60,10.0.0.70`.
      - 6443 → nodes plus the admin workstation IP (or tailnet-only. The
        `--tls-san=100.74.55.105` already supports kubeconfig via Tailscale.
        Moving `kubeconfig.yaml` `server:` to the tailnet IP lets you close
        6443 to the LAN entirely).
      - Mirror the rules in `extraStopCommands`.
- [ ] Encrypt node-to-node pod traffic: k3s
      `--flannel-backend=wireguard-native` on all three servers, and open
      51820/udp between nodes only. **Disruptive**: it needs a coordinated
      restart of all nodes, because flannel backends cannot mix. Do it in a
      maintenance window.
- [ ] Remove `trustedInterfaces = ["tailscale0"]` (it's in both
      `configuration.nix` and `k3s-config.nix`). Open only what the tailnet
      needs (22, 6443) via `interfaces.tailscale0.allowedTCPPorts`. Access to
      LAN services over the subnet route is governed by Tailscale ACLs, not the
      host firewall.
- [ ] Tailscale ACL policy as code: `tailscale_acl` in `tofu/tailscale.tf`
      (provider/auth set up in Milestone 1's "Tailscale as code" section).
      Groups: `admin` (you) gets `*:*`; anyone else (friends, the Discord
      bot's devices) gets **no** `10.0.0.0/24` access unless explicitly
      granted. The ACL policy must declare the tag owner first —
      `"tag:homelab": ["autogroup:admin"]` (or the admin user) — then add
      `tailscale_device_tags` → `tag:homelab` (tagging landed in M3, not M1).
      Disable key expiry only for tagged nodes.
- [ ] Dedicated deploy user (resolves the two existing TODOs):
      `users.users.deploy` with only the SSH key, `nix.settings.trusted-users
      = ["deploy"]`, and `security.sudo.extraRules` for `deploy` → NOPASSWD.
      Then `wheelNeedsPassword = true` for `cooper` (set a `hashedPassword`)
      and `colmena deployment.targetUser = "deploy"`.
- [ ] Quick wins: `services.fail2ban` or `sshguard` is optional, because SSH is
      LAN/tailnet-only with key auth. Set
      `boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = 1`; leave
      `ip_forward` alone, since k3s/tailscale need it.
- [ ] Replace `nameservers = ["8.8.8.8"]` with Pi-hole (with a public
      fallback) if you want node DNS to go through the same filter. This is
      optional and not a security requirement.
- Verify from a non-node LAN host: `nc -zv 10.0.0.50 2379` → refused or
      timed out; `nc -zv 10.0.0.50 6443` → as decided. `kubectl get nodes`
      still works and all nodes stay `Ready`.

## Milestone 4 — Cluster hardening (F4, F11, F12)

- [ ] **Default-deny NetworkPolicy per app namespace** (`gaming`, `services`,
      `cloudflared`, `pihole`, `monitoring`, and the new `public-web`), plus an
      explicit allow list:

      | Namespace | Ingress from | Egress to |
      |-----------|--------------|-----------|
      | `cloudflared` | none (the metrics port only from `monitoring`) | `0.0.0.0/0` except RFC1918/CGNAT on 7844 (tunnel) + 443; `gaming/minecraft:25565`; `public-web/*:80`; kube-dns |
      | `gaming` (minecraft) | `cloudflared`; `kube-system` svclb if LoadBalancer is kept; `gaming/rcon-web-admin` → 25575 only; `monitoring` | kube-dns; internet except `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10` (Mojang session server, mod CDNs) |
      | `public-web` (website) | `cloudflared` only | kube-dns; its own DB/cache in-namespace if any; internet except RFC1918/CGNAT **only** if SSR load functions call external APIs |
      | `services` (vaultwarden) | `kube-system` Traefik | kube-dns; SMTP/push if used |
      | `services` (discord-bot) | none | kube-dns; internet (Discord, Tailscale API) |
      | `monitoring` | Traefik → grafana; intra-namespace | intra-namespace; node IPs :9100/:10250; kube-apiserver |

      kube-router enforces `ipBlock` with `except`. Test each namespace
      right after applying, because the Minecraft startup mod downloads are
      the most likely thing to break.
- [ ] **Pod Security Admission labels**: `enforce: restricted` on `public-web`
      and `cloudflared`. `enforce: baseline` + `warn: restricted` on `gaming`,
      `services`, `pihole`. `monitoring` needs `privileged` for node-exporter,
      so use `warn` only there.
- [ ] Per-workload `securityContext` (drop ALL caps, no privilege escalation,
      seccomp `RuntimeDefault`, read-only root where the image allows) and
      `automountServiceAccountToken: false` on cloudflared, vaultwarden,
      discord-bot, minecraft, and rcon-web-admin. None of them talk to the
      k8s API today.
- [ ] **Secrets encryption at rest**: add `--secrets-encryption` to
      `services.k3s.extraFlags` on all servers, then
      `k3s secrets-encrypt rotate-keys` to re-encrypt existing secrets. Do
      alpha first, then bravo/charlie, as k3s HA docs require.
- [ ] RCON: generate a long random `rcon-password` if it isn't already, and
      confirm the `minecraft-rcon` Service is ClusterIP-only (it is today) and
      covered by the `gaming` NetworkPolicy.
- Verify: `kubectl -n gaming exec deploy/minecraft -- sh -c 'nc -zv -w2
  vaultwarden.services 80'` fails; `… nc -zv -w2 sessionserver.mojang.com 443`
  succeeds; `k3s secrets-encrypt status` → `Enabled`.

## Milestone 5 — Cloudflare edge (F3, F14, F15)

- [ ] Tofu token: add **Zone Settings: Edit**, **Zone WAF: Edit**, and
      **DNSSEC: Edit** (zone-scoped) so the zone can be managed in code. Keep
      cert-manager's token at DNS:Edit for this zone only. Verify its scope in
      the dashboard.
- [ ] `tofu/`: manage zone settings explicitly (`cloudflare_zone_setting`):
      `ssl = strict`, `min_tls_version = 1.2`, `always_use_https = on`,
      `tls_1_3 = on`, HSTS (`security_header`), `automatic_https_rewrites =
      on`. Tunnel origins are plain HTTP inside the cluster. That's fine,
      because the edge↔cloudflared hop is already encrypted.
- [ ] DNSSEC: `cloudflare_zone_dnssec`, then add the DS record at the
      registrar.
- [ ] **Cloudflare Access for Minecraft**: a `cloudflare_zero_trust_access_application`
      (type `self_hosted`, domain `minecraft.cglavin50.com`) with an allow
      policy of an explicit email list (one-time PIN). Players already use
      `cloudflared access tcp` to connect through a TCP tunnel route. Access
      adds a browser login step in front of it, so randos can't even open a
      TCP session. The Minecraft whitelist (Milestone 0) remains the second
      layer.
- [ ] Website edge rules (applied once it exists): managed WAF ruleset (free
      tier), a rate-limiting rule on non-static paths, Bot Fight Mode, cache
      rules for static assets. Don't put Access in front of a public website.
- [ ] Tunnel ingress list stays explicit: one rule per hostname → one
      specific Service; catch-all `http_status:404`. **Never**
      `service: https://traefik.kube-system…`.
- [ ] **OpenTofu state encryption** (tofu ≥1.7; repo pins 1.11.1): add an
      `encryption {}` block with a `pbkdf2` key provider (passphrase in
      `.env`/password manager) and a `state`/`plan` method, then migrate the
      existing state with `fallback` once. Optionally move state off-laptop
      (R2 backend) once it's encrypted.
- [ ] Remove the stray `cloudflare_dns_record.tunnel_txt` unless something
      consumes it. Cloudflared doesn't need it.
- Verify: `dig +dnssec cglavin50.com` shows `ad`; SSL Labs grade A for the
  website; `cloudflared access tcp --hostname minecraft.cglavin50.com …`
  prompts a login; a non-allowlisted email is denied.

## Milestone 6 — GitOps / supply chain (F16)

The repo is public and Flux deploys `main`, so GitHub account security is
cluster-admin security.

- [ ] GitHub: hardware-key 2FA, branch protection on `main` (PRs required,
      `base-checks` must pass, no force-push), and the Flux deploy key
      read-only (verify it is).
- [ ] Sign commits (SSH signing), then `GitRepository.spec.verify` in
      `k8s/flux-system/gotk-sync.yaml` with the public key, so Flux refuses
      unsigned revisions.
- [ ] Pin images by digest: discord-bot (`:latest` → a versioned tag plus
      digest), cloudflared, vaultwarden. Add Renovate (or Flux image
      automation) for update PRs, so pinning doesn't mean going stale again
      the way cloudflared did.
- [ ] Minecraft mods: drop `allowedVersionType: alpha` unless a specific mod
      needs it (it was added for `c2me`). Pin that one by direct URL like the
      others. Treat the mod list as untrusted code. That's what Milestone 4's
      `gaming` NetworkPolicy exists to contain.
- [ ] CI: add `kubeconform` (manifest schema) and `trivy config` (misconfig
      scan of `k8s/`) to `.github/workflows/base-checks.yml`.

## Milestone 7 — Detection

- [ ] Alerts (reuse the `minecraft-alerts.yaml` PrometheusRule pattern → the
      Discord Alertmanager route):
  - cloudflared: tunnel connections < 1 for 5m (`cloudflared_tunnel_ha_connections`,
    once the metrics are actually exposed in Milestone 0).
  - Traefik: 4xx/5xx rate spike; `internal-only` 403 rate > 0 from
    unexpected sources.
  - Loki rules: sshd `Failed`/`Invalid user` (node journal via Alloy, if it
    collects journald; add it if not), Minecraft `lost connection: You are not
    white-listed`, Vaultwarden failed logins.
- [ ] Cloudflare: enable email notifications for tunnel health and Access
      denials.

## Public service onboarding checklist (the website and anything after)

Copy this into the PR for every new public service:

- [ ] SSR app (SvelteKit on Bun): see [Website: SvelteKit SSR on Bun](#website-sveltekit-ssr-on-bun)
      for app-level items (origin/CSRF config, client-IP header, SSRF, private env).
- [ ] Own namespace, PSA `restricted`, default-deny NetworkPolicy, ingress only
      from `cloudflared`, minimal egress.
- [ ] Non-root, read-only root FS, no SA token, resource limits, image pinned
      by digest.
- [ ] Tunnel ingress rule → its Service directly (`http://<svc>.<ns>.svc:<port>`),
      added above the 404 catch-all in `tofu/cloudflare.tf`. Proxied CNAME
      record in tofu.
- [ ] No Traefik IngressRoute for the public hostname. If you also want a LAN
      route, use a separate `*.home` name.
- [ ] Edge: WAF/rate-limit rule reviewed; cache rules; Access policy if it's
      not meant for everyone.
- [ ] Secrets via SOPS. App admin paths are not exposed on the public hostname
      (tunnel `path` rules, or an Access app on `/admin*`).
- [ ] Alert on its 5xx rate and availability.

## Website: SvelteKit SSR on Bun

Decision: self-host the site as an SSR app (user's choice, to learn how to run a
dynamic site). Unlike a static site, every request runs your server code, so
the app itself is attack surface, not just the network path to it.

- [ ] **Adapter.** `svelte-adapter-bun` (community) or `@sveltejs/adapter-node`
      run under `bun`. Both read the same env contract (`ORIGIN`,
      `PROTOCOL_HEADER`, `HOST_HEADER`, `ADDRESS_HEADER`, `BODY_SIZE_LIMIT`).
      Check the README of the adapter you choose to confirm this.
- [ ] **`ORIGIN=https://cglavin50.com`** (fixed, not derived from headers).
      SvelteKit's built-in CSRF check compares the form `Origin` header
      against this. If it is wrong, the check either breaks forms or gets
      turned off.
- [ ] **`ADDRESS_HEADER=CF-Connecting-IP`**, so `event.getClientAddress()`
      returns the real visitor instead of the cloudflared pod IP. This is
      safe only because ingress is restricted to cloudflared
      (NetworkPolicy); otherwise the header is spoofable.
- [ ] **SSRF.** Any server `load`/`+server.ts` that `fetch`es a
      user-influenced URL can be aimed at `vaultwarden.services.svc`,
      `10.0.0.1` (router), or `100.x` (tailnet). Defense: the egress
      NetworkPolicy (deny RFC1918/CGNAT/cluster CIDRs), plus an allowlist of
      hosts in code.
- [ ] **Secrets.** Only `$env/static/private` / `$env/dynamic/private` in
      server modules. Never expose a secret under `PUBLIC_*`. Don't ship
      server source maps. The app gets its **own** credentials (DB, APIs),
      never ones shared with other services.
- [ ] **Hardening in code.** Security headers/CSP in `hooks.server.ts`
      (`kit.csp` in `svelte.config.js`). Set `BODY_SIZE_LIMIT`. Rate-limit
      auth/form endpoints (Cloudflare rule first, in-app second). Generic
      error pages (`handleError` must not leak stack traces).
- [ ] **State.** If the site needs a DB, run it in `public-web` with its own
      PVC and creds. Don't reuse `loki-minio`, and don't point it at any
      existing service.
- [ ] **Container.** `oven/bun:<ver>-distroless` (or slim), pinned by digest.
      Non-root, read-only root FS (`/tmp` emptyDir), `bun install
      --frozen-lockfile` in CI, and `bun audit`/Renovate for dependency updates.

## Ordering and blast radius

| Milestone | Disruption | Why this position |
|-----------|-----------|-------------------|
| 0 | Minecraft restart; SSH config reload | Real exposure today, trivial changes |
| 1 | Internal hostname rename (bookmarks, Vaultwarden clients) | Must precede the website (apex collision) |
| 2 | Traefik restart; brief internal outage | Depends on 1's hostnames |
| 3 | **Flannel backend switch needs a full-cluster restart**; firewall mistakes can cut colmena access. Keep a console or the tailnet path open | Independent; can be done in parallel with 4 |
| 4 | NetworkPolicies can silently break app egress. Roll out one namespace at a time, Minecraft last | Must precede the website going live |
| 5 | DNSSEC DS at registrar; Access changes the player connection flow (tell players) | Website edge rules land with the site |
| 6, 7 | None | Ongoing |

**Gate for launching the website:** Milestones 0, 1, 2, 4 complete, plus the
Milestone 5 tunnel/edge items and the onboarding checklist.

## Open questions

1. **What does the Discord bot do with `TAILSCALE_KEY`?** If it invites or
   approves devices on your tailnet (e.g. for friends), Tailscale ACLs
   (Milestone 3) are a **High** priority, not Medium. Those devices currently
   get the full LAN and every node port. Scope the key to the minimum
   (an OAuth client with only `devices:core` or `auth_keys` scope, tagged keys
   only).
   **Deferred to the Discord-bot rewrite (2026-12):** the bot's key will move
   into tofu (scoped OAuth client / tagged key, delivered as a k8s secret)
   when the bot is rewritten. Until then, the M3 ACL is the control that keeps
   invited devices off the LAN.
2. Does any router port-forward or UPnP mapping exist today? (Milestone 0
   audit.)
3. ~~Static vs backend~~ Decided: SvelteKit SSR on Bun, self-hosted.
   Remaining unknown: does it need a database or call external APIs
   server-side? That sets `public-web`'s egress policy.
4. Do LAN players need direct (non-tunnel) Minecraft access? This decides
   `LoadBalancer` vs `ClusterIP` in Milestone 2.
