import 'package:flutter_test/flutter_test.dart';
import 'package:moongate/models/notif_fields.dart';

// Layer + upcoming-pause contract (docs/design/layer-notifications-plan.md
// section 4 step 2), pinned BEFORE the lib port lands.
//
// The pause/arm helpers are private to the services (PrinterStatusService and
// the notification _Poll/_fieldSegment in print_notification_service.dart), so
// this file pins their OBSERVABLE contract with pure-Dart mirrors that cite
// the source lines they must stay in sync with. If the implementation drifts
// (macro var shape, countdown wording, guard shape), update both sides.
//
// The NotifField.layer enum value itself lands with the sibling lib port, so
// the layer-specific fromPrefs cases use a string mirror of the documented
// algorithm; the generic fromPrefs properties run against the real
// NotifFieldsConfig and compile before AND after the port.
//
// Mirrors:
//   NotifFieldsConfig.fromPrefs (models/notif_fields.dart:143-167):
//     order forward-compat (unknown fields appended in defaultOrder position,
//     exactly once); null enabledRaw = all on; present enabledRaw verbatim.
//   Planned NotifField.layer (plan section 2A): old saves gain it exactly
//     once in defaultOrder position; enabledRaw=null includes it; an explicit
//     enabled list is verbatim (not auto-added).
//   Pause supplement (plan section 2B): Moonraker
//     printer/objects/query?gcode_macro SET_PRINT_STATS_INFO, same header rule
//     as the other supplements (LAN header-less, tunnel Bearer), best-effort:
//     any failure -> no pause info. Macro vars: pause_at_layer {enable, layer,
//     call}, pause_next_layer {enable, call}; armed = enable true AND
//     (layer > 0 / present). CANCEL_PRINT clears both arms.
//   Countdown (plan section 3): layers-to-go = target - current; target <=
//     current shows the target with NO countdown (never negative); an armed
//     pause_next_layer shows regardless of layer numbers.
//   Layer guard (single_printer_view.dart:715,
//     print_notification_service.dart:656-660): show iff
//     currentLayer != null && (totalLayer ?? 0) > 0.
//   Fresh-per-poll (plan section 3): each poll re-derives from fresh data, no
//     in-memory baseline to go stale.
//   Pause heads-up (plan section 6): int notif_pause_heads_up (0 = off,
//     default 0, clamp 0..10); per-printer window map beside _lastMilestone;
//     fire once on entering (prevToGo > N && nowToGo <= N && nowToGo > 0);
//     first sighting baselines silently; clear on arm-gone / terminal /
//     pause; toGo <= 0 never fires here; pause_next_layer fires on a newly
//     seen arm unless N == 0.

// ── fromPrefs string mirror (notif_fields.dart:143-167 + planned layer) ─────
//
// Same algorithm as NotifFieldsConfig.fromPrefs, over raw names, so the
// pre-layer save contract can be pinned before NotifField.layer exists.
const List<String> _mirrorDefaultOrder = [
  'progress',
  'remaining',
  'eta',
  'hotend',
  'bed',
  // Planned position for the new field: appended at the end of defaultOrder,
  // so pre-layer saves gain it last. If the port places it elsewhere, update
  // both sides together.
  'layer',
];

List<String> mirrorOrder(String? orderRaw) {
  final order = <String>[];
  if (orderRaw != null) {
    for (final n in orderRaw.split(',')) {
      final name = n.trim();
      if (_mirrorDefaultOrder.contains(name) && !order.contains(name)) {
        order.add(name);
      }
    }
  }
  for (final f in _mirrorDefaultOrder) {
    if (!order.contains(f)) order.add(f);
  }
  return order;
}

Set<String> mirrorEnabled(List<String> order, String? enabledRaw) {
  if (enabledRaw == null) return order.toSet();
  final e = <String>{};
  for (final n in enabledRaw.split(',')) {
    final name = n.trim();
    if (_mirrorDefaultOrder.contains(name)) e.add(name);
  }
  return e;
}

