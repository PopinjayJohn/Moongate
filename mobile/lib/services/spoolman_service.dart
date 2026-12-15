import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/printer_config.dart';
import '../models/spool.dart';
import 'lan_discovery_service.dart';
import 'printer_access_cache.dart';
import 'printer_registry.dart';
import 'supabase_service.dart';

// ── Spoolman Phase 1 (view + select) — LIVE-VERIFIED Moonraker contract ──────
//
// Verified today against real Moonraker v0.11.0 + Spoolman 0.27.1 (live calls;
// the previous GET-proxy + DELETE-to-clear shapes were WRONG — the proxy is
// POST-only):
//
// 1. `GET /server/spoolman/spool_id` -> Moonraker envelope
//    `{"result":{"spool_id": int|null}}`; 404/500 when unconfigured.
// 2. `POST /server/spoolman/spool_id` JSON `{"spool_id": N}` -> 200 selects
//    (verified no-op with current id). Clear = POST with `{}` or
//    `{"spool_id": null}` (code-read from Moonraker
//    `get_int("spool_id", None)` -> set_active_spool(None); NOT live-tested
//    to avoid touching user state — marked as such).
// 3. `POST /server/spoolman/proxy` JSON
//    `{"request_method":"GET","path":"/v1/spool","query":"..."}` -> Moonraker
//    envelope `{"result": <spoolman JSON>}` (verified: list,
//    `filament_id=3` filter passthrough, single `/v1/spool/8`). Query string
//    passes through verbatim. Writes: same shape with request_method
//    POST/PATCH/PUT + "body":{...} (NOT live-tested; OpenAPI-authoritative,
//    marked as such).
// 4. Spool list default excludes archived server-side; pass
//    `allow_archived=true` in the proxy query when includeArchived=true
//    (keep the existing client-side archived filter as backstop).
//    Single-spool and list items are bare Spoolman objects inside `result`.
//
// Isolation points (if Spoolman changes shape, touch only these):
//   * Response parsing: `models/spool.dart` (`fromJson`) plus the static
//     helpers at the bottom of this file ([parseSpoolIdResult],
//     [parseSpoolListBody]/[parseSpoolListResult], [parseSpoolResult],
//     [parseFilamentListResult], [unwrapProxyEnvelope]).
//   * Endpoint/body paths: [_spoolIdPath], [_proxyPath], [proxyPath] (JSON
//     body path `/v1/...`), [proxyBody], [buildSpoolListQuery],
//     [spoolUpdateBody]/[spoolCreateBody], [validateSpoolField].
//
// PROVISIONAL (narrowed — everything else above is live-verified):
//   * Clear path (POST `{}`/`{"spool_id": null}`): code-read only, NOT
//     live-tested ([clearActiveSpool]).
//   * Write methods via the proxy (POST/PATCH/PUT + `body`): OpenAPI-
//     authoritative, NOT live-tested ([proxyWrite], [updateSpool],
//     [createSpool], [spoolUpdateBody], [spoolCreateBody]).
//
// Transport (NOT assumed — mirrors every other supplement, e.g.
// print_control_service.dart): LAN-first, then tunnel. On LAN no
// `Authorization` header is sent (Moonraker trusts the subnet); on the tunnel
// `Authorization: Bearer <token>` gates the auth proxy — including on tunnel
// POSTs, because Moonraker auth is transport-level. LAN-only printers
// (`lanOnly`, incl. Direct `lan-…` ids) go LAN-only with no token and no
// Supabase call. The per-printer connection resolves registry-live each call
// (live `lanOnly` flag + stored `lanUrl`, mDNS discovery first), so a
// Direct-mode toggle or DHCP IP change takes effect on the next call.

