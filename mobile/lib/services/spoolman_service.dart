import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/printer_config.dart';
import '../models/spool.dart';
import 'lan_discovery_service.dart';
import 'printer_access_cache.dart';
import 'printer_registry.dart';
import 'supabase_service.dart';

// ── Spoolman Phase 1 (view + select) — ASSUMED API SHAPES ────────────────────
//
// Per the task brief, Phase 0 live-instance verification is still pending, so
// every wire shape below is an ASSUMPTION (from docs/design/spoolman-plan.md
// §1 + the Moonraker `[spoolman]` component docs). If the live instance
// disagrees, the fix is small BY DESIGN:
//
//   * ALL response parsing lives in `models/spool.dart` (`fromJson`) plus the
//     two static helpers at the bottom of this file ([parseSpoolIdResult] and
//     [parseSpoolListBody]). Touch only those.
//   * ALL endpoint paths are built in exactly one place: [_spoolIdPath] and
//     [proxyPath]. Touch only those.
//
// Assumption list (each maps 1:1 to the brief):
//   1. GET /server/spoolman/spool_id answers 200 with
//      {"result": {"spool_id": <int|null>}} when `[spoolman]` is configured,
//      and 404/500 when it is not (or Moonraker is too old). The `spool_id`
//      key is present even when no spool is active (value null); the probe
//      ([spoolSupported]) therefore checks for the KEY, not a non-null value.
//   2. POST /server/spoolman/spool_id with JSON body {"spool_id": N} selects
//      a spool (2xx = accepted); DELETE /server/spoolman/spool_id clears the
//      active spool (2xx = accepted).
//   3. GET /server/spoolman/proxy?path=spool answers 200 with either
//      {"result": [...]} or a bare [...] (both accepted by
//      [parseSpoolListBody]); each item carries id, filament {name, vendor
//      {name}, material, colors/color, diameter, density}, remaining_weight,
//      used_weight, location, lot_nr, comment, archived (all optional except
//      id — see spool.dart).
//   4. GET /server/spoolman/proxy?path=spool/{id} answers 200 with a single
//      spool object in the same item shape (wrapped in {"result": …} or bare).
//   5. List filters travel as extra query params on the proxy URL
//      (`path=spool&location=…&filament_id=…`) and Moonraker forwards them to
//      Spoolman. [listSpools] ALSO filters archived client-side
//      (`includeArchived`), so a server that ignores the params still shows
//      the right list.
//
// Transport (NOT assumed — mirrors every other supplement, e.g.
// print_control_service.dart): LAN-first, then tunnel. On LAN no
// `Authorization` header is sent (Moonraker trusts the subnet); on the tunnel
// `Authorization: Bearer <token>` gates the auth proxy. LAN-only printers
// (`lanOnly`, incl. Direct `lan-…` ids) go LAN-only with no token and no
// Supabase call. The per-printer connection resolves registry-live each call
// (live `lanOnly` flag + stored `lanUrl`, mDNS discovery first), so a
// Direct-mode toggle or DHCP IP change takes effect on the next call.

/// Moonraker `[spoolman]` data layer: active-spool id + spool list/detail +
/// select/clear. All methods are best-effort: they return null/false on ANY
/// failure (printer offline, no `[spoolman]`, shape mismatch), so the sheet
/// hides/disables itself exactly like the plugin-update badge pattern.
class SpoolmanService {
  final PrinterConfig config;
  SpoolmanService(this.config);

  /// Resolve the effective config for this call: an explicit [printer]
  /// override wins, else the construction-time config. Lets callers use
  /// either `SpoolmanService(printer).getActiveSpoolId()` or
  /// `service.getActiveSpoolId(printer)`.
  PrinterConfig _for([PrinterConfig? printer]) => printer ?? config;

