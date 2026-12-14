# Layer display + upcoming-pause alerts — plan + implementation brief

Branch: `layer-notifications` (from `master@2c4f48c`, which includes Direct-mode polling).
User setup: Mainsail `client.cfg` macros (`SET_PAUSE_AT_LAYER` / `SET_PAUSE_NEXT_LAYER`
wrapping `SET_PRINT_STATS_INFO`), Android + always-on VPN, Direct mode.

## 1. Current state (verified)

* Layer data is plumbed but half-displayed: `print_stats.info.current_layer` /
  `total_layer` (slicer-set via `SET_PRINT_STATS_INFO`) is parsed into both
  `PrinterStatus.currentLayer/totalLayer` (`models/printer_config.dart`) and the
  notification `_Poll`, and shown only in the single-printer job card
  (`single_printer_view.dart`) and the widget layer line. The dashboard tile
  (`printer_tile.dart`) and the notification card have no layer output.
* No plugin change needed for layers: `moongate_standalone.py` forwards the whole
  Moonraker status result, so `print_stats.info` already reaches the app when the
  slicer reports it (Orca/Prusa-family with layer stats on; otherwise null).
* Pause target is readable with no plugin change: `client.cfg` stores the arm on the
  `SET_PRINT_STATS_INFO` macro itself —
  `pause_at_layer {enable, layer, call}`, `pause_next_layer {enable, call}` —
  and Klipper exposes macro variables via
  `printer/objects/query?gcode_macro%20SET_PRINT_STATS_INFO`, the same
  supplementary-query pattern the app uses for chamber/extruders (LAN header-less,
  tunnel Bearer). `CANCEL_PRINT` clears both arms, so no stale-arm handling needed.
  Absent macro (no `client.cfg`) → object/vars missing → show nothing.

## 2. Design

### A. Layer everywhere (small)

* Notification: new `NotifField.layer` in `models/notif_fields.dart` (toggleable +
  reorderable; `fromPrefs` already appends unknown fields forward-compatibly, so old
  saves gain it exactly once). `_fieldSegment` case renders `l.singleLayer(cur,total)`
  ("Layer 12 / 48", already localised in all 9 locales); example string for the
  settings preview. Show whenever non-null, even below 2% progress (factual, not
  estimated — unlike remaining/ETA).
* Dashboard tile: layer line next to progress while printing/paused (same
  `currentLayer != null && (totalLayer ?? 0) > 0` guard as the single view).
* Both ride the existing status models — no service-signature changes for A alone.

### B. Upcoming-pause awareness (medium)

* New supplementary query for `gcode_macro SET_PRINT_STATS_INFO` in
  `PrinterStatusService` (fold into the existing supplement round-trips) and in
  notification `_fetchStatus` (same header rule as the other supplements; works in
  Direct mode with `isLan:true`). Best-effort: any failure → no pause info.
* Parse `pause_next_layer` / `pause_at_layer` → new nullable fields on
  `PrinterStatus` and notification `_Poll` (e.g. `pauseAtLayer int?`,
  `pauseNextLayer bool`; armed = enable true AND (layer > 0 / present)).
* Surfaces (v1, silent — the actual pause already buzzes via the existing paused
  transition on Android / APNs push on iPhone):
  * tile + single-printer job card: "⏸ at layer X (N to go)" / "pauses next layer";
  * notification card segment when armed (part of the layer field or its own line);
  * widget row can reuse the same string later — optional.
* Non-goals for v1: no loud "pause armed" alert, no plugin watcher event for iOS
  push (follow-up: map the arm server-side), no file-parsing fallback for
  slicer-inserted M600/PAUSE (only the `client.cfg` mechanism).

## 3. Edge cases

* No `info` (slicer without layer stats) → layer hidden everywhere, pause match
  impossible → also hide armed-pause countdown, but an armed `pause_next_layer`
  still shows (it fires regardless of layer numbers).
* `pause_at_layer.layer <= current_layer` (armed late / already passed) → show
  "pauses at layer X" without a countdown rather than a negative number.
* Print ends/cancelled → arms vanish with the state; each poll re-derives, no
  in-memory baseline to go stale (unlike event alerts).
* Direct mode: identical query, empty token — covered by the same code path.

## 4. Steps

1. App impl: `notif_fields.dart` (+ settings preview), `_fieldSegment`, tile line,
   pause supplement + model fields + surfaces (§2A+B).
2. Unit tests (`mobile/test/`): `fromPrefs` forward-compat with the new field;
   armed/disarmed/absent-macro parsing; countdown math incl. passed-layer case;
   `_fieldSegment` null-safety when `info` absent.
3. Docs: `docs/features.md` (notifications bullet + Direct bullet), README compare
   row stays valid (no new mode); changelog entry per DEVELOPMENT.md when versioned.
4. Manual: print with layer stats → tile/card/widget agree; `SET_PAUSE_AT_LAYER
   LAYER=n` → armed line + countdown; actual pause → existing paused alert;
   `CANCEL_PRINT` → arm line clears; printer without `client.cfg` → nothing new.

## 6. Pause heads-up setting (follow-up request)

Notify N layers before the armed pause, so the user reaches the printer in time.

* Setting: int `notif_pause_heads_up` (0 = off, **default 0** like the other opt-in
  alerts; range 0..10), new `PauseHeadsUpNotifier` in `settings_provider.dart`,
  row on the Notification content screen, key added to the `SettingsBackup`
  allow-list (CI's `settings_backup_completeness_test` enforces this).
* Isolate reads it per tick like the other notif prefs. Per-printer window state
  (new map beside `_lastMilestone`): fire once on **entering** the window
  (`prevToGo > N && nowToGo <= N && nowToGo > 0`) on the loud Printer-alerts
  channel; first sighting baselines silently (restart rule, same as event alerts);
  clear on arm-gone / terminal state / actual pause. `toGo <= 0` never fires here.
* `pause_next_layer` arm: fires immediately when first seen armed (it *is* ≤1 away
  by definition) unless N == 0; still once per arm, still baselined on restart.
* Body reuses the armed-segment string (localised already); no new l10n keys.
* Tests: off-never-fires, window-entry edge, once-per-arm, restart baseline,
  disarm-then-rearm re-alerts, passed-layer silence.

## 7. Open questions

* Loud alert when the pause is N layers away (v1.1), or is the armed line enough?
* iOS push for "pause armed" via plugin watcher mapping (needs plugin + send-push
  event — deliberately deferred)?
