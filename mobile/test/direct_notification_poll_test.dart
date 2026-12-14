import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:moongate/models/notif_events.dart';
import 'package:moongate/models/printer_config.dart';

// Direct-mode notification contract (docs/design/direct-notifications-plan.md
// section 5 step 3), pinned BEFORE the lib port lands.
//
// The poll helpers under test are private to
// lib/services/print_notification_service.dart, so this file pins their
// OBSERVABLE contract with pure-Dart mirrors that cite the source lines they
// must stay in sync with. If the implementation drifts (token shape, header
// rule, liveness gating), update both sides together.
//
// Mirrors:
//   _fetchStatus   (print_notification_service.dart:899) URL shape
//   _fetchProgress (1077) / _fetchKlippyHealth (1099) / _fetchOffsets (1135) /
//   _fetchThumb (1168) / _discoverExtruders (1220) / _fetchExtruders (1248)
//   header rule: LAN -> no Authorization header, tunnel -> Bearer.
//   _pollLanOnly plan (plan section 3): empty token, chamber param, 6s status.
//   _tick guard (514-528): only s != null && s.live drives cards/alerts.
//   _refreshLiveness (750) + _isKnownOffline (769): lanOnly ids skipped, gate
//   fails open on unknown ids.
//   Dashboard precedent: printer_status_service.dart:557 _doPollLanOnly,
//   835 _tryMoongateEndpoint URL, 644 _authedGet header rule.

/// Mirror of _fetchStatus:907-909 with a Direct (empty) token.
Uri directStatusUri(String lanUrl, {String? chamberSensor}) => Uri.parse(
      '$lanUrl/server/moongate/status?mg_token=${Uri.encodeComponent('')}'
      '&chamber=${Uri.encodeComponent(chamberSensor ?? 'auto')}',
    );

/// Mirror of the supplement header rule used by every LAN supplement fetch:
/// LAN goes header-less (Moonraker rejects our EdDSA token as a bad JWT),
/// tunnel goes through the auth proxy with Bearer.
Map<String, String>? supplementHeaders(
        {required bool isLan, required String token}) =>
    isLan ? null : {'Authorization': 'Bearer $token'};

/// Mirror of the _tick gate:514-528 - only a LIVE poll drives cards/alerts.
bool drivesCardsAndAlerts({required bool? live}) => live == true;

/// Mirror of _isKnownOffline:769-775 - fails open on unknown ids so Direct
/// printers (no cloud row) never gate.
bool isKnownOffline(DateTime? lastSeen, DateTime now) {
  if (lastSeen == null) return false;
  return now.toUtc().difference(lastSeen.toUtc()) >=
      const Duration(minutes: 12);
}

/// Mirror of the planned _refreshLiveness guard: lan- ids have no cloud row
/// and must be skipped in the liveness query.
List<String> livenessQueryIds(List<PrinterConfig> printers) =>
    [for (final p in printers) if (!p.lanOnly) p.id];

/// Mirror of the planned _pollLanOnly precondition: null/empty lanUrl reads
/// Offline (null) without touching the network.
bool directPollNeedsLanUrl(String? lanUrl) =>
    lanUrl == null || lanUrl.isEmpty;

/// Mirror of the per-tick routing: lanOnly printers take the LAN path.
bool usesDirectPath(PrinterConfig p) => p.lanOnly;