  /// Live lanUrl for [printer]: what the status service last learned
  /// (registry-live), else the construction-time config. Used by the LAN-only
  /// (cloudless) path, which has no tunnel to fall back to.
  String? _liveLanUrl(PrinterConfig printer) =>
      PrinterRegistry.instance.printers
          .firstWhere((p) => p.id == printer.id, orElse: () => printer)
          .lanUrl ??
      printer.lanUrl;

  /// Live lanOnly flag — the registry copy wins over the construction-time
  /// config so a Direct-mode toggle takes effect on the next call without
  /// recreating this service.
  bool _liveLanOnly(PrinterConfig printer) =>
      PrinterRegistry.instance.printers
          .firstWhere((p) => p.id == printer.id, orElse: () => printer)
          .lanOnly;

  // ── Endpoint paths (single construction point — see header) ───────────────

  /// Moonraker `[spoolman]` active-spool endpoint.
  static const String _spoolIdPath = '/server/spoolman/spool_id';

  /// Build a Spoolman REST passthrough URL: `proxy?path=<spoolPath>` plus any
  /// extra query params (Spoolman-side filters). [spoolPath] is `spool` for
  /// the list or `spool/{id}` for one spool; each `/`-separated segment is
  /// URI-encoded individually so the separator survives (encoding the whole
  /// path at once would turn `spool/5` into `spool%2F5`). [extra] values are
  /// URI-encoded. Only caller of the `proxy?path=` shape — see header.
  static String proxyPath(String spoolPath, [Map<String, String>? extra]) {
    final encoded =
        spoolPath.split('/').map(Uri.encodeComponent).join('/');
    final buf = StringBuffer('/server/spoolman/proxy?path=$encoded');
    extra?.forEach((k, v) {
      buf.write('&${Uri.encodeComponent(k)}=${Uri.encodeComponent(v)}');
    });
    return buf.toString();
  }

  // ── Public API ────────────────────────────────────────────────────────────

  /// True when this printer's Moonraker answers the `[spoolman]` endpoint:
  /// GET `spool_id` returns 200 with a `spool_id` key (even null = "supported
  /// but no active spool"). 404/500/anything-else → false, and the UI hides
  /// the spool entry point.
  Future<bool> spoolSupported([PrinterConfig? printer]) async {
    final p = _for(printer);
    final raw = await _viaLanThenTunnel<Map<String, dynamic>>(
      p,
      (base, token, isLan) async {
        try {
          final uri = Uri.parse('$base$_spoolIdPath');
          final resp = await http
              .get(uri,
                  headers:
                      isLan ? null : {'Authorization': 'Bearer $token'})
              .timeout(Duration(seconds: isLan ? 4 : 12));
          if (resp.statusCode != 200) return null;
          final body = jsonDecode(resp.body);
          if (body is! Map<String, dynamic>) return null;
          final result = body['result'];
          if (result is! Map<String, dynamic>) return null;
          // Presence of the key (not its value) is the support signal.
          if (!result.containsKey('spool_id')) return null;
          return result;
        } catch (_) {
          return null;
        }
      },
    );
    return raw != null;
  }

  /// This printer's active spool id, or null when none is set / anything
  /// failed. (Null is ambiguous by design — best-effort, see class doc.)
  Future<int?> getActiveSpoolId([PrinterConfig? printer]) async {
    final p = _for(printer);
    final result = await _viaLanThenTunnel<Map<String, dynamic>>(
      p,
      (base, token, isLan) async {
        try {
          final uri = Uri.parse('$base$_spoolIdPath');
          final resp = await http
              .get(uri,
                  headers:
                      isLan ? null : {'Authorization': 'Bearer $token'})
              .timeout(Duration(seconds: isLan ? 4 : 12));
          if (resp.statusCode != 200) return null;
          final body = jsonDecode(resp.body);
          if (body is! Map<String, dynamic>) return null;
          final result = body['result'];
          if (result is! Map<String, dynamic>) return null;
          return result;
        } catch (_) {
          return null;
        }
      },
    );
    if (result == null) return null;
    return parseSpoolIdResult(result);
  }

