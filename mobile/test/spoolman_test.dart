import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:moongate/models/printer_config.dart';
import 'package:moongate/models/spool.dart';
import 'package:moongate/services/spoolman_service.dart';

// Spoolman Phase 1 contract (docs/design/spoolman-plan.md), pinned against
// the sibling lib port (models/spool.dart + services/spoolman_service.dart).
//
// Where the sibling exposes a static/testable unit (Spool.fromJson,
// parseSpoolIdResult, parseSpoolListBody/parseSpoolListResult,
// unwrapProxyEnvelope, proxyPath, proxyBody, buildSpoolListQuery) the tests
// below run against the REAL code, so implementation drift fails the test —
// the same pattern as layer_pause_test.dart running fromPrefs against the
// real NotifFieldsConfig. Transport/singleton-bound behavior (the header
// rule, the LAN-then-tunnel ladder, the archived client-side filter inside
// listSpools) is pinned with pure-Dart mirrors + MockClient tests that cite
// the source lines they must stay in sync with.
//
// LIVE-VERIFIED (Moonraker v0.11.0 + Spoolman 0.27.1): GET/POST spool_id,
// POST-only /server/spoolman/proxy with JSON
// {"request_method","path":"/v1/...","query"} returning the Moonraker
// envelope {"result": <spoolman JSON>} (list, filament_id=3 passthrough,
// single /v1/spool/8), and allow_archived=true for archived rows.
//
// PROVISIONAL (narrowed — everything else above is live-verified):
//   1. Clear path: POST spool_id {"spool_id": null} — code-read from
//      Moonraker get_int("spool_id", None) -> set_active_spool(None), NOT
//      live-tested to avoid touching user state.
//   2. Proxy write methods (request_method POST/PATCH/PUT + "body") —
//      OpenAPI-authoritative, NOT live-tested.
//   3. Phase 2 edit/create (spoolUpdateBody / spoolCreateBody /
//      validateSpoolField / parseFilamentListResult + updateSpool /
//      createSpool / listFilaments via proxyWrite): the groups below run
//      against the REAL statics — OpenAPI-authoritative, NOT live-tested
//      (same convention as the clear path).
//
// Mirrors (cite lines in spoolman_service.dart):
//   supplementHeaders — the header rule inlined at every call site
//     (spoolSupported/getActiveSpoolId GETs; proxyJson POST; set/clear POSTs):
//     LAN -> no Authorization header, tunnel -> Bearer (Moonraker auth is
//     transport-level, same as all supplements). Precedent:
//     printer_status_service.dart:644 _authedGet; direct-mode contract in
//     direct_notification_poll_test.dart.
//   resultMapFromResponse — the envelope guard shared by spoolSupported and
//     getActiveSpoolId: non-200 -> null; body must be a Map with a Map
//     result; spoolSupported additionally requires the `spool_id` KEY to be
//     present (null value still means supported).
//   applyArchivedFilter — the client-side archived filter in listSpools:
//     includeArchived=false drops `archived == true` rows even when the
//     server ignores the filter params.

// ── Mirrors ────────────────────────────────────────────────────────────────

/// Mirror of the header rule inlined at every SpoolmanService call site:
/// LAN goes header-less (Moonraker trusts the subnet / rejects our EdDSA
/// token as a bad JWT), tunnel goes through the auth proxy with Bearer —
/// including on tunnel POSTs (Moonraker auth is transport-level).
Map<String, String>? supplementHeaders(
        {required bool isLan, required String token}) =>
    isLan ? null : {'Authorization': 'Bearer $token'};

/// Mirror of the shared envelope guard (spoolSupported, getActiveSpoolId).
/// Null on any failure: non-200, unparsable body, or a result that is not a
/// Map. Never throws.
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

/// Mirror of the spoolSupported support signal: the `spool_id` KEY is
/// present, even when its value is null (supported but no active spool).
/// Anything else -> unsupported.
bool spoolSupportedFromResult(Map<String, dynamic>? result) =>
    result != null && result.containsKey('spool_id');

/// Mirror of the client-side archived filter in listSpools.
List<Spool> applyArchivedFilter(List<Spool> spools,
        {bool includeArchived = false}) =>
    includeArchived ? spools : spools.where((s) => !s.archived).toList();

