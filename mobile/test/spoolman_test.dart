import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:moongate/models/spool.dart';
import 'package:moongate/services/spoolman_service.dart';

// Spoolman Phase 1 contract (docs/design/spoolman-plan.md), pinned against
// the sibling lib port (models/spool.dart + services/spoolman_service.dart).
//
// Where the sibling exposes a static/testable unit (Spool.fromJson,
// parseSpoolIdResult, parseSpoolListBody, proxyPath) the tests below run
// against the REAL code, so implementation drift fails the test — the same
// pattern as layer_pause_test.dart running fromPrefs against the real
// NotifFieldsConfig. Transport/singleton-bound behavior (the _authedGet
// header rule, the LAN-then-tunnel ladder, the archived client-side filter
// inside listSpools) is pinned with pure-Dart mirrors + MockClient tests
// that cite the source lines they must stay in sync with.
//
// PROVISIONAL: every wire shape below is provisional pending Phase 0 live
// verification against a real Moonraker+Spoolman pair (plan Phase 0). If the
// live instance disagrees, the live JSON wins: touch only the fromJson
// factories in spool.dart plus parseSpoolIdResult / parseSpoolListBody /
// proxyPath in spoolman_service.dart (the isolation points named in that
// file's header), then update these tests to match.
//
// Mirrors (cite lines in spoolman_service.dart):
//   supplementHeaders — the header rule inlined at every call site
//     (119-122, 149-152, 192-195, 217-220, 275-278): LAN -> no Authorization
//     header, tunnel -> Bearer. Precedent: printer_status_service.dart:644
//     _authedGet; direct-mode contract in direct_notification_poll_test.dart.
//   resultMapFromResponse — the envelope guard shared by spoolSupported
//     (124-131) and getActiveSpoolId (154-160): non-200 -> null; body must be
//     a Map with a Map result; spoolSupported additionally requires the
//     `spool_id` KEY to be present (null value still means supported).
//   applyArchivedFilter — the client-side archived filter in listSpools
//     (204-206): includeArchived=false drops `archived == true` rows even
//     when the server ignores the filter params.

// ── Mirrors ────────────────────────────────────────────────────────────────

/// Mirror of the header rule inlined at every SpoolmanService call site:
/// LAN goes header-less (Moonraker trusts the subnet / rejects our EdDSA
/// token as a bad JWT), tunnel goes through the auth proxy with Bearer.
Map<String, String>? supplementHeaders(
        {required bool isLan, required String token}) =>
    isLan ? null : {'Authorization': 'Bearer $token'};

/// Mirror of the shared envelope guard (spoolSupported:124-131,
/// getActiveSpoolId:154-160). Null on any failure: non-200, unparsable
/// body, or a result that is not a Map. Never throws.
Map<String, dynamic>? resultMapFromResponse(int statusCode, String body) {
  try {
    if (statusCode != 200) return null;
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) return null;
    final result = decoded['result'];
    if (result is! Map<String, dynamic>) return null;
    return result;
  } catch (_) {
    return null;
  }
}

/// Mirror of the spoolSupported support signal (spoolman_service.dart:128-131):
/// the `spool_id` KEY is present, even when its value is null (supported but
/// no active spool). Anything else -> unsupported.
bool spoolSupportedFromResult(Map<String, dynamic>? result) =>
    result != null && result.containsKey('spool_id');

/// Mirror of the client-side archived filter in listSpools (204-206).
List<Spool> applyArchivedFilter(List<Spool> spools,
        {bool includeArchived = false}) =>
    includeArchived ? spools : spools.where((s) => !s.archived).toList();