  /// The spool list, all shape assumptions isolated in [parseSpoolListBody].
  /// Server-side filters ([location], [filamentId]) ride as proxy query
  /// params (assumption 5); archived spools are ALWAYS filtered client-side
  /// too unless [includeArchived], so a server that ignores the params still
  /// shows the right list. Null when every path failed; empty when the
  /// printer simply has no (matching) spools.
  Future<List<Spool>?> listSpools(
    [
    PrinterConfig? printer, {
    String? location,
    int? filamentId,
    bool includeArchived = false,
  ]) async {
    final p = _for(printer);
    final extra = <String, String>{
      if (location != null && location.isNotEmpty) 'location': location,
      if (filamentId != null) 'filament_id': '$filamentId',
    };
    final spools = await _viaLanThenTunnel<List<Spool>>(
      p,
      (base, token, isLan) async {
        try {
          final uri = Uri.parse('$base${proxyPath('spool', extra)}');
          final resp = await http
              .get(uri,
                  headers:
                      isLan ? null : {'Authorization': 'Bearer $token'})
              .timeout(Duration(seconds: isLan ? 4 : 12));
          if (resp.statusCode != 200) return null;
          return parseSpoolListBody(resp.body);
        } catch (_) {
          return null;
        }
      },
    );
    if (spools == null) return null;
    if (includeArchived) return spools;
    return spools.where((s) => !s.archived).toList();
  }

  /// One spool's detail. Null when the fetch failed or the id is unknown.
  Future<Spool?> getSpool(int id, [PrinterConfig? printer]) async {
    final p = _for(printer);
    return _viaLanThenTunnel<Spool>(
      p,
      (base, token, isLan) async {
        try {
          final uri = Uri.parse('$base${proxyPath('spool/$id')}');
          final resp = await http
              .get(uri,
                  headers:
                      isLan ? null : {'Authorization': 'Bearer $token'})
              .timeout(Duration(seconds: isLan ? 4 : 12));
          if (resp.statusCode != 200) return null;
          final body = jsonDecode(resp.body);
          final Map<String, dynamic>? obj;
          if (body is Map<String, dynamic> &&
              body['result'] is Map<String, dynamic>) {
            obj = body['result'] as Map<String, dynamic>;
          } else if (body is Map<String, dynamic>) {
            obj = body;
          } else {
            return null;
          }
          final spool = Spool.fromJson(obj);
          return spool.id >= 0 ? spool : null;
        } catch (_) {
          return null;
        }
      },
    );
  }

  /// Select spool [id] as this printer's active spool
  /// (POST `spool_id` {"spool_id": N}). True once Moonraker accepts it.
  Future<bool> setActiveSpool(int id, [PrinterConfig? printer]) async {
    final p = _for(printer);
    final ok = await _viaLanThenTunnel<bool>(
      p,
      (base, token, isLan) async {
        try {
          final uri = Uri.parse('$base$_spoolIdPath');
          final headers = <String, String>{'Content-Type': 'application/json'};
          if (!isLan) headers['Authorization'] = 'Bearer $token';
          final resp = await http
              .post(uri, headers: headers, body: jsonEncode({'spool_id': id}))
              .timeout(Duration(seconds: isLan ? 4 : 12));
          // null (not false) on non-2xx so the next path is still tried.
          return _isSuccess(resp.statusCode) ? true : null;
        } catch (_) {
          return null;
        }
      },
    );
    return ok ?? false;
  }

  /// Clear this printer's active spool (DELETE `spool_id`). True once
  /// Moonraker accepts it.
  Future<bool> clearActiveSpool([PrinterConfig? printer]) async {
    final p = _for(printer);
    final ok = await _viaLanThenTunnel<bool>(
      p,
      (base, token, isLan) async {
        try {
          final uri = Uri.parse('$base$_spoolIdPath');
          final resp = await http
              .delete(uri,
                  headers:
                      isLan ? null : {'Authorization': 'Bearer $token'})
              .timeout(Duration(seconds: isLan ? 4 : 12));
          // null (not false) on non-2xx so the next path is still tried.
          return _isSuccess(resp.statusCode) ? true : null;
        } catch (_) {
          return null;
        }
      },
    );
    return ok ?? false;
  }

  // ── Parsing (single place per shape — see header) ─────────────────────────

  /// Parse the `result` map of GET `spool_id` into the active spool id.
  /// Returns null when no spool is active OR the shape mismatches (both are
  /// best-effort nulls by design). Static + visible for testing without a
  /// live printer.
  static int? parseSpoolIdResult(Map<String, dynamic> result) {
    final id = result['spool_id'];
    if (id == null) return null;
    if (id is num) return id.toInt();
    return null;
  }

  /// Parse a spool-list response body: either `{"result": [...]}` or a bare
  /// `[...]`. Returns null on any shape mismatch (so the caller tries the
  /// next path), an empty list when the printer simply has no spools. Items
  /// that are not objects are skipped; an item without an `id` parses to
  /// `id: -1` (see [Spool.fromJson]) and is dropped here. Static + visible
  /// for testing without a live printer.
  static List<Spool>? parseSpoolListBody(String body) {
    try {
      final decoded = jsonDecode(body);
      final List<dynamic> list;
      if (decoded is Map<String, dynamic> && decoded['result'] is List) {
        list = decoded['result'] as List<dynamic>;
      } else if (decoded is List) {
        list = decoded;
      } else {
        return null;
      }
      return list
          .whereType<Map<String, dynamic>>()
          .map(Spool.fromJson)
          .where((s) => s.id >= 0)
          .toList();
    } catch (_) {
      return null;
    }
  }

  static bool _isSuccess(int status) =>
      status >= 200 && status < 300;

  /// Resolve the freshest LAN base then the tunnel, running [call] against
  /// each until one returns non-null. Mirrors PrintControlService's ladder —
  /// including the one-shot token refresh + tunnel retry — so a
  /// fresh-paired (tunnel-less) printer still works on LAN and a stale token
  /// self-heals. Non-200s answer null (not a value) so the next path is
  /// tried; only the LAST path's answer (or null) is returned.
  Future<T?> _viaLanThenTunnel<T>(
      PrinterConfig printer,
      Future<T?> Function(String base, String token, bool isLan) call) async {
    // Cloudless LAN-only printer: LAN only, token-free, no Supabase.
    if (_liveLanOnly(printer)) {
      final lanUrl = _liveLanUrl(printer);
      if (lanUrl == null) return null;
      return call(lanUrl, '', true);
    }
    if (!SupabaseService.instance.ready) return null;

    PrinterAccess access;
    try {
      access = await PrinterAccessCache.instance.get(printer.id);
    } catch (_) {
      return null;
    }

    final discovered = LanDiscoveryService.instance.lookup(printer.id);
    final live = PrinterRegistry.instance.printers
        .firstWhere((p) => p.id == printer.id, orElse: () => printer)
        .lanUrl;
    final lanUrl = discovered ?? live;
    if (lanUrl != null) {
      final r = await call(lanUrl, access.accessToken, true);
      if (r != null) return r;
    }

    if (access.tunnelUrl != null) {
      final r = await call(access.tunnelUrl!, access.accessToken, false);
      if (r != null) return r;
    }

    // 401 / network blip - drop the cache, refresh the token, retry tunnel once.
    PrinterAccessCache.instance.invalidateAfterReject(printer.id);
    try {
      access = await PrinterAccessCache.instance.get(printer.id);
    } catch (_) {
      return null;
    }
    if (access.tunnelUrl != null) {
      return call(access.tunnelUrl!, access.accessToken, false);
    }
    return null;
  }
}
