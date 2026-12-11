# Direct-mode notifications — plan + implementation brief

Branch: `direct-notifications` (this worktree).
Scope: Android + automatic VPN to home (e.g. WireGuard always-on / Tailscale subnet router). iOS background is explicitly out of scope — OS has no foreground-service equivalent.

## 1. Goal

Give `lanOnly` printers the same on-device notifications cloud printers already have on Android, with **zero cloud calls**: roster, per-print cards, pause/fail/error + `MOONGATE_NOTIFY` event alerts, heat-soak, milestones, finished alert, widget snapshot — polled over LAN/VPN.

Non-goals:

* No iOS background support in this change (foreground-only later, if at all).
* No Pi/plugin change (keep `lan_only` at zero outbound calls).
* No new permissions, channels, or backend.

## 2. Current state

* Dashboard Direct poll already works: `mobile/lib/services/printer_status_service.dart:557 _doPollLanOnly()` — empty token, `isLan=true`, same parsing.
* Notification service skips Direct outright: `mobile/lib/services/print_notification_service.dart:794-798` — `if (p.lanOnly) return null`.
* All notification fetches already support `isLan=true` (no `Authorization` header): `_fetchStatus:899`, `_fetchProgress:1077`, `_fetchKlippyHealth:1099`, `_fetchOffsets:1135`, `_fetchThumb:1168`, `_discoverExtruders:1220`, `_fetchExtruders` — so the port is mostly delete-the-gate plus a LAN-only poll path.
* `_detectClearedDoneCards:1545` calls `PrintControlService(p).resetPrintState()`, which already honors live `lanOnly` — works unchanged for Direct.
* `MOONGATE_NOTIFY` / temp-watch dispatch still write `last_notify` in `lan_only` mode (`klipper-plugin/moongate_standalone.py:2991`), so seq-based custom alerts poll the same way.

## 3. Design

Per-tick branching in `_PrintTaskHandler`, mirroring the dashboard:

```
_tick():
  for p in printers:
    s = p.lanOnly ? await _pollLanOnly(p) : await _poll(p)
    // unchanged downstream: event/heat/card update only when s != null && s.live
```

* `_pollLanOnly(p)` (new, ~40 lines):
  1. `lanUrl = p.lanUrl`; null/empty → `null` (Offline).
  2. `GET {lanUrl}/server/moongate/status?mg_token=&chamber={sensor}` 6s timeout (reuse `_fetchStatus(p.id, lanUrl, '', true, chamberSensor: p.chamberSensor)`).
  3. On null: `HEAD lanUrl` 2–4s → any HTTP answer = host up → `_fetchKlippyHealth(lanUrl, '', isLan:true)`; shutdown/error → `_Poll(state:'shutdown', …)` (real alert); else synthetic `_Poll(state:'waiting', live:false)`; no answer → `null`.
  4. No Supabase, no `PrinterAccessCache`, no tunnel fallback, no `_localOnly` interaction.
* `_refreshLiveness:750` — skip `lan-` ids (no cloud row); `_isKnownOffline` already fails open on unknown ids, so Direct printers never gate.
* `_lanHeadReachable:781` / `_isReachable:879` — reuse as-is with the LAN-only candidate list (no tunnel entries).
* `refreshWidgetOnce:687` — same branch so the widget refresh glyph covers Direct printers while the service is off. `SupabaseService.initialize(allowSignIn:false)` stays best-effort.
* Mixed fleet: cloud + Direct in one tick, each on its own path; sort/filter/publish unchanged.

VPN note (user setup): phone holds a home route, so `lanUrl` (fixed `http://192.168.x:NN`) answers at home and away. Prefer subnet-router over Tailscale-IP addressing so stock `trusted_clients` already covers it (`docs/third-party-printers.md:216`); Tailscale-IP addressing needs `100.64.0.0/10` added or Moonraker 401s before Moongate runs.

## 4. Edge cases

* `trusted_clients` 401 → `_fetchStatus` returns null → currently reads Offline. Keep for v1; follow-up: surface “check trusted_clients” hint via `_lastEndpointReason`-style diag rather than silent Offline.
* Missing/changed IP → Offline; mDNS (`LanDiscoveryService`) does not cross VPN — Direct relies on the stored fixed address (DHCP reservation).
* VPN down → fast-fail timeouts (2s status / 2s HEAD), same as off-LAN cloud behavior.
* Plugin without `last_notify` key → `notifySeq=null` = untracked, no custom alerts (same as old cloud plugins).
* Standby-vs-terminal card lifecycle, heat-arm pruning, stale-card sweep: unchanged, keyed by printer id.

## 5. Implementation steps

1. `print_notification_service.dart`: add `_pollLanOnly`, branch in `_poll` (or at the `_tick` call site); guard `_refreshLiveness` for `lanOnly`.
2. `refreshWidgetOnce`: apply the same branch.
3. Unit tests (`mobile/test/`): `_pollLanOnly` URL/token shape (`mg_token=` empty, no `Authorization` header on supplements); shutdown-via-`/server/info` path; `waiting` placeholder `live:false` never drives cards/alerts; `lanOnly` ids skipped in liveness query.
4. Manual: real Pi `--lan-only`, Direct-added printer, VPN on/off, print start/pause/fail, `MOONGATE_NOTIFY`, heat-soak arm, kill/restart service (stale-card sweep), mixed cloud+Direct roster order, widget rows.
5. Docs (same PR): `README.md:171,211` compare table + `docs/features.md:21-22` + `docs/third-party-printers.md:228-231` — “no notifications” → “Android full via LAN/VPN polling; iPhone foreground-only / none in background”.

## 6. Verification for this usecase

* WireGuard always-on → start print at home, leave, finish alert arrives over VPN on cellular at 15–30s interval.
* Airplane/VPN-off → roster reads Offline, no crash loop; VPN back → recovers next tick.
* `MOONGATE_NOTIFY` from end-gcode arrives as Printer-alerts channel buzz.

## 7. Open questions

* 401-hint wording for `trusted_clients` (v1 silent vs v1.1 hint)?
* Poll interval default for VPN-metered: keep 30s or recommend 15s in docs?