// ── Phase 3 QR scan-id contract (real static) ─────────────────────────────
// The QR parse contract runs against the REAL static
// (models/spool.dart `parseScannedSpoolId`, landed by the sibling after this
// mirror was written). QR-CONTENT-FORMAT stays provisional: Spoolman label
// templates vary, so only the bare-id and ".../spool/<id>" URL forms are
// pinned.

// ── Phase 2 write-guard mirror ─────────────────────────────────────────────
//
// The Phase 2 groups below run against the REAL statics
// (SpoolmanService.spoolUpdateBody/spoolCreateBody/validateSpoolField/
// parseFilamentListResult, plus the real updateSpool empty-body guard).
// The only Phase 2 mirror left is the proxyJson status guard, which cannot
// run without a live transport (same reason resultMapFromResponse exists):
/// Mirror of the proxyJson status guard (spoolman_service.dart proxyJson):
/// non-200 -> null (the edit/create wrappers map null -> false); 200 ->
/// the unwrapped envelope. Never throws.
dynamic writeResultFromResponse(int statusCode, String body) {
  try {
    if (statusCode != 200) return null;
    return SpoolmanService.unwrapProxyEnvelope(body);
  } catch (_) {
    return null;
  }
}

void main() {
  group('Spool.fromJson (spool.dart; location/lot/comment fields kept)', () {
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
      // spool.dart defaults location/lot_nr/comment to '' (NOT null) so
      // rows render without null checks; filament/material/vendor degrade
      // to null/''.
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

    test('colors accept a list or a single string', () {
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

    test('colors accept v0.27 bare-hex color_hex', () {
      // Live Spoolman 0.27 sends `color_hex: "615E5E"` (no #); the swatch
      // parser strips # itself, so the raw string passes straight through.
      expect(
        Spool.fromJson({
          'id': 9,
          'filament': {'name': 'Grey', 'color_hex': '615E5E'},
        }).filament?.colors,
        ['615E5E'],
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

  group('active-spool mapping (live-verified GET spool_id envelope)', () {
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

    test('support signal is key presence, not value (mirror)', () {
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

  group('header rule: LAN header-less, tunnel Bearer (incl. POSTs)', () {
    test('LAN supplement GET sends no Authorization header', () async {
      Map<String, String>? seenHeaders;
      final client = MockClient((http.Request req) async {
        seenHeaders = req.headers;
        return http.Response('{"result": {"spool_id": null}}', 200);
      });
      // Mirror of the planned call-site headers with isLan: true.
      await client.get(
        Uri.parse('http://192.168.1.50:7125/server/spoolman/spool_id'),
        headers: supplementHeaders(isLan: true, token: ''),
      );
      expect(seenHeaders?['authorization'], isNull);
      expect(seenHeaders?['Authorization'], isNull);
    });

    test('tunnel proxy POST sends Bearer + JSON body (live-verified shape)',
        () async {
      // proxyJson: POST /server/spoolman/proxy with
      // {"request_method","path","query"?} + Content-Type: application/json
      // and Bearer off-LAN (Moonraker auth is transport-level).
      String? seenMethod;
      Map<String, String>? seenHeaders;
      Uri? seenUrl;
      Map<String, dynamic>? seenJson;
      final client = MockClient((http.Request req) async {
        seenMethod = req.method;
        seenHeaders = req.headers;
        seenUrl = req.url;
        seenJson = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response('{"result": []}', 200);
      });
      final body = SpoolmanService.proxyBody('GET',
          SpoolmanService.proxyPath('spool'),
          query: 'filament_id=3');
      final headers = <String, String>{'Content-Type': 'application/json'};
      headers.addAll(supplementHeaders(isLan: false, token: 'tok123') ?? {});
      await client.post(
        Uri.parse('https://abc.tunnel.example/server/spoolman/proxy'),
        headers: headers,
        body: jsonEncode(body),
      );
      expect(seenMethod, 'POST');
      expect(seenUrl?.path, '/server/spoolman/proxy');
      expect(seenHeaders?['authorization'], 'Bearer tok123');
      expect(seenHeaders?['content-type'], contains('application/json'));
      expect(seenJson?['request_method'], 'GET');
      expect(seenJson?['path'], '/v1/spool');
      expect(seenJson?['query'], 'filament_id=3');
      // Envelope unwrap: {"result": []} -> [].
      expect(SpoolmanService.unwrapProxyEnvelope('{"result": []}'), []);
    });

    test('POST select keeps the same rule, plus a JSON body', () async {
      // setActiveSpool: Content-Type always, Bearer only off-LAN.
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

    test('PROVISIONAL: clear is POST {"spool_id": null} (code-verified only)',
        () async {
      // clearActiveSpool — code-read from Moonraker get_int("spool_id",
      // None) -> set_active_spool(None); NOT live-tested to avoid touching
      // user state. Pins the agreed payload so a live re-verify only
      // touches the service + this test.
      String? seenMethod;
      String? seenBody;
      final client = MockClient((http.Request req) async {
        seenMethod = req.method;
        seenBody = req.body;
        return http.Response('{}', 200);
      });
      await client.post(
        Uri.parse('http://192.168.1.50:7125/server/spoolman/spool_id'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(SpoolmanService.clearPayload()),
      );
      expect(seenMethod, 'POST');
      expect(jsonDecode(seenBody!), {'spool_id': null});
    });
  });

  group('proxy POST contract (live-verified: POST-only proxy + unwrap)', () {
    Map<String, Object?> item(int id, {bool archived = false}) => {
          'id': id,
          'filament': {
            'name': 'PLA $id',
            'vendor': {'name': 'Vendor'}
          },
          'archived': archived,
        };

    test('proxyBody builds the live-verified JSON shape', () {
      expect(
        SpoolmanService.proxyBody('GET', '/v1/spool'),
        {'request_method': 'GET', 'path': '/v1/spool'},
      );
      expect(
        SpoolmanService.proxyBody('GET', '/v1/spool',
            query: 'filament_id=3'),
        {
          'request_method': 'GET',
          'path': '/v1/spool',
          'query': 'filament_id=3',
        },
      );
      expect(
        SpoolmanService.proxyBody('GET', '/v1/spool/8'),
        {'request_method': 'GET', 'path': '/v1/spool/8'},
      );
    });

    test('PROVISIONAL: proxyBody write shape carries body (OpenAPI-only)', () {
      // Write methods NOT live-tested; OpenAPI-authoritative per header.
      final body = SpoolmanService.proxyBody('PATCH', '/v1/spool/8',
          body: {'location': 'Drybox A'});
      expect(body['request_method'], 'PATCH');
      expect(body['path'], '/v1/spool/8');
      expect(body['body'], {'location': 'Drybox A'});
    });

    test('unwrapProxyEnvelope strips the Moonraker envelope once', () {
      expect(
        SpoolmanService.unwrapProxyEnvelope(
            jsonEncode({'result': [item(1), item(2)]})),
        [item(1), item(2)],
      );
      expect(
        SpoolmanService.unwrapProxyEnvelope(jsonEncode({'result': item(8)})),
        item(8),
      );
      expect(SpoolmanService.unwrapProxyEnvelope('{"result": null}'), isNull);
      // No envelope -> null (caller tries the next path), never throws.
      for (final body in ['boom', '{}', '[]', '{"result_missing": []}']) {
        expect(() => SpoolmanService.unwrapProxyEnvelope(body), returnsNormally,
            reason: body);
        expect(SpoolmanService.unwrapProxyEnvelope(body), isNull, reason: body);
      }
    });

    test('parseSpoolListResult parses the UNWRAPPED list', () {
      final spools = SpoolmanService.parseSpoolListResult([item(1), item(2)]);
      expect(spools?.map((s) => s.id), [1, 2]);
    });

    test('parseSpoolResult parses the UNWRAPPED single spool', () {
      final spool = SpoolmanService.parseSpoolResult(item(8));
      expect(spool?.id, 8);
      expect(SpoolmanService.parseSpoolResult([item(1)]), isNull);
      expect(SpoolmanService.parseSpoolResult(null), isNull);
    });

    test('{"result": [...]} parses (legacy string form)', () {
      final spools = SpoolmanService.parseSpoolListBody(
          jsonEncode({'result': [item(1), item(2)]}));
      expect(spools?.map((s) => s.id), [1, 2]);
    });

    test('bare [...] parses (legacy string form)', () {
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
      final spools = SpoolmanService.parseSpoolListBody(
          jsonEncode([item(1), 'nope', 42, {'filament': {}}]));
      expect(spools?.map((s) => s.id), [1]);
    });

    test('proxy list POST via MockClient: method + body + unwrap', () async {
      // Live-verified: list is POST proxy {"request_method":"GET",
      // "path":"/v1/spool"} -> {"result": [...]}; the helper returns the
      // UNWRAPPED list.
      String? seenMethod;
      Map<String, dynamic>? seenJson;
      final client = MockClient((http.Request req) async {
        seenMethod = req.method;
        seenJson = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
            jsonEncode({'result': [item(1)]}), 200);
      });
      final resp = await client.post(
        Uri.parse('http://192.168.1.50:7125/server/spoolman/proxy'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(SpoolmanService.proxyBody(
            'GET', SpoolmanService.proxyPath('spool'))),
      );
      expect(seenMethod, 'POST');
      expect(seenJson?['request_method'], 'GET');
      expect(seenJson?['path'], '/v1/spool');
      final unwrapped = SpoolmanService.unwrapProxyEnvelope(resp.body);
      expect(SpoolmanService.parseSpoolListResult(unwrapped)?.map((s) => s.id),
          [1]);
    });

    test('proxy single-spool POST via MockClient unwraps a bare object',
        () async {
      // Live-verified: GET /v1/spool/8 -> {"result": {...bare spool...}}.
      Map<String, dynamic>? seenJson;
      final client = MockClient((http.Request req) async {
        seenJson = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(jsonEncode({'result': item(8)}), 200);
      });
      final resp = await client.post(
        Uri.parse('http://192.168.1.50:7125/server/spoolman/proxy'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(SpoolmanService.proxyBody(
            'GET', SpoolmanService.proxyPath('spool/8'))),
      );
      expect(seenJson?['path'], '/v1/spool/8');
      expect(seenJson?['request_method'], 'GET');
      expect(SpoolmanService.parseSpoolResult(
          SpoolmanService.unwrapProxyEnvelope(resp.body))?.id, 8);
    });

    test('proxy filter passthrough: query rides verbatim in the POST body',
        () async {
      // Live-verified: filament_id=3 filter passes through verbatim.
      Map<String, dynamic>? seenJson;
      final client = MockClient((http.Request req) async {
        seenJson = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(jsonEncode({'result': [item(3)]}), 200);
      });
      final query = SpoolmanService.buildSpoolListQuery(filamentId: 3);
      final resp = await client.post(
        Uri.parse('http://192.168.1.50:7125/server/spoolman/proxy'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(SpoolmanService.proxyBody(
            'GET', SpoolmanService.proxyPath('spool'),
            query: query)),
      );
      expect(seenJson?['query'], 'filament_id=3');
      final spools = SpoolmanService.parseSpoolListResult(
          SpoolmanService.unwrapProxyEnvelope(resp.body));
      expect(spools?.map((s) => s.id), [3]);
    });
  });

  group('filter/query building (proxyPath /v1 body path + verbatim query)', () {
    test('proxyPath builds the JSON body path /v1/spool', () {
      expect(SpoolmanService.proxyPath('spool'), '/v1/spool');
    });

    test('detail path builds /v1/spool/{id}', () {
      expect(SpoolmanService.proxyPath('spool/7'), '/v1/spool/7');
    });

    test('documented filters build a verbatim query string', () {
      // listSpools forwards location/filament_id through the proxy `query`
      // string untouched (live-verified filament_id=3 passthrough).
      expect(
        SpoolmanService.buildSpoolListQuery(
            location: 'Drybox A', filamentId: 3),
        'location=Drybox%20A&filament_id=3',
      );
      expect(
        SpoolmanService.buildSpoolListQuery(filamentId: 3),
        'filament_id=3',
      );
      expect(SpoolmanService.buildSpoolListQuery(), isNull);
    });

    test('includeArchived=true sends allow_archived=true', () {
      // The list excludes archived server-side by default; the flag opts
      // back in (live-verified contract §4).
      expect(
        SpoolmanService.buildSpoolListQuery(includeArchived: true),
        'allow_archived=true',
      );
      expect(
        SpoolmanService.buildSpoolListQuery(filamentId: 3, includeArchived: true),
        'filament_id=3&allow_archived=true',
      );
    });

    test('includeArchived=false drops archived rows; true keeps them', () {
      // Mirror of the listSpools client-side backstop over real Spool
      // objects: archived is ALWAYS filtered client-side unless
      // includeArchived, so a server that ignores the params still shows
      // the right list.
      final spools = [
        Spool.fromJson({'id': 1, 'archived': false}),
        Spool.fromJson({'id': 2, 'archived': true}),
      ];
      expect(applyArchivedFilter(spools).map((s) => s.id), [1]);
      expect(
          applyArchivedFilter(spools, includeArchived: true).map((s) => s.id),
          [1, 2]);
      // And the flag never leaks as a bare param: it travels as
      // allow_archived inside the proxy query string.
      expect(SpoolmanService.buildSpoolListQuery(), isNull);
    });
  });

  group('PROVISIONAL: Phase 2 update/create bodies (real statics)', () {
    test('update body includes only non-null fields', () {
      expect(
        SpoolmanService.spoolUpdateBody(
            remainingWeight: 321.5, location: 'Drybox A'),
        {'remaining_weight': 321.5, 'location': 'Drybox A'},
      );
      expect(
        SpoolmanService.spoolUpdateBody(
            lotNr: 'LOT-42',
            comment: 'weigh-in',
            usedWeight: 10,
            filamentId: 3),
        {
          'lot_nr': 'LOT-42',
          'comment': 'weigh-in',
          'used_weight': 10,
          'filament_id': 3,
        },
      );
    });

    test('all-null update builds {} and the real service skips the call',
        () async {
      expect(SpoolmanService.spoolUpdateBody(), isEmpty);
      // Real updateSpool guard (spoolman_service.dart updateSpool): an empty
      // body returns false BEFORE any transport is touched — no HTTP, no
      // Supabase, so this runs with a dummy config and still pins it.
      final service = SpoolmanService(
          const PrinterConfig(id: 'test', name: 'test'));
      expect(await service.updateSpool(8), isFalse);
    });

    test('archived:false is explicit, never dropped as falsy', () {
      // The builder branches on != null, not on truthiness.
      expect(SpoolmanService.spoolUpdateBody(archived: false),
          {'archived': false});
      expect(
          SpoolmanService.spoolUpdateBody(archived: true), {'archived': true});
      expect(
          SpoolmanService.spoolUpdateBody().containsKey('archived'), isFalse);
    });

    test('create body always carries filament_id; optionals omitted', () {
      expect(SpoolmanService.spoolCreateBody(filamentId: 3),
          {'filament_id': 3});
      expect(
        SpoolmanService.spoolCreateBody(
          filamentId: 3,
          initialWeight: 1000,
          remainingWeight: 750,
          location: 'Drybox A',
          lotNr: 'LOT-1',
          comment: 'fresh',
        ),
        {
          'filament_id': 3,
          'initial_weight': 1000,
          'remaining_weight': 750,
          'location': 'Drybox A',
          'lot_nr': 'LOT-1',
          'comment': 'fresh',
        },
      );
    });
  });

  group('PROVISIONAL: Phase 2 validation (real validateSpoolField)', () {
    test('negative/NaN/infinite weight rejected (num and text forms)', () {
      for (final field in [
        'remaining_weight',
        'remainingWeight',
        'usedWeight',
        'initialWeight',
        'spoolWeight',
        'price',
      ]) {
        expect(SpoolmanService.validateSpoolField(field, -1), isNotNull,
            reason: field);
        expect(SpoolmanService.validateSpoolField(field, '-0.5'), isNotNull,
            reason: field);
        expect(SpoolmanService.validateSpoolField(field, double.nan),
            isNotNull,
            reason: field);
        expect(SpoolmanService.validateSpoolField(field, double.infinity),
            isNotNull,
            reason: field);
        expect(
            SpoolmanService.validateSpoolField(
                field, double.negativeInfinity),
            isNotNull,
            reason: field);
        expect(SpoolmanService.validateSpoolField(field, 'abc'), isNotNull,
            reason: field);
      }
      // NaN/±infinity also break jsonEncode, so they must die here.
    });

    test('string limits: 64 ok / 65 rejected; 1024 ok / 1025 rejected', () {
      // Caps pinned against the real OpenAPI maxLength consts.
      expect(SpoolmanService.spoolLocationMaxLength, 64);
      expect(SpoolmanService.spoolLotNrMaxLength, 64);
      expect(SpoolmanService.spoolCommentMaxLength, 1024);
      expect(SpoolmanService.validateSpoolField('location', 'x' * 64), isNull);
      expect(
          SpoolmanService.validateSpoolField('location', 'x' * 65), isNotNull);
      expect(SpoolmanService.validateSpoolField('lot_nr', 'x' * 64), isNull);
      expect(
          SpoolmanService.validateSpoolField('lotNr', 'x' * 65), isNotNull);
      expect(SpoolmanService.validateSpoolField('comment', 'x' * 1024), isNull);
      expect(
          SpoolmanService.validateSpoolField('comment', 'x' * 1025), isNotNull);
    });

    test('valid inputs pass; blank/unknown fields are valid', () {
      expect(SpoolmanService.validateSpoolField('remaining_weight', null),
          isNull);
      expect(SpoolmanService.validateSpoolField('remaining_weight', ''), isNull);
      expect(SpoolmanService.validateSpoolField('remaining_weight', 0), isNull);
      expect(SpoolmanService.validateSpoolField('remaining_weight', '0'),
          isNull);
      expect(
          SpoolmanService.validateSpoolField(
              'remaining_weight', 321.5),
          isNull);
      expect(
          SpoolmanService.validateSpoolField(
              'location', 'Drybox A'),
          isNull);
      expect(
          SpoolmanService.validateSpoolField(
              'comment', 'weigh-in 2026-12-01'),
          isNull);
      // The filament picker has no free text; unknown fields stay valid.
      expect(SpoolmanService.validateSpoolField('filament_id', 3), isNull);
      expect(SpoolmanService.validateSpoolField('archived', false), isNull);
      expect(SpoolmanService.validateSpoolField('whatever', 'x'), isNull);
    });
  });

  group('PROVISIONAL: proxyWrite PATCH (OpenAPI-only, NOT live-tested)', () {
    test('PATCH /v1/spool/8 carries request_method + path + body passthrough',
        () async {
      Map<String, dynamic>? seenJson;
      String? seenMethod;
      Uri? seenUrl;
      final client = MockClient((http.Request req) async {
        seenMethod = req.method;
        seenUrl = req.url;
        seenJson = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(jsonEncode({'result': {'id': 8}}), 200);
      });
      final update = SpoolmanService.spoolUpdateBody(
          remainingWeight: 300, location: 'Drybox A', archived: false);
      final resp = await client.post(
        Uri.parse('http://192.168.1.50:7125/server/spoolman/proxy'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(SpoolmanService.proxyBody(
            'PATCH', SpoolmanService.proxyPath('spool/8'),
            body: update)),
      );
      expect(seenMethod, 'POST');
      expect(seenUrl?.path, '/server/spoolman/proxy');
      expect(seenJson?['request_method'], 'PATCH');
      expect(seenJson?['path'], '/v1/spool/8');
      expect(seenJson?['body'], {
        'remaining_weight': 300,
        'location': 'Drybox A',
        'archived': false,
      });
      // Envelope unwrap: {"result": {...}} -> bare spool.
      expect(
          SpoolmanService.parseSpoolResult(
              SpoolmanService.unwrapProxyEnvelope(resp.body))?.id,
          8);
    });

    test('non-2xx write -> null (service surfaces false), never throws',
        () async {
      // Mirror of the proxyJson guard (spoolman_service.dart proxyJson):
      // non-200 answers null so the next path is tried; edit/create map
      // the final null -> false.
      for (final status in [400, 404, 500]) {
        final client = MockClient(
            (http.Request req) async => http.Response('boom', status));
        final resp = await client.post(
          Uri.parse('http://192.168.1.50:7125/server/spoolman/proxy'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(SpoolmanService.proxyBody(
              'PATCH', SpoolmanService.proxyPath('spool/8'),
              body: SpoolmanService.spoolUpdateBody(location: 'Drybox A'))),
        );
        expect(writeResultFromResponse(resp.statusCode, resp.body), isNull,
            reason: 'HTTP $status');
      }
      expect(() => writeResultFromResponse(500, 'boom'), returnsNormally);
    });
  });

  group('filament list (live shape: nested vendor + color_hex)', () {
    Map<String, dynamic> filament(int id, String name, String vendor) => {
          'id': id,
          'name': name,
          'vendor': {'id': id, 'name': vendor},
          'material': 'PLA',
          'diameter': 1.75,
          'density': 1.24,
          'color_hex': '#000000',
        };

    test('real SpoolFilament.fromJson parses the live shape', () {
      final f =
          SpoolFilament.fromJson(filament(3, 'PLA Matte Black', 'Bambu'));
      expect(f.id, 3);
      expect(f.name, 'PLA Matte Black');
      expect(f.material, 'PLA');
      expect(f.vendor?.name, 'Bambu');
      expect(f.diameter, 1.75);
      expect(f.density, 1.24);
      // NOTE (not pinned): live filaments carry a single-string `color_hex`
      // while the model reads `colors`/`color`, so no swatch is parsed here.
      // If the filament picker needs swatches, the sibling extends fromJson
      // (and this test) — deliberately left unpinned either way.
      expect(() => SpoolFilament.fromJson(filament(3, 'PLA', 'Bambu')),
          returnsNormally);
    });

    test('parseFilamentListResult skips bad entries, never throws', () {
      // Real helper: null when not a List; non-object entries skipped via
      // the real SpoolFilament.fromJson; bare objects kept as-is.
      final filaments = SpoolmanService.parseFilamentListResult([
        filament(3, 'PLA', 'Bambu'),
        'nope',
        42,
        null,
      ]);
      expect(filaments?.map((f) => f.name), ['PLA']);
      expect(filaments?.single.id, 3);
      expect(filaments?.single.vendor?.name, 'Bambu');
      expect(SpoolmanService.parseFilamentListResult('boom'), isNull);
      expect(SpoolmanService.parseFilamentListResult({'id': 3}), isNull);
      expect(
        () => SpoolmanService.parseFilamentListResult(['nope', 42]),
        returnsNormally,
      );
      expect(
          SpoolmanService.parseFilamentListResult(['nope', 42]), isEmpty);
    });
  });

  group('PROVISIONAL: Phase 3 QR scan-to-spool + filament reassign', () {
    // Scan-miss handling is UI-side (sheet stays open / shows a notice);
    // only the parse contract + the update body contract are pinned here.
    // QR-CONTENT-FORMAT is provisional: Spoolman label templates vary, so
    // only the bare-id and ".../spool/<id>" URL forms are pinned.

    test('bare id parses; whitespace-padded and leading zeros ok', () {
      expect(parseScannedSpoolId('8'), 8);
      expect(parseScannedSpoolId('  8  '), 8);
      expect(parseScannedSpoolId('008'), 8);
      expect(parseScannedSpoolId('\t42\n'), 42);
    });

    test('spool URL parses, incl. query/fragment/trailing slash', () {
      expect(parseScannedSpoolId('https://spoolman.local/spool/8'), 8);
      expect(parseScannedSpoolId('http://pi:7912/spool/8'), 8);
      expect(parseScannedSpoolId('https://host/spool/8?foo=bar'), 8);
      expect(parseScannedSpoolId('https://host/spool/8#frag'), 8);
      expect(parseScannedSpoolId('https://host/spool/8/'), 8);
      expect(parseScannedSpoolId('  https://host/spool/008  '), 8);
    });

    test('garbage/empty/negative/float/bare-spool -> null, never throws', () {
      for (final raw in [
        '',
        '   ',
        'garbage',
        'spool',
        '-3',
        '8.5',
        '3.0',
        '/spool/',
        'https://host/spool/',
        'https://host/spool/abc',
        'https://host/other/8',
      ]) {
        expect(() => parseScannedSpoolId(raw), returnsNormally,
            reason: '$raw');
        expect(parseScannedSpoolId(raw), isNull, reason: '$raw');
      }
    });

    test('filament reassign: changed filament_id included (real body)', () {
      // Real SpoolmanService.spoolUpdateBody sends only non-null fields;
      // the sheet passes filamentId only when the picker changed it.
      expect(SpoolmanService.spoolUpdateBody(filamentId: 3),
          {'filament_id': 3});
      expect(
        SpoolmanService.spoolUpdateBody(location: 'Drybox A', filamentId: 3),
        {'location': 'Drybox A', 'filament_id': 3},
      );
    });

    test('filament unchanged: no filament_id key (real body omits null)', () {
      // An unchanged picker yields null -> the key must be absent so the
      // PATCH never overwrites the spool's filament server-side.
      final body = SpoolmanService.spoolUpdateBody(location: 'Drybox A');
      expect(body.containsKey('filament_id'), isFalse);
      expect(body, {'location': 'Drybox A'});
      expect(SpoolmanService.spoolUpdateBody().containsKey('filament_id'),
          isFalse);
    });
  });
}