void main() {
  group('Direct status URL shape (_fetchStatus:907, plan _pollLanOnly step 2)',
      () {
    test('empty token, chamber defaults to auto', () {
      final uri = directStatusUri('http://192.168.1.50:7125');
      expect(uri.path, '/server/moongate/status');
      expect(uri.queryParameters['mg_token'], '');
      expect(uri.queryParameters['chamber'], 'auto');
      expect(uri.toString(),
          'http://192.168.1.50:7125/server/moongate/status?mg_token=&chamber=auto');
    });

    test('mg_token key is present but empty (not omitted)', () {
      final uri = directStatusUri('http://192.168.1.50:7125');
      expect(uri.queryParameters.containsKey('mg_token'), isTrue);
      // Raw shape matters: the plugin authenticates via ?mg_token= in query.
      expect(uri.toString(), contains('mg_token=&'));
    });

    test('named chamber sensor rides along, encoded', () {
      final uri = directStatusUri('http://192.168.1.50:7125',
          chamberSensor: 'temperature_sensor Chamber');
      expect(uri.queryParameters['chamber'], 'temperature_sensor Chamber');
      expect(uri.queryParameters['mg_token'], '');
    });

    test('matches the dashboard Direct precedent (empty EdDSA token)', () {
      // printer_status_service.dart:565-572 mints PrinterAccess(accessToken: '')
      // for lanOnly and hits the same path via _tryMoongateEndpoint:835.
      const emptyToken = '';
      final uri = Uri.parse(
          'http://192.168.1.50:7125/server/moongate/status?mg_token=${Uri.encodeComponent(emptyToken)}'
          '&chamber=${Uri.encodeComponent('auto')}');
      expect(uri, directStatusUri('http://192.168.1.50:7125'));
    });
  });

  group('no Authorization header on LAN supplements', () {
    test('LAN fetches send no headers; tunnel sends Bearer', () {
      expect(supplementHeaders(isLan: true, token: ''), isNull);
      expect(supplementHeaders(isLan: true, token: 'abc'), isNull);
      expect(
        supplementHeaders(isLan: false, token: 'abc'),
        {'Authorization': 'Bearer abc'},
      );
    });

    test('applies to every supplement endpoint (progress/health/offsets/thumb)',
        () {
      // One rule covers _fetchProgress, _fetchKlippyHealth (/server/info +
      // /printer/info), _fetchOffsets, _fetchThumb, _discoverExtruders,
      // _fetchExtruders: isLan ? null : Bearer.
      for (final endpoint in [
        '/printer/objects/query?display_status&virtual_sdcard&webhooks',
        '/server/info',
        '/printer/info',
        '/server/files/metadata?filename=foo.gcode',
        '/printer/objects/list',
      ]) {
        expect(supplementHeaders(isLan: true, token: ''),
            isNull,
            reason: endpoint);
        expect(
            supplementHeaders(isLan: false, token: 't')?['Authorization'],
            'Bearer t',
            reason: endpoint);
      }
    });

    test('LAN supplement GET carries no Authorization header (hermetic)', () async {
      Map<String, String>? seenHeaders;
      final client = MockClient((http.Request req) async {
        seenHeaders = req.headers;
        return http.Response('{"result":{"status":{}}}', 200);
      });
      // Mirror of _fetchProgress:1080-1084 with isLan: true.
      const isLan = true;
      final uri = Uri.parse(
          'http://192.168.1.50:7125/printer/objects/query?display_status&virtual_sdcard&webhooks');
      await client.get(uri,
          headers: supplementHeaders(isLan: isLan, token: ''));
      expect(seenHeaders?['authorization'], isNull);
      expect(seenHeaders?['Authorization'], isNull);
    });

    test('tunnel supplement GET carries Bearer (hermetic)', () async {
      Map<String, String>? seenHeaders;
      final client = MockClient((http.Request req) async {
        seenHeaders = req.headers;
        return http.Response('{"result":{"status":{}}}', 200);
      });
      const isLan = false;
      final uri = Uri.parse(
          'https://abc.tunnel.example/printer/objects/query?display_status');
      await client.get(uri,
          headers: supplementHeaders(isLan: isLan, token: 'tok123'));
      expect(seenHeaders?['authorization'], 'Bearer tok123');
    });
  });

  group('shutdown-via-/server/info path (plan _pollLanOnly step 3)', () {
    test('klippy shutdown/error state reads as the Offline-ranked shutdown',
        () {
      // _poll:843-857 maps /server/info klippy_state shutdown|error to
      // _Poll(state: 'shutdown'), which _rank:590 and _isOffline:597 treat as
      // Offline - the real machine-error alert path, unlike the placeholder.
      // Both klippy states collapse to the same Poll state first.
      for (final klippyState in ['shutdown', 'error']) {
        // _pollLanOnly maps both klippy states to _Poll(state: 'shutdown').
        final pollState = klippyState == 'error' ? 'shutdown' : klippyState;
        expect(printerStatusRank(pollState),
            printerStatusRank('offline'));
      }
    });

    test('a shutdown transition from any healthy state buzzes', () {
      expect(printEventFor('printing', 'shutdown'), PrintEvent.machineError);
      expect(printEventFor('paused', 'shutdown'), PrintEvent.machineError);
      expect(printEventFor('standby', 'shutdown'), PrintEvent.machineError);
      expect(printEventFor(null, 'shutdown'), isNull,
          reason: 'first sighting is still a baseline, never an alert');
    });
  });

  group('waiting placeholder live:false never drives cards/alerts', () {
    test('synthetic waiting (live:false) is gated out of the card lifecycle',
        () {
      // _tick:524 `if (s != null && s.live)` - the synthetic Idle from
      // _poll:860-869 is `const _Poll(state: 'waiting', live: false)`.
      expect(drivesCardsAndAlerts(live: false), isFalse);
      expect(drivesCardsAndAlerts(live: true), isTrue);
      expect(drivesCardsAndAlerts(live: null), isFalse,
          reason: 'offline tick (s == null) must not touch cards');
    });

    test('waiting reads Idle on the roster and hides under active-only', () {
      // Waiting is reachable-but-silent: no temps, no progress, hidden by the
      // active-only filter like any other idle row.
      expect(printerStatusRank('waiting'), isNot(printerStatusRank('offline')));
      expect(printerStatusRank('waiting'), printerStatusRank('startup'));
    });

    test('no event matrix entry fires for a waiting observation', () {
      // printEventFor has no waiting case: a placeholder tick must leave
      // _lastLiveState untouched (the tick guard guarantees it never reaches
      // _maybeFireEventAlerts). Pin the matrix side of that contract.
      expect(printEventFor('printing', 'waiting'), isNull);
      expect(printEventFor('paused', 'waiting'), isNull);
      expect(printEventFor('standby', 'waiting'), isNull);
    });

    test('custom NOTIFY seq baseline still holds for Direct polls', () {
      // Same gating whether the seq arrives over LAN or tunnel.
      expect(shouldAlertCustom(null, 5), isFalse);
      expect(shouldAlertCustom(5, 6), isTrue);
    });
  });

  group('lanOnly ids skipped in liveness (_refreshLiveness:750)', () {
    test('Direct printers have no cloud row: lan- ids are not queried', () {
      final printers = [
        const PrinterConfig(id: 'lan-192-168-1-50', name: 'Direct', lanOnly: true),
        const PrinterConfig(id: 'cloud-uuid-1', name: 'Cloud'),
      ];
      expect(livenessQueryIds(printers), ['cloud-uuid-1']);
    });

    test('mixed fleet: each Direct printer skipped, every cloud printer kept',
        () {
      final printers = [
        const PrinterConfig(id: 'lan-a', name: 'A', lanOnly: true),
        const PrinterConfig(id: 'uuid-b', name: 'B'),
        const PrinterConfig(id: 'lan-c', name: 'C', lanOnly: true),
        const PrinterConfig(id: 'uuid-d', name: 'D'),
      ];
      expect(livenessQueryIds(printers), ['uuid-b', 'uuid-d']);
    });

    test('the gate fails open on unknown ids, so Direct never gates', () {
      final now = DateTime.now().toUtc();
      expect(isKnownOffline(null, now), isFalse,
          reason: 'Direct ids have no last_seen row: unknown => poll');
      expect(
          isKnownOffline(now.subtract(const Duration(minutes: 30)), now),
          isTrue);
      expect(
          isKnownOffline(now.subtract(const Duration(minutes: 5)), now),
          isFalse);
    });

    test('lanOnly flag and lan- id prefix agree (PrinterConfig contract)', () {
      const direct =
          PrinterConfig(id: 'lan-192-168-1-50', name: 'D', lanOnly: true);
      expect(direct.lanOnly, isTrue);
      expect(direct.cloudPaired, isFalse);
      const cloud = PrinterConfig(id: 'some-uuid', name: 'C');
      expect(cloud.lanOnly, isFalse);
      expect(cloud.cloudPaired, isTrue);
    });
  });

  group('Direct poll preconditions (plan _pollLanOnly steps 1-4)', () {
    test('null/empty lanUrl reads Offline without network', () {
      expect(directPollNeedsLanUrl(null), isTrue);
      expect(directPollNeedsLanUrl(''), isTrue);
      expect(directPollNeedsLanUrl('http://192.168.1.50:7125'), isFalse);
    });

    test('routing: lanOnly takes the LAN path, cloud takes the token path',
        () {
      const direct = PrinterConfig(
          id: 'lan-x', name: 'D', lanOnly: true, lanUrl: 'http://h:7125');
      const cloud = PrinterConfig(
          id: 'uuid', name: 'C', lanUrl: 'http://h:7125');
      expect(usesDirectPath(direct), isTrue);
      expect(usesDirectPath(cloud), isFalse);
    });

    test('Direct sends no cloud calls: no token, no liveness row, no tunnel',
        () {
      // The three observable zeros of _pollLanOnly: token '', no liveness id,
      // LAN-only candidates (no tunnel entries).
      final uri = directStatusUri('http://192.168.1.50:7125');
      expect(uri.queryParameters['mg_token'], '');
      final printers = [
        const PrinterConfig(id: 'lan-x', name: 'D', lanOnly: true),
      ];
      expect(livenessQueryIds(printers), isEmpty);
      expect(supplementHeaders(isLan: true, token: ''), isNull);
    });
  });
}