void main() {
  group('Spool.fromJson (spool.dart:93-107; PROVISIONAL pending Phase 0)', () {
    test('full item parses every documented field', () {
      final s = Spool.fromJson({
        'id': 7,
        'filament': {
          'name': 'PLA Matte Black',
          'material': 'PLA',
          'vendor': {'name': 'Bambu'},
          'diameter': 1.75,
          'density': 1.24,
          'colors': ['#000000'],
        },
        'remaining_weight': 321.5,
        'used_weight': 178.5,
        'location': 'Drybox A',
        'lot_nr': 'LOT-42',
        'comment': 'weigh-in 2026-12-01',
        'archived': false,
      });
      expect(s.id, 7);
      expect(s.filament?.name, 'PLA Matte Black');
      expect(s.filament?.material, 'PLA');
      expect(s.filament?.vendor?.name, 'Bambu');
      expect(s.filament?.diameter, 1.75);
      expect(s.filament?.density, 1.24);
      expect(s.filament?.colors, ['#000000']);
      expect(s.remainingWeight, 321.5);
      expect(s.usedWeight, 178.5);
      expect(s.location, 'Drybox A');
      expect(s.lotNr, 'LOT-42');
      expect(s.comment, 'weigh-in 2026-12-01');
      expect(s.archived, isFalse);
    });

    test('missing optional fields fall back (location/lot/comment -> "")', () {
      // spool.dart:102-104 defaults location/lot_nr/comment to '' (NOT
      // null) so rows render without null checks; filament/material/vendor
      // degrade to null/'' (spool.dart:50-57, 97-99).
      final s = Spool.fromJson({
        'id': 8,
        'filament': {
          'name': 'PETG',
          'vendor': {'name': 'Prusa'},
        },
        'remaining_weight': 100,
      });
      expect(s.location, '');
      expect(s.lotNr, '');
      expect(s.comment, '');
      expect(s.archived, isFalse);
      expect(s.filament?.material, '');
      expect(s.usedWeight, isNull);
    });

    test('nested filament + vendor; absent nesting is null, never throws',
        () {
      final nested = Spool.fromJson({
        'id': 9,
        'filament': {
          'name': 'ASA',
          'material': 'ASA',
          'vendor': {'name': 'Extrudr'},
        },
      });
      expect(nested.filament?.vendor?.name, 'Extrudr');

      final bare = Spool.fromJson({'id': 10});
      expect(bare.filament, isNull);
      expect(bare.displayName, 'Spool #10');

      final vendorless = Spool.fromJson({
        'id': 11,
        'filament': {'name': 'TPU'},
      });
      expect(vendorless.filament?.name, 'TPU');
      expect(vendorless.filament?.vendor, isNull);
      expect(vendorless.vendorName, '');
    });

    test('archived flag round-trips true/false/absent', () {
      expect(Spool.fromJson({'id': 1, 'archived': true}).archived, isTrue);
      expect(Spool.fromJson({'id': 1, 'archived': false}).archived, isFalse);
      expect(Spool.fromJson({'id': 1}).archived, isFalse);
    });

    test('colors accept a list or a single string (spool.dart:118-124)', () {
      expect(
        Spool.fromJson({
          'id': 1,
          'filament': {
            'name': 'PLA',
            'colors': ['#ff0000', '#00ff00']
          },
        }).filament?.colors,
        ['#ff0000', '#00ff00'],
      );
      expect(
        Spool.fromJson({
          'id': 2,
          'filament': {'name': 'PLA', 'color': '#ff0000'},
        }).filament?.colors,
        ['#ff0000'],
      );
      expect(
        Spool.fromJson({
          'id': 3,
          'filament': {'name': 'PLA'},
        }).filament?.colors,
        isEmpty,
      );
    });

    test('displayName/vendorName degrade gracefully', () {
      expect(Spool.fromJson({'id': 4}).displayName, 'Spool #4');
      expect(
        Spool.fromJson({
          'id': 5,
          'filament': {'name': 'PETG'}
        }).displayName,
        'PETG',
      );
    });
  });

  group('active-spool mapping (spoolman_service.dart:292-301; PROVISIONAL)',
      () {
    test('{"result": {"spool_id": 5}} -> 5', () {
      expect(
        SpoolmanService.parseSpoolIdResult({
          'spool_id': 5,
        }),
        5,
      );
    });

    test('null spool_id -> null (no spool selected)', () {
      expect(SpoolmanService.parseSpoolIdResult({'spool_id': null}), isNull);
    });

    test('missing key -> null', () {
      expect(SpoolmanService.parseSpoolIdResult({}), isNull);
    });

    test('wrong value types -> null, never throws', () {
      expect(
          () => SpoolmanService.parseSpoolIdResult({'spool_id': 'five'}),
          returnsNormally);
      expect(SpoolmanService.parseSpoolIdResult({'spool_id': 'five'}), isNull);
      expect(
          SpoolmanService.parseSpoolIdResult({'spool_id': [5]}), isNull);
    });

    test('support signal is key presence, not value (mirror of 128-131)', () {
      // Supported but no active spool: key present, value null.
      expect(spoolSupportedFromResult({'spool_id': null}), isTrue);
      expect(spoolSupportedFromResult({'spool_id': 5}), isTrue);
      // No [spoolman] (or old Moonraker): key absent -> entry point hides.
      expect(spoolSupportedFromResult({}), isFalse);
      expect(spoolSupportedFromResult(null), isFalse);
    });

    test('envelope guard: non-200 / non-Map / non-Map-result -> null', () {
      expect(resultMapFromResponse(404, '{"result": {"spool_id": 5}}'), isNull);
      expect(resultMapFromResponse(500, 'err'), isNull);
      expect(resultMapFromResponse(200, '[{"spool_id": 5}]'), isNull);
      expect(resultMapFromResponse(200, '{"result": [1]}'), isNull);
      expect(resultMapFromResponse(200, 'not json'), isNull);
      expect(
        () => resultMapFromResponse(200, 'not json'),
        returnsNormally,
      );
    });

    test('active spool GET via MockClient parses through the envelope',
        () async {
      final client = MockClient((http.Request req) async {
        expect(req.url.path, '/server/spoolman/spool_id');
        return http.Response('{"result": {"spool_id": 5}}', 200);
      });
      final resp = await client.get(
        Uri.parse('http://192.168.1.50:7125/server/spoolman/spool_id'),
        headers: supplementHeaders(isLan: true, token: ''),
      );
      final result = resultMapFromResponse(resp.statusCode, resp.body);
      expect(spoolSupportedFromResult(result), isTrue);
      expect(SpoolmanService.parseSpoolIdResult(result!), 5);
    });
  });

  group('header rule: LAN header-less, tunnel Bearer (plan section 1)', () {
    test('LAN supplement GET sends no Authorization header', () async {
      Map<String, String>? seenHeaders;
      final client = MockClient((http.Request req) async {
        seenHeaders = req.headers;
        return http.Response('{"result": {"spool_id": null}}', 200);
      });
      // Mirror of the planned call-site headers with isLan: true
      // (spoolman_service.dart:121-122, 151-152, 194-195, 219-220, 277-278).
      await client.get(
        Uri.parse('http://192.168.1.50:7125/server/spoolman/spool_id'),
        headers: supplementHeaders(isLan: true, token: ''),
      );
      expect(seenHeaders?['authorization'], isNull);
      expect(seenHeaders?['Authorization'], isNull);
    });

    test('tunnel supplement GET sends Bearer (MockClient, capture headers)',
        () async {
      Map<String, String>? seenHeaders;
      Uri? seenUrl;
      final client = MockClient((http.Request req) async {
        seenHeaders = req.headers;
        seenUrl = req.url;
        return http.Response('{"result": []}', 200);
      });
      await client.get(
        Uri.parse(
            'https://abc.tunnel.example${SpoolmanService.proxyPath('spool')}'),
        headers: supplementHeaders(isLan: false, token: 'tok123'),
      );
      expect(seenHeaders?['authorization'], 'Bearer tok123');
      expect(seenUrl?.path, '/server/spoolman/proxy');
    });

    test('POST select keeps the same rule, plus a JSON body', () async {
      // setActiveSpool (spoolman_service.dart:251-254): Content-Type always,
      // Bearer only off-LAN.
      Map<String, String>? seenHeaders;
      String? seenBody;
      final client = MockClient((http.Request req) async {
        seenHeaders = req.headers;
        seenBody = req.body;
        return http.Response('{}', 200);
      });
      final headers = <String, String>{'Content-Type': 'application/json'};
      headers.addAll(supplementHeaders(isLan: false, token: 'tok123') ?? {});
      await client.post(
        Uri.parse('http://192.168.1.50:7125/server/spoolman/spool_id'),
        headers: headers,
        body: jsonEncode({'spool_id': 5}),
      );
      expect(seenHeaders?['authorization'], 'Bearer tok123');
      expect(seenHeaders?['content-type'], contains('application/json'));
      expect(jsonDecode(seenBody!), {'spool_id': 5});
    });
  });

  group('proxy list shape tolerance (spoolman_service.dart:303-328)', () {
    Map<String, Object?> item(int id, {bool archived = false}) => {
          'id': id,
          'filament': {
            'name': 'PLA $id',
            'vendor': {'name': 'Vendor'}
          },
          'archived': archived,
        };

    test('{"result": [...]} parses', () {
      final spools = SpoolmanService.parseSpoolListBody(
          jsonEncode({'result': [item(1), item(2)]}));
      expect(spools?.map((s) => s.id), [1, 2]);
    });

    test('bare [...] parses', () {
      final spools =
          SpoolmanService.parseSpoolListBody(jsonEncode([item(3), item(4)]));
      expect(spools?.map((s) => s.id), [3, 4]);
    });

    test('wrong shapes parse as null, never throw', () {
      for (final body in ['boom', '{"result": "nope"}', '{}', '[1, "x"]']) {
        expect(() => SpoolmanService.parseSpoolListBody(body), returnsNormally,
            reason: body);
      }
      expect(SpoolmanService.parseSpoolListBody('boom'), isNull);
      expect(SpoolmanService.parseSpoolListBody('{"result": "nope"}'), isNull);
      expect(SpoolmanService.parseSpoolListBody('{}'), isNull);
    });

    test('non-object items skipped; id-less items dropped (id -1 gate)', () {
      // parseSpoolListBody:320-324 — whereType<Map> + id >= 0, mirroring the
      // getSpool id gate (spoolman_service.dart:233-234).
      final spools = SpoolmanService.parseSpoolListBody(
          jsonEncode([item(1), 'nope', 42, {'filament': {}}]));
      expect(spools?.map((s) => s.id), [1]);
    });

    test('proxy list GET via MockClient tolerates both envelopes', () async {
      for (final body in [
        '{"result": [{"id": 1, "filament": {"name": "PLA"}}]}',
        '[{"id": 1, "filament": {"name": "PLA"}}]',
      ]) {
        final client = MockClient((http.Request req) async {
          expect(req.url.queryParameters['path'], 'spool');
          return http.Response(body, 200);
        });
        final resp = await client.get(
          Uri.parse(
              'http://192.168.1.50:7125${SpoolmanService.proxyPath('spool')}'),
          headers: supplementHeaders(isLan: true, token: ''),
        );
        expect(SpoolmanService.parseSpoolListBody(resp.body)?.map((s) => s.id),
            [1],
            reason: body);
      }
    });
  });

  group('filter/query building (spoolman_service.dart:93-104, 175-206)', () {
    test('path=spool passthrough on the proxy endpoint', () {
      final path = SpoolmanService.proxyPath('spool');
      final uri = Uri.parse('http://192.168.1.50:7125$path');
      expect(uri.path, '/server/spoolman/proxy');
      expect(uri.queryParameters['path'], 'spool');
    });

    test('documented filters ride beside path=spool (assumption 5)', () {
      // Plan section 1: list supports filters (`location=`,
      // `filament_id=`, ...); listSpools (183-186) forwards them as extra
      // proxy query params. path=spool itself is untouched.
      final path = SpoolmanService.proxyPath(
          'spool', {'location': 'Drybox A', 'filament_id': '3'});
      final uri = Uri.parse('http://192.168.1.50:7125$path');
      expect(uri.queryParameters['path'], 'spool');
      expect(uri.queryParameters['location'], 'Drybox A');
      expect(uri.queryParameters['filament_id'], '3');
    });

    test('detail path encodes the id segment', () {
      final path = SpoolmanService.proxyPath('spool/7');
      final uri = Uri.parse('http://192.168.1.50:7125$path');
      expect(uri.queryParameters['path'], 'spool/7');
    });

    test('includeArchived=false drops archived rows; true keeps them', () {
      // Mirror of listSpools:204-206 over real Spool objects: archived is
      // ALWAYS filtered client-side unless includeArchived, so a server
      // that ignores the params still shows the right list.
      final spools = [
        Spool.fromJson({'id': 1, 'archived': false}),
        Spool.fromJson({'id': 2, 'archived': true}),
      ];
      expect(applyArchivedFilter(spools).map((s) => s.id), [1]);
      expect(
          applyArchivedFilter(spools, includeArchived: true).map((s) => s.id),
          [1, 2]);
      // And the flag never leaks into the request URI (183-186 only send
      // location/filament_id).
      expect(
          Uri.parse('http://h:7125${SpoolmanService.proxyPath('spool')}')
              .queryParameters
              .containsKey('includeArchived'),
          isFalse);
    });
  });
}