// ── Pause-arm parsing mirrors (plan section 2B) ─────────────────────────────
//
// Moonraker decodes to body['result']['status']['gcode_macro
// SET_PRINT_STATS_INFO'] = {pause_at_layer: {enable, layer, ...},
// pause_next_layer: {enable, ...}}. Every step is best-effort: anything
// missing or wrongly typed yields no pause info, never a throw.

/// Best-effort pull of the macro vars object out of a decoded query body.
/// Null on any failure (failed query, missing object, wrong types).
Map<String, dynamic>? macroVarsFromQuery(Object? decodedBody) {
  try {
    final body = decodedBody as Map;
    final result = body['result'] as Map;
    final status = result['status'] as Map;
    final vars =
        status['gcode_macro SET_PRINT_STATS_INFO'];
    if (vars is Map) return Map<String, dynamic>.from(vars);
    return null;
  } catch (_) {
    return null;
  }
}

/// Armed pause-at-layer target, or null when disarmed/absent/broken.
/// Armed = enable == true AND (layer as num) > 0. Never throws.
int? parseArmedPauseAtLayer(Object? macroVars) {
  try {
    if (macroVars is! Map) return null;
    final raw = macroVars['pause_at_layer'];
    if (raw is! Map) return null;
    if (raw['enable'] != true) return null;
    final n = ((raw)['layer'] as num?)?.toInt();
    if (n == null || n <= 0) return null;
    return n;
  } catch (_) {
    return null;
  }
}

/// Armed pause-next-layer flag. Armed = enable == true. Never throws.
bool parseArmedPauseNextLayer(Object? macroVars) {
  try {
    if (macroVars is! Map) return false;
    final raw = macroVars['pause_next_layer'];
    if (raw is! Map) return false;
    return raw['enable'] == true;
  } catch (_) {
    return false;
  }
}

// ── Countdown + visibility mirrors (plan sections 2B + 3) ────────────────────

/// Layers remaining until the armed target. Pure subtraction; callers must
/// suppress the countdown when target <= current (see below).
int layersToGo({required int target, required int current}) =>
    target - current;

/// Notification/tile line for an armed pause-at-layer: "at layer X (N to go)"
/// while the target is ahead, bare "at layer X" once reached/passed - never
/// a negative countdown.
String pauseAtLayerLine({required int target, required int? current}) {
  if (current == null) return 'at layer $target';
  final toGo = layersToGo(target: target, current: current);
  if (toGo <= 0) return 'at layer $target';
  return 'at layer $target ($toGo to go)';
}

/// Line for an armed pause-next-layer. Shows regardless of layer numbers.
String? pauseNextLayerLine({required bool armed}) =>
    armed ? 'pauses next layer' : null;

/// Layer segment guard mirror (single_printer_view.dart:715,
/// print_notification_service.dart:656-660).
bool showLayer(int? current, int? total) =>
    current != null && (total ?? 0) > 0;

// ── Pause heads-up mirrors (plan section 6) ─────────────────────────────────
//
// Planned setting: int `notif_pause_heads_up` (0 = off, default 0 like the
// other opt-in alerts, clamp 0..10), PauseHeadsUpNotifier in
// settings_provider.dart, row on the Notification content screen, integer
// entry in the SettingsBackup allow-list (settings_backup.dart _keys; CI's
// settings_backup_completeness_test enforces it). The isolate re-reads it per
// tick like the other notif prefs; per-printer window state lives in a new
// map beside _lastMilestone in print_notification_service.dart and fires on
// the loud Printer-alerts channel. The body reuses the armed-segment string,
// so no new l10n keys.

/// Planned pref key (no lib const yet - the port adds kNotifPauseHeadsUpKey
/// alongside the other kNotif*Key consts in models/notif_fields.dart).
const String kMirrorPauseHeadsUpKey = 'notif_pause_heads_up';

/// Planned load + clamp: unset (null) -> default 0 = off; clamp into 0..10.
/// Mirrors the PauseHeadsUpNotifier load/set contract (build() => 0).
int clampPauseHeadsUp(int? raw) {
  if (raw == null) return 0;
  if (raw < 0) return 0;
  if (raw > 10) return 10;
  return raw;
}

