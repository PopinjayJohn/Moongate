# Spoolman integration — options + suggested approach

Branch: `spoolman`. Goal: view, select and edit filament spools in-app.

## 1. The one decision that matters: how the app reaches Spoolman

**Option A — talk to Spoolman directly (`http://pi:7912/api/v1/...`).**
LAN/VPN only. Over the cloud tunnel it is unreachable by design (the tunnel
carries only the printer page — see `webview_link_policy.dart` and the
"printer-link-printer-network-only" snackbar): cloud users would get a feature
that silently dies away from home, plus a second base URL, second
reachability story and second auth story to maintain.

**Option B — talk to Moonraker's `[spoolman]` endpoints (recommended).**
Moonraker already proxies Spoolman when `[spoolman] server:` is configured
(the standard setup for anyone running Spoolman — Mainsail/Fluidd users have
it):

* `GET /server/spoolman/spool_id` → the printer's active spool id
* `POST /server/spoolman/spool_id {"spool_id": N}` → select a spool
* `DELETE /server/spoolman/spool_id` → clear the active spool
* `GET|POST|PATCH /server/spoolman/proxy?path=…` → Spoolman REST passthrough
  (`path=spool` list, `path=spool/{id}` detail, `PATCH` for edits)

This rides the transport the app already owns (LAN-first, tunnel Bearer,
Direct-mode header-less — the same `_authedGet` pattern as every supplement),
so it works identically on cloud, Direct and VPN with zero new network paths.
No Pi-plugin change, no new permissions.

Spool-side shapes (to pin against a live instance in Phase 0): spool
`{id, filament: {name, vendor: {name}, material, colors…}, remaining_weight,
location, lot_nr, comment, archived, …}`; list supports filters
(`location=`, `filament_id=`, …).

**Graceful absence:** no `[spoolman]` (or old Moonraker) → the spool entry
point hides itself with a one-line setup hint, exactly like the plugin-update
badge pattern. Nothing else changes.

## 2. UI placement (suggestion)

A per-printer **spool sheet** (overlay, same pattern as the print-queue
overlay), opened from a spool button on the tile: active spool card on top,
searchable/filterable spool list, tap to select, pencil for edit. Keeps the
dashboard uncluttered and matches an existing navigation pattern. A dashboard
filament chip could come later; not proposed for v1.

## 3. Suggested phasing

* **Phase 0 — API verification (half a day).** Hit a real Moonraker+Spoolman
  pair and pin exact JSON for `spool_id` get/set and the `proxy` CRUD paths
  (list, filters, PATCH). No guessing in later phases. Needs one volunteer
  instance (yours, ideally).
* **Phase 1 — view + select.** Active spool on the sheet (filament, vendor,
  material, remaining weight, location), spool list with search + location /
  material filter, tap-to-select (POST `spool_id`), clear. Read-only otherwise.
* **Phase 2 — edit + create.** Edit `remaining_weight` (the weigh-in case),
  `location`, `lot_nr`, `comment`, `archived`; create-spool flow (filament
  picker + initial weight). Validated writes, error surfaced on the sheet.
* **Phase 3 — nice-to-haves (deferred).** QR scan-to-spool reusing the pairing
  scanner (Spoolman labels carry the spool id); filament reassignment;
  usage stats. Explicitly out of v1.

## 4. Notes

* Remaining weight auto-decrements during prints (Spoolman's sync); manual
  edits are corrections — the edit sheet should say so.
* One active spool per printer in the UI (matches Moonraker's model); MMU
  tool→spool mapping stays in Spoolman/Mainsail, out of scope.
* No new l10n keys until Phase 1 lands (reuse filament/vendor/material words
  where possible; new strings get the usual 9-locale treatment in the release
  PR, with `gen-l10n` available on a dev machine).
* Tests: pure-Dart parsing/sort/filter mirrors + a `MockClient` transport test
  in the established pattern; live-instance check is manual (Phase 0).