/// Moonraker `[spoolman]` data layer: active-spool id + spool list/detail +
/// select/clear + spool edit/create + filament list. All methods are
/// best-effort: they return null/false on ANY failure (printer offline, no
/// `[spoolman]`, shape mismatch), so the sheet hides/disables itself exactly
/// like the plugin-update badge pattern.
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

  /// Moonraker `[spoolman]` POST-only JSON proxy endpoint.
  static const String _proxyPath = '/server/spoolman/proxy';

  /// Build the Spoolman REST path for the proxy JSON body: `/v1/...`.
  /// [spoolPath] is `spool` for the list or `spool/{id}` for one spool (a
  /// leading `/` or `v1/` prefix is tolerated). This is a JSON string field,
  /// NOT a URL query — no URI-encoding is applied. Only caller of the
  /// `/v1/...` body-path shape — see header.
  static String proxyPath(String spoolPath) {
    var p = spoolPath.trim();
    while (p.startsWith('/')) {
      p = p.substring(1);
    }
    if (p.startsWith('v1/')) {
      return '/$p';
    }
    return '/v1/$p';
  }

  /// Build the JSON body for `POST /server/spoolman/proxy`. [requestMethod]
  /// is the Spoolman-side verb (`GET` for reads; `POST`/`PATCH`/`PUT` for
  /// writes — writes NOT live-tested, see header). [path] is the `/v1/...`
  /// body path from [proxyPath]. [query] is the verbatim Spoolman query
  /// string (e.g. `filament_id=3&allow_archived=true`); null/empty omits the
  /// key. [body] is the Spoolman-side write payload; null omits the key.
  /// Static + visible for testing without a live printer.
  static Map<String, dynamic> proxyBody(
    String requestMethod,
    String path, {
    String? query,
    Map<String, dynamic>? body,
  }) {
    final map = <String, dynamic>{
      'request_method': requestMethod,
      'path': path,
    };
    if (query != null && query.isNotEmpty) map['query'] = query;
    if (body != null) map['body'] = body;
    return map;
  }

  /// Build the verbatim Spoolman query string for the spool list. Server-side
  /// filters ([location], [filamentId]) ride through the proxy untouched;
  /// `allow_archived=true` is sent when [includeArchived] because the list
  /// excludes archived server-side by default. Returns null when there is
  /// nothing to send (so [proxyBody] omits the `query` key). Static + visible
  /// for testing without a live printer.
  static String? buildSpoolListQuery({
    String? location,
    int? filamentId,
    bool includeArchived = false,
  }) {
    final params = <String, String>{
      if (location != null && location.isNotEmpty) 'location': location,
      if (filamentId != null) 'filament_id': '$filamentId',
      if (includeArchived) 'allow_archived': 'true',
    };
    if (params.isEmpty) return null;
    return params.entries
        .map((e) =>
            '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}')
        .join('&');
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

  /// POST helper for the Spoolman proxy: sends [proxyBody] to
  /// `POST /server/spoolman/proxy` over the LAN-first/tunnel ladder and
  /// returns the UNWRAPPED `result` (Moonraker envelope stripped once,
  /// centrally). Null when every path failed or the envelope mismatches.
  /// [requestMethod] is the Spoolman-side verb, [path] the `/v1/...` body
  /// path, [query] the verbatim query string, [body] the write payload.
  Future<dynamic> proxyJson(
    String requestMethod,
    String path, {
    String? query,
    Map<String, dynamic>? body,
    PrinterConfig? printer,
  }) async {
    final p = _for(printer);
    return _viaLanThenTunnel<dynamic>(
      p,
      (base, token, isLan) async {
        try {
          final uri = Uri.parse('$base$_proxyPath');
          final headers = <String, String>{'Content-Type': 'application/json'};
          if (!isLan) headers['Authorization'] = 'Bearer $token';
          final resp = await http
              .post(uri,
                  headers: headers,
                  body: jsonEncode(proxyBody(requestMethod, path,
                      query: query, body: body)))
              .timeout(Duration(seconds: isLan ? 4 : 12));
          if (resp.statusCode != 200) return null;
          return unwrapProxyEnvelope(resp.body);
        } catch (_) {
          return null;
        }
      },
    );
  }

  /// Write path for future Spoolman-API mutations through the proxy
  /// (request_method POST/PATCH/PUT + `body`). Returns the unwrapped result.
  /// NOT live-tested (OpenAPI-authoritative) — see header. NOTE: spool select
  /// does NOT go through here; [setActiveSpool]/[clearActiveSpool] stay on
  /// the dedicated `spool_id` endpoint.
  Future<dynamic> proxyWrite(
    String requestMethod,
    String path, {
    String? query,
    Map<String, dynamic>? body,
    PrinterConfig? printer,
  }) =>
      proxyJson(requestMethod, path,
          query: query, body: body, printer: printer ?? config);

  /// The spool list via `POST proxy` (`GET /v1/spool` + verbatim query).
  /// Server-side filters ([location], [filamentId]) ride in the proxy `query`
  /// string; `allow_archived=true` rides there too when [includeArchived]
  /// (the list excludes archived server-side by default). Archived spools
  /// are ALSO filtered client-side unless [includeArchived], so a server
  /// that ignores the params still shows the right list. Null when every
  /// path failed; empty when the printer simply has no (matching) spools.
  Future<List<Spool>?> listSpools(
    [
    PrinterConfig? printer, {
    String? location,
    int? filamentId,
    bool includeArchived = false,
  ]) async {
    final query = buildSpoolListQuery(
      location: location,
      filamentId: filamentId,
      includeArchived: includeArchived,
    );
    final result = await proxyJson('GET', proxyPath('spool'),
        query: query, printer: printer ?? config);
    final spools = parseSpoolListResult(result);
    if (spools == null) return null;
    if (includeArchived) return spools;
    return spools.where((s) => !s.archived).toList();
  }

  /// One spool's detail via `POST proxy` (`GET /v1/spool/{id}`). Null when
  /// the fetch failed or the id is unknown.
  Future<Spool?> getSpool(int id, [PrinterConfig? printer]) async {
    final result = await proxyJson('GET', proxyPath('spool/$id'),
        printer: printer ?? config);
    return parseSpoolResult(result);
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

  /// Clear this printer's active spool (POST `spool_id` with
  /// `{"spool_id": null}`). True once Moonraker accepts it.
  ///
  /// PROVISIONAL — code-read only, NOT live-tested (deliberately, to avoid
  /// touching user state): Moonraker reads the key with
  /// `get_int("spool_id", None)` and calls `set_active_spool(None)`, so an
  /// explicit null (or, equivalently, `{}`) clears. Re-verify live before
  /// relying on the exact payload.
  Future<bool> clearActiveSpool([PrinterConfig? printer]) async {
    final p = _for(printer);
    final ok = await _viaLanThenTunnel<bool>(
      p,
      (base, token, isLan) async {
        try {
          final uri = Uri.parse('$base$_spoolIdPath');
          final headers = <String, String>{'Content-Type': 'application/json'};
          if (!isLan) headers['Authorization'] = 'Bearer $token';
          final resp = await http
              .post(uri,
                  headers: headers, body: jsonEncode(clearPayload()))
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

  /// Update spool [id] via `POST proxy` (`PATCH /v1/spool/{id}`) with a body
  /// containing ONLY the non-null fields (see [spoolUpdateBody]), so
  /// untouched attributes are never overwritten server-side. True once
  /// Moonraker answers 2xx on any path of the LAN-first/tunnel ladder
  /// ([proxyWrite] answers null on any non-2xx); false on ANY failure
  /// (best-effort, see class doc). A call with every field null sends
  /// nothing and returns false.
  ///
  /// PROVISIONAL — OpenAPI-authoritative, NOT live-tested (deliberately, to
  /// avoid touching user state — same convention as [clearPayload]).
  /// Re-verify live before relying on the exact payload.
  Future<bool> updateSpool(
    int id, {
    double? remainingWeight,
    double? usedWeight,
    String? location,
    String? lotNr,
    String? comment,
    bool? archived,
    int? filamentId,
    double? price,
    double? initialWeight,
    double? spoolWeight,
  }, [
    PrinterConfig? printer,
  ]) async {
    final body = spoolUpdateBody(
      remainingWeight: remainingWeight,
      usedWeight: usedWeight,
      location: location,
      lotNr: lotNr,
      comment: comment,
      archived: archived,
      filamentId: filamentId,
      price: price,
      initialWeight: initialWeight,
      spoolWeight: spoolWeight,
    );
    if (body.isEmpty) return false;
    final result = await proxyWrite('PATCH', proxyPath('spool/$id'),
        body: body, printer: printer ?? config);
    return result != null;
  }

  /// Create a spool via `POST proxy` (`POST /v1/spool`). Returns the created
  /// spool, or null when every path of the LAN-first/tunnel ladder failed
  /// (best-effort, see class doc).
  ///
  /// PROVISIONAL — OpenAPI-authoritative, NOT live-tested (deliberately, to
  /// avoid touching user state — same convention as [clearPayload]).
  /// Re-verify live before relying on the exact payload.
  Future<Spool?> createSpool({
    required int filamentId,
    double? initialWeight,
    double? remainingWeight,
    double? spoolWeight,
    String? location,
    String? lotNr,
    String? comment,
    double? price,
  }, [
    PrinterConfig? printer,
  ]) async {
    final result = await proxyWrite(
      'POST',
      proxyPath('spool'),
      body: spoolCreateBody(
        filamentId: filamentId,
        initialWeight: initialWeight,
        remainingWeight: remainingWeight,
        spoolWeight: spoolWeight,
        location: location,
        lotNr: lotNr,
        comment: comment,
        price: price,
      ),
      printer: printer ?? config,
    );
    return parseSpoolResult(result);
  }

  /// The filament catalogue via `POST proxy` (`GET /v1/filament`), for the
  /// Phase 2 create/edit sheet's filament picker. Null when every path of
  /// the LAN-first/tunnel ladder failed; empty when Spoolman simply has no
  /// filaments. Entries that do not parse are skipped (best-effort, see
  /// class doc).
  Future<List<SpoolFilament>?> listFilaments(
      [PrinterConfig? printer]) async {
    final result = await proxyJson('GET', proxyPath('filament'),
        printer: printer ?? config);
    return parseFilamentListResult(result);
  }

  // ── Parsing (single place per shape — see header) ─────────────────────────

  /// Payload for [clearActiveSpool]: `{"spool_id": null}`.
  ///
  /// PROVISIONAL — code-read only, NOT live-tested: Moonraker reads the key
  /// with `get_int("spool_id", None)` and calls `set_active_spool(None)`,
  /// so an explicit null (or, equivalently, `{}`) clears. Static + visible
  /// for testing without touching live user state.
  static Map<String, dynamic> clearPayload() => {'spool_id': null};

  /// Build the Spoolman-side body for `PATCH /v1/spool/{id}` ([updateSpool]):
  /// snake_case keys for ONLY the non-null fields, so untouched attributes
  /// are never overwritten server-side. Static + visible for testing without
  /// touching live user state.
  ///
  /// PROVISIONAL — OpenAPI-authoritative, NOT live-tested (same convention
  /// as [clearPayload]).
  static Map<String, dynamic> spoolUpdateBody({
    double? remainingWeight,
    double? usedWeight,
    String? location,
    String? lotNr,
    String? comment,
    bool? archived,
    int? filamentId,
    double? price,
    double? initialWeight,
    double? spoolWeight,
  }) {
    final body = <String, dynamic>{};
    if (remainingWeight != null) body['remaining_weight'] = remainingWeight;
    if (usedWeight != null) body['used_weight'] = usedWeight;
    if (location != null) body['location'] = location;
    if (lotNr != null) body['lot_nr'] = lotNr;
    if (comment != null) body['comment'] = comment;
    if (archived != null) body['archived'] = archived;
    if (filamentId != null) body['filament_id'] = filamentId;
    if (price != null) body['price'] = price;
    if (initialWeight != null) body['initial_weight'] = initialWeight;
    if (spoolWeight != null) body['spool_weight'] = spoolWeight;
    return body;
  }

  /// Build the Spoolman-side body for `POST /v1/spool` ([createSpool]):
  /// `filament_id` always present, every other snake_case key only when
  /// non-null. Static + visible for testing without touching live user
  /// state.
  ///
  /// PROVISIONAL — OpenAPI-authoritative, NOT live-tested (same convention
  /// as [clearPayload]).
  static Map<String, dynamic> spoolCreateBody({
    required int filamentId,
    double? initialWeight,
    double? remainingWeight,
    double? spoolWeight,
    String? location,
    String? lotNr,
    String? comment,
    double? price,
  }) {
    final body = <String, dynamic>{'filament_id': filamentId};
    if (initialWeight != null) body['initial_weight'] = initialWeight;
    if (remainingWeight != null) body['remaining_weight'] = remainingWeight;
    if (spoolWeight != null) body['spool_weight'] = spoolWeight;
    if (location != null) body['location'] = location;
    if (lotNr != null) body['lot_nr'] = lotNr;
    if (comment != null) body['comment'] = comment;
    if (price != null) body['price'] = price;
    return body;
  }

  /// Field-length caps from the Spoolman OpenAPI (`maxLength`), enforced by
  /// [validateSpoolField]. Static + visible for testing.
  static const int spoolLocationMaxLength = 64;
  static const int spoolLotNrMaxLength = 64;
  static const int spoolCommentMaxLength = 1024;

  /// UI-readable validation errors: plain English consts (the Phase 2 sheet
  /// hardcodes matching copy meanwhile — no Flutter toolchain here to run
  /// gen-l10n; TODO(l10n) once that exists). Returned by
  /// [validateSpoolField]; null means valid.
  static const String spoolWeightError = 'Enter 0 or more';
  static const String spoolShortTextError = 'Keep to 64 characters or fewer';
  static const String spoolCommentError = 'Keep to 1024 characters or fewer';

  /// Validate one spool form field. [field] accepts camelCase or snake_case
  /// (`remainingWeight`/`remaining_weight`, `usedWeight`, `initialWeight`,
  /// `spoolWeight`, `price`, `location`, `lotNr`/`lot_nr`, `comment`).
  /// [value] is the raw form value: a num or its text (empty/null = field
  /// left blank = valid, every Phase 2 field is optional except the
  /// filament picker, which has no free text to validate). Returns a
  /// [spoolWeightError]/[spoolShortTextError]/[spoolCommentError] const on
  /// violation, null when valid or the field is unknown. Never throws.
  /// Static + visible for testing without a live printer.
  ///
  /// Rules: weights (and price) must parse to a finite number >= 0;
  /// location/lotNr <= 64 chars; comment <= 1024 chars (per OpenAPI
  /// maxLength).
  static String? validateSpoolField(String field, Object? value) {
    switch (field.trim().toLowerCase().replaceAll('_', '')) {
      case 'remainingweight':
      case 'usedweight':
      case 'initialweight':
      case 'spoolweight':
      case 'price':
        return _validateSpoolWeight(value);
      case 'location':
        return _validateSpoolLength(
            value, spoolLocationMaxLength, spoolShortTextError);
      case 'lotnr':
        return _validateSpoolLength(
            value, spoolLotNrMaxLength, spoolShortTextError);
      case 'comment':
        return _validateSpoolLength(
            value, spoolCommentMaxLength, spoolCommentError);
      default:
        return null;
    }
  }

  /// Weight rule behind [validateSpoolField]: null/blank = valid (optional
  /// field); otherwise the value must be a finite number >= 0. Never throws.
  static String? _validateSpoolWeight(Object? value) {
    if (value == null) return null;
    if (value is String) {
      final text = value.trim();
      if (text.isEmpty) return null;
      final parsed = double.tryParse(text);
      if (parsed == null || !parsed.isFinite || parsed < 0) {
        return spoolWeightError;
      }
      return null;
    }
    if (value is num) {
      final v = value.toDouble();
      if (!v.isFinite || v < 0) return spoolWeightError;
      return null;
    }
    return spoolWeightError;
  }

  /// Length rule behind [validateSpoolField]: null = valid; non-strings are
  /// stringified. Never throws.
  static String? _validateSpoolLength(Object? value, int max, String error) {
    if (value == null) return null;
    final text = value is String ? value : '$value';
    return text.length <= max ? null : error;
  }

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

  /// Strip the Moonraker proxy envelope once, centrally: parse [body] and
  /// return the `result` value (bare Spoolman JSON — a List for the spool
  /// list, a Map for one spool). Returns null on any shape mismatch (so the
  /// caller tries the next path). Never throws. Static + visible for testing
  /// without a live printer.
  static dynamic unwrapProxyEnvelope(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) return null;
      if (!decoded.containsKey('result')) return null;
      return decoded['result'];
    } catch (_) {
      return null;
    }
  }

  /// Parse the UNWRAPPED spool-list result (a List of bare Spoolman objects,
  /// as returned by [proxyJson]) into spools. Returns null when [result] is
  /// not a List (so the caller tries the next path), an empty list when the
  /// printer simply has no spools. Items that are not objects are skipped;
  /// an item without an `id` parses to `id: -1` (see [Spool.fromJson]) and is
  /// dropped here. Static + visible for testing without a live printer.
  static List<Spool>? parseSpoolListResult(dynamic result) {
    if (result is! List) return null;
    try {
      return result
          .whereType<Map<String, dynamic>>()
          .map(Spool.fromJson)
          .where((s) => s.id >= 0)
          .toList();
    } catch (_) {
      return null;
    }
  }

  /// Parse a spool-list response body: either `{"result": [...]}` or a bare
  /// `[...]`. Kept for tolerance/tests: unwraps the envelope (when present)
  /// then delegates to [parseSpoolListResult]. Returns null on any shape
  /// mismatch (so the caller tries the next path), an empty list when the
  /// printer simply has no spools. Static + visible for testing without a
  /// live printer.
  static List<Spool>? parseSpoolListBody(String body) {
    try {
      final decoded = jsonDecode(body);
      final dynamic result;
      if (decoded is Map<String, dynamic> && decoded['result'] is List) {
        result = decoded['result'];
      } else if (decoded is List) {
        result = decoded;
      } else {
        return null;
      }
      return parseSpoolListResult(result);
    } catch (_) {
      return null;
    }
  }

  /// Parse the UNWRAPPED single-spool result (a bare Spoolman object, as
  /// returned by [proxyJson]) into a spool. Null when [result] is not a Map
  /// or the id gate fails. Never throws. Static + visible for testing
  /// without a live printer.
  static Spool? parseSpoolResult(dynamic result) {
    try {
      if (result is! Map<String, dynamic>) return null;
      final spool = Spool.fromJson(result);
      return spool.id >= 0 ? spool : null;
    } catch (_) {
      return null;
    }
  }

  /// Parse the UNWRAPPED filament-list result (a List of bare Spoolman
  /// objects, as returned by [proxyJson]) into filaments. Returns null when
  /// [result] is not a List (so the caller tries the next path), an empty
  /// list when Spoolman simply has no filaments. Entries that are not
  /// objects or that fail [SpoolFilament.fromJson] are skipped
  /// (best-effort). Never throws. Static + visible for testing without a
  /// live printer.
  static List<SpoolFilament>? parseFilamentListResult(dynamic result) {
    if (result is! List) return null;
    final out = <SpoolFilament>[];
    for (final item in result) {
      if (item is! Map<String, dynamic>) continue;
      try {
        out.add(SpoolFilament.fromJson(item));
      } catch (_) {
        continue;
      }
    }
    return out;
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