/// Planned backup allow-list kinds for the notif keys (settings_backup.dart
/// _keys mirror): the port must add `notif_pause_heads_up` as an integer, or
/// CI's settings_backup_completeness_test fails. String mirror until then.
const Map<String, String> kMirrorNotifBackupKinds = {
  'notif_online_only': 'boolean',
  'notif_active_only': 'boolean',
  'notif_finished_alert': 'boolean',
  'notif_milestones': 'string',
  'notif_pause_heads_up': 'integer',
};

/// Planned window-entry predicate (plan section 6): fire once on ENTERING the
/// window - the previous tick was outside it, this tick is inside it, and the
/// pause hasn't happened yet. N == 0 (off) is unsatisfiable by construction;
/// a null prev (no baseline yet) never fires - the tracker below records it
/// silently instead.
bool entersHeadsUpWindow({
  required int? prevToGo,
  required int nowToGo,
  required int n,
}) {
  if (n <= 0) return false;
  if (prevToGo == null) return false;
  return prevToGo > n && nowToGo <= n && nowToGo > 0;
}

/// Stateful mirror of the planned per-printer heads-up window map beside
/// _lastMilestone (print_notification_service.dart).
///
/// pause_at_layer ticks record the latest layers-to-go and report whether the
/// loud heads-up should fire: exactly the observed outside -> inside edge.
/// First sighting records silently (restart baseline - same rule as the event
/// alerts' _lastLiveState, print_notification_service.dart:311-316). Ticks
/// with no usable position (unknown current layer) leave state untouched -
/// like synthetic/offline ticks for _lastLiveState - so a later entry edge
/// still fires. toGo <= 0 never fires here (the actual pause already alerts
/// via the existing paused paths). N == 0 clears the printer's window state
/// (milestone precedent: _maybeFireMilestone drops _lastMilestone while off)
/// and stays silent, so re-enabling re-baselines instead of firing stale.
/// pause_next_layer ticks fire on a newly seen arm (disarmed -> armed
/// transition this session) when N >= 1 - a next-layer pause is <= 1 away by
/// definition, so it is inside every enabled window. The very first
/// observation after a (re)start only baselines (consumes the arm silently);
/// each arm fires at most once.
class HeadsUpTracker {
  final Map<String, int> _prevToGo = {};
  final Map<String, bool> _nextConsumed = {};

  /// One tick for an armed pause_at_layer. [nowToGo] is target - current
  /// (see layersToGo above), or null when the current layer is unknown.
  /// Returns true iff the loud heads-up should fire this tick.
  bool tickAtLayer({
    required String printer,
    required int n,
    required int? nowToGo,
  }) {
    if (n <= 0) {
      _prevToGo.remove(printer);
      return false;
    }
    if (nowToGo == null) return false;
    final prev = _prevToGo[printer];
    _prevToGo[printer] = nowToGo;
    return entersHeadsUpWindow(prevToGo: prev, nowToGo: nowToGo, n: n);
  }

  /// One tick for the pause_next_layer arm. Returns true iff the loud
  /// heads-up should fire this tick.
  bool tickNextLayer({
    required String printer,
    required int n,
    required bool armed,
  }) {
    if (n <= 0) return false;
    if (!armed) {
      // Arm gone: baseline disarmed and unconsumed, so a later arm is a new
      // transition and fires. Silent.
      _nextConsumed[printer] = false;
      return false;
    }
    final consumed = _nextConsumed[printer];
    if (consumed == null) {
      // First observation this session: baseline (restart rule) - consume
      // the arm silently so an arm that predates the restart never replays.
      _nextConsumed[printer] = true;
      return false;
    }
    if (consumed) return false;
    _nextConsumed[printer] = true;
    return true;
  }

  /// Arm gone / terminal state / actual pause: drop the printer's window
  /// state (plan section 6), so a fresh arm re-baselines and can fire again.
  /// Never throws. Note the asymmetry, which the re-arm tests pin: the
  /// layers-to-go baseline is removed (no prev), while the next-layer arm
  /// resets to the disarmed baseline (not "never seen") - the arm's end was
  /// observed, so the next armed sighting is a genuinely new transition and
  /// must fire; removing the key instead would swallow it as a restart.
  void clearHeadsUp(String printer) {
    _prevToGo.remove(printer);
    _nextConsumed[printer] = false;
  }
}

void main() {
  group('fromPrefs forward-compat (real NotifFieldsConfig)', () {
    test('null prefs give defaults: full order, all enabled', () {
      final cfg = NotifFieldsConfig.fromPrefs(null, null);
      expect(cfg.order, NotifFieldsConfig.defaultOrder);
      expect(cfg.enabled, NotifFieldsConfig.defaultOrder.toSet());
    });

    test('order keeps saved sequence, ignores unknowns, dedupes', () {
      final cfg = NotifFieldsConfig.fromPrefs(
          'bed,progress,bogus,bed,progress', 'progress');
      expect(
        cfg.order.map((f) => f.name).toList(),
        // Unknowns dropped, dupes collapsed, then every field missing from
        // the saved order appended in defaultOrder position (layer included).
        ['bed', 'progress', 'remaining', 'eta', 'hotend', 'layer'],
      );
    });

    test('null enabledRaw means never customised: all on', () {
      final cfg = NotifFieldsConfig.fromPrefs('progress,bed', null);
      expect(cfg.enabled, cfg.order.toSet());
    });

    test('explicit enabled list is verbatim (even empty)', () {
      expect(
        NotifFieldsConfig.fromPrefs(null, '').enabled,
        isEmpty,
        reason: 'present-but-empty means the user turned all off',
      );
      expect(
        NotifFieldsConfig.fromPrefs(null, 'progress,bed').enabled,
        {NotifField.progress, NotifField.bed},
      );
      expect(
        NotifFieldsConfig.fromPrefs(null, 'progress,bogus').enabled,
        {NotifField.progress},
      );
    });
  });

  group('layer forward-compat mirror (plan section 2A)', () {
    test('pre-layer order string gains layer exactly once, at the end', () {
      final order =
          mirrorOrder('progress,remaining,eta,hotend,bed');
      expect(order.where((f) => f == 'layer'), hasLength(1));
      expect(order.last, 'layer');
      expect(
        order,
        ['progress', 'remaining', 'eta', 'hotend', 'bed', 'layer'],
      );
    });

    test('reordered pre-layer save keeps its order, layer still appended', () {
      final order = mirrorOrder('bed,progress');
      expect(order.sublist(0, 2), ['bed', 'progress']);
      expect(order.where((f) => f == 'layer'), hasLength(1));
      expect(order.last, 'layer');
    });

    test('save that already has layer keeps it once, in place', () {
      final order = mirrorOrder('progress,layer,bed');
      expect(order.where((f) => f == 'layer'), hasLength(1));
      expect(order.indexOf('layer'), 1);
    });

    test('enabledRaw=null includes layer; explicit list is verbatim', () {
      final order =
          mirrorOrder('progress,remaining,eta,hotend,bed');
      expect(mirrorEnabled(order, null), contains('layer'));
      expect(
        mirrorEnabled(order, 'progress,bed'),
        {'progress', 'bed'},
        reason: 'explicit list must NOT auto-add layer',
      );
      expect(mirrorEnabled(order, ''), isEmpty);
    });
  });

  group('pause-arm parsing (plan section 2B)', () {
    test('enabled + layer=42 is armed at 42', () {
      expect(
        parseArmedPauseAtLayer({
          'pause_at_layer': {'enable': true, 'layer': 42},
        }),
        42,
      );
    });

    test('enable=false is disarmed', () {
      expect(
        parseArmedPauseAtLayer({
          'pause_at_layer': {'enable': false, 'layer': 42},
        }),
        isNull,
      );
      expect(parseArmedPauseNextLayer({
        'pause_next_layer': {'enable': false},
      }), isFalse);
    });

    test('layer=0 / unset / non-numeric is disarmed', () {
      expect(parseArmedPauseAtLayer({
        'pause_at_layer': {'enable': true, 'layer': 0},
      }), isNull);
      expect(parseArmedPauseAtLayer({
        'pause_at_layer': {'enable': true},
      }), isNull);
      expect(parseArmedPauseAtLayer({
        'pause_at_layer': {'enable': true, 'layer': '42'},
      }), isNull);
      expect(parseArmedPauseAtLayer({
        'pause_at_layer': {'enable': true, 'layer': -3},
      }), isNull);
    });

    test('pause_next_layer enable=true is armed', () {
      expect(parseArmedPauseNextLayer({
        'pause_next_layer': {'enable': true},
      }), isTrue);
    });

    test('missing macro object / vars / failed query: nulls, never throws',
        () {
      expect(
          () => parseArmedPauseAtLayer(null), returnsNormally);
      expect(parseArmedPauseAtLayer(null), isNull);
      expect(parseArmedPauseAtLayer({}), isNull);
      expect(parseArmedPauseAtLayer('nope'), isNull);
      expect(parseArmedPauseNextLayer(null), isFalse);
      expect(parseArmedPauseNextLayer({}), isFalse);

      // Missing gcode_macro object in the query body.
      expect(
        macroVarsFromQuery({
          'result': {'status': {}}
        }),
        isNull,
      );
      // Failed query shapes.
      expect(macroVarsFromQuery(null), isNull);
      expect(macroVarsFromQuery({}), isNull);
      expect(macroVarsFromQuery('boom'), isNull);
      expect(
        () => macroVarsFromQuery(null),
        returnsNormally,
      );

      // End to end: absent macro -> no pause info.
      final vars = macroVarsFromQuery({
        'result': {'status': {}}
      });
      expect(parseArmedPauseAtLayer(vars), isNull);
      expect(parseArmedPauseNextLayer(vars), isFalse);
    });

    test('end to end: armed macro object parses through the query shape', () {
      final vars = macroVarsFromQuery({
        'result': {
          'status': {
            'gcode_macro SET_PRINT_STATS_INFO': {
              'pause_at_layer': {'enable': true, 'layer': 42},
              'pause_next_layer': {'enable': false},
            },
          },
        },
      });
      expect(parseArmedPauseAtLayer(vars), 42);
      expect(parseArmedPauseNextLayer(vars), isFalse);
    });
  });

  group('countdown math (plan section 3)', () {
    test('layers-to-go is target minus current', () {
      expect(layersToGo(target: 42, current: 12), 30);
      expect(
        pauseAtLayerLine(target: 42, current: 12),
        contains('(30 to go)'),
      );
    });

    test('target <= current shows target with NO countdown, never negative',
        () {
      for (final current in [42, 43, 100]) {
        final line = pauseAtLayerLine(target: 42, current: current);
        expect(line, contains('42'));
        expect(line, isNot(contains('to go')));
        expect(line, isNot(contains('-')));
      }
      // One layer away still counts down.
      expect(pauseAtLayerLine(target: 42, current: 41),
          contains('(1 to go)'));
    });

    test('pause_next_layer armed shows regardless of layer numbers', () {
      expect(pauseNextLayerLine(armed: true), isNotNull);
      expect(pauseNextLayerLine(armed: false), isNull);
      // Armed next-layer has no layer-number precondition: it fires even
      // with no info at all (plan section 3: slicer without layer stats).
      expect(showLayer(null, null), isFalse);
      expect(pauseNextLayerLine(armed: true), isNotNull);
    });
  });

  group('layer segment null-safety (plan section 4 step 2)', () {
    test('null current OR null/zero total hides the segment', () {
      expect(showLayer(null, 48), isFalse);
      expect(showLayer(12, null), isFalse);
      expect(showLayer(12, 0), isFalse);
      expect(showLayer(null, null), isFalse);
    });

    test('valid layer numbers show the segment', () {
      expect(showLayer(12, 48), isTrue);
    });
  });

  group('armed state re-derives per poll (no stale baseline)', () {
    test('CANCEL_PRINT (enable=false) clears the arm on the next poll', () {
      // Poll N: armed.
      var vars = {
        'pause_at_layer': {'enable': true, 'layer': 42},
        'pause_next_layer': {'enable': true},
      };
      expect(parseArmedPauseAtLayer(vars), 42);
      expect(parseArmedPauseNextLayer(vars), isTrue);

      // Poll N+1 after CANCEL_PRINT: fresh data, both arms gone. There is
      // no in-memory baseline - the arm is purely a function of the latest
      // query, so re-deriving must clear it.
      vars = {
        'pause_at_layer': {'enable': false, 'layer': 42},
        'pause_next_layer': {'enable': false},
      };
      expect(parseArmedPauseAtLayer(vars), isNull);
      expect(parseArmedPauseNextLayer(vars), isFalse);
    });
  });

  group('pause heads-up setting (plan section 6)', () {
    test('unset (null) defaults to 0 = off; range clamps to 0..10', () {
      expect(clampPauseHeadsUp(null), 0);
      expect(clampPauseHeadsUp(0), 0);
      expect(clampPauseHeadsUp(2), 2);
      expect(clampPauseHeadsUp(10), 10);
      expect(clampPauseHeadsUp(-3), 0,
          reason: 'below range clamps to off');
      expect(clampPauseHeadsUp(99), 10,
          reason: 'above range clamps to max');
    });

    test('N == 0 never fires, wherever the window is', () {
      final t = HeadsUpTracker();
      // Even the exact outside -> inside edge stays silent while off.
      expect(t.tickAtLayer(printer: 'p1', n: 0, nowToGo: 5), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 0, nowToGo: 2), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 0, nowToGo: 1), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 0, nowToGo: 0), isFalse);
      expect(
        entersHeadsUpWindow(prevToGo: 5, nowToGo: 2, n: 0),
        isFalse,
      );
      expect(t.tickNextLayer(printer: 'p1', n: 0, armed: true), isFalse);
    });

    test('backup allow-list must carry notif_pause_heads_up as an integer',
        () {
      // Mirrors SettingsBackup._keys (settings_backup.dart:36-69) until the
      // port adds the entry; CI's settings_backup_completeness_test enforces
      // that every pref key appears there.
      expect(kMirrorPauseHeadsUpKey, 'notif_pause_heads_up');
      expect(kMirrorNotifBackupKinds[kMirrorPauseHeadsUpKey], 'integer');
      // The neighbouring notif keys the port must keep alongside it.
      for (final k in [
        'notif_online_only',
        'notif_active_only',
        'notif_finished_alert',
        'notif_milestones',
      ]) {
        expect(kMirrorNotifBackupKinds, contains(k));
      }
    });
  });

  group('heads-up window entry (plan section 6)', () {
    test('outside -> inside edge fires exactly once (5 -> 2, N = 2)', () {
      expect(entersHeadsUpWindow(prevToGo: 5, nowToGo: 2, n: 2), isTrue);

      final t = HeadsUpTracker();
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 5), isFalse,
          reason: 'first sighting baselines silently');
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isTrue,
          reason: 'observed entry into the window fires');
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isFalse,
          reason: 'next tick, same state: no re-fire');
    });

    test('already inside never fires (prev = 2, now = 2; 2 -> 1)', () {
      expect(entersHeadsUpWindow(prevToGo: 2, nowToGo: 2, n: 2), isFalse);
      expect(entersHeadsUpWindow(prevToGo: 2, nowToGo: 1, n: 2), isFalse,
          reason: 'still falling, but the entry edge was never observed');

      final t = HeadsUpTracker();
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isFalse,
          reason: 'first sighting already inside: baseline, silent');
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 1), isFalse);
    });

    test('restart baseline: first sighting inside the window is silent', () {
      // A service started mid-print must not replay the window it woke up
      // in - same rule as the event alerts' _lastLiveState.
      final t = HeadsUpTracker();
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 1), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 1), isFalse,
          reason: 'no observed edge, no fire - ever, for this arm');
      expect(entersHeadsUpWindow(prevToGo: null, nowToGo: 1, n: 2), isFalse,
          reason: 'no baseline yet means no fire');
    });
  });

  group('heads-up boundaries (plan section 6)', () {
    test('reached / passed (toGo <= 0) never fires here', () {
      expect(entersHeadsUpWindow(prevToGo: 5, nowToGo: 0, n: 2), isFalse,
          reason: 'the actual pause owns toGo <= 0 via the paused paths');
      expect(entersHeadsUpWindow(prevToGo: 5, nowToGo: -1, n: 2), isFalse);

      final t = HeadsUpTracker();
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 5), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 0), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: -3), isFalse);
    });

    test('outside the window (toGo > N) is silent but tracked', () {
      expect(entersHeadsUpWindow(prevToGo: 9, nowToGo: 5, n: 2), isFalse);

      final t = HeadsUpTracker();
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 9), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 5), isFalse,
          reason: 'still outside - but recorded, so the entry later fires');
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isTrue);
    });

    test('unknown current layer is silent and leaves state untouched', () {
      final t = HeadsUpTracker();
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: null), isFalse);
      // A gap with no position must not reset the baseline: the entry edge
      // around it still fires (cf. _lastLiveState leaving synthetic ticks
      // untouched, print_notification_service.dart:311-316).
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 5), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: null), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isTrue);
    });
  });

  group('heads-up re-arm (plan section 6)', () {
    test('arm gone clears: no stale fire, fresh arm re-fires on entry', () {
      final t = HeadsUpTracker();
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 9), isFalse);

      // Arm gone (disarmed / terminal / CANCEL_PRINT): clear.
      t.clearHeadsUp('p1');

      // A fresh arm first seen INSIDE the window must not fire on the stale
      // outside baseline - without the clear, prev = 9 would false-fire.
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isFalse,
          reason: 'fresh arm re-baselines silently, like a restart');
      // ... but approaching the window from outside re-alerts.
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 6), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isTrue,
          reason: 'disarm-then-rearm re-alerts on the new entry edge');
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isFalse);
    });

    test('actual pause clears: next print, next arm alerts again', () {
      final t = HeadsUpTracker();
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 5), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isTrue);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 0), isFalse,
          reason: 'reached: silent here, the paused path alerts');

      // The pause itself clears the window state (terminal / paused clear).
      t.clearHeadsUp('p1');

      // Next print arms a new pause far ahead: baseline, then entry fires.
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 9), isFalse);
      expect(t.tickAtLayer(printer: 'p1', n: 2, nowToGo: 2), isTrue);
    });
  });

  group('pause_next_layer heads-up (plan section 6)', () {
    test('newly seen arm fires once when N >= 1', () {
      final t = HeadsUpTracker();
      // Baseline disarmed first (the normal flow: service starts idle).
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: false), isFalse);
      // The arming transition fires immediately: a next-layer pause is <= 1
      // away by definition, so it is inside every enabled window.
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: true), isTrue);
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: true), isFalse,
          reason: 'once per arm: still armed is silent');
    });

    test('restart-while-armed baselines; disarm then re-arm re-alerts', () {
      final t = HeadsUpTracker();
      // First observation ever is already armed (restart mid-arm): silent,
      // and the arm is consumed so it never replays.
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: true), isFalse,
          reason: 'restart baseline: record, never buzz');
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: true), isFalse);

      // Arm gone, then a new arm: a fresh transition, fires again.
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: false), isFalse);
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: true), isTrue);
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: true), isFalse);

      // Same via the pause/terminal clear: it resets to the disarmed
      // baseline (not "never seen"), so the next arm still fires.
      t.clearHeadsUp('p1');
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: true), isTrue);
      expect(t.tickNextLayer(printer: 'p1', n: 2, armed: true), isFalse);
    });

    test('N == 0 stays silent, armed or not', () {
      final t = HeadsUpTracker();
      expect(t.tickNextLayer(printer: 'p1', n: 0, armed: false), isFalse);
      expect(t.tickNextLayer(printer: 'p1', n: 0, armed: true), isFalse);
      expect(t.tickNextLayer(printer: 'p1', n: 0, armed: true), isFalse);
    });
  });
}
