/// Spoolman spool models (Phase 1 — view + select).
///
/// All shapes here are ASSUMED (Phase 0 live-instance verification is still
/// pending — see the header comment in `services/spoolman_service.dart`).
/// Every field read is defensive (`as String? ?? fallback`), so a shape
/// mismatch degrades to empty/blank values rather than a throw; pinning the
/// real JSON means touching only the `fromJson` factories below.
///
/// Kept free of Flutter imports so the parsing stays unit-testable, mirroring
/// `models/print_history.dart`.
library;

/// The vendor nested under a spool's filament (`filament.vendor.name`).
class SpoolVendor {
  final String name;

  const SpoolVendor({required this.name});

  factory SpoolVendor.fromJson(Map<String, dynamic> j) => SpoolVendor(
        name: (j['name'] as String?) ?? '',
      );
}

/// The filament nested under a spool (`spool.filament`), and one entry of
/// the `GET /v1/filament` catalogue (see `SpoolmanService.listFilaments`).
class SpoolFilament {
  /// Spoolman filament id (-1 when absent): the Phase 2 sheet needs this to
  /// map a picked catalogue entry back to `filament_id` on create/update.
  final int id;

  final String name;
  final String material;
  final SpoolVendor? vendor;

  /// Nominal diameter in mm (e.g. 1.75), when Spoolman reports it.
  final double? diameter;

  /// Density in g/cm³, when Spoolman reports it.
  final double? density;

  /// Spool colours as hex strings. Spoolman v1 uses a `color`/`colors`
  /// spelling that varies by version, so both a list and a single string
  /// are accepted (see [_stringList]).
  final List<String> colors;

  const SpoolFilament({
    this.id = -1,
    required this.name,
    required this.material,
    this.vendor,
    this.diameter,
    this.density,
    this.colors = const [],
  });

  factory SpoolFilament.fromJson(Map<String, dynamic> j) {
    final vendorJson = j['vendor'];
    return SpoolFilament(
      id: (j['id'] as num?)?.toInt() ?? -1,
      name: (j['name'] as String?) ?? '',
      material: (j['material'] as String?) ?? '',
      vendor: vendorJson is Map<String, dynamic>
          ? SpoolVendor.fromJson(vendorJson)
          : null,
      diameter: (j['diameter'] as num?)?.toDouble(),
      density: (j['density'] as num?)?.toDouble(),
      colors: _stringList(j['colors'] ?? j['color'] ?? j['color_hex']),
    );
  }
}

/// One Spoolman spool, as served through Moonraker's
/// `/server/spoolman/proxy?path=spool…` passthrough.
class Spool {
  final int id;
  final SpoolFilament? filament;

  /// Remaining filament in grams, when Spoolman reports it.
  final double? remainingWeight;

  /// Used filament in grams, when Spoolman reports it.
  final double? usedWeight;

  final String location;
  final String lotNr;
  final String comment;
  final bool archived;

  const Spool({
    required this.id,
    this.filament,
    this.remainingWeight,
    this.usedWeight,
    this.location = '',
    this.lotNr = '',
    this.comment = '',
    this.archived = false,
  });

  factory Spool.fromJson(Map<String, dynamic> j) {
    final filamentJson = j['filament'];
    return Spool(
      id: (j['id'] as num?)?.toInt() ?? -1,
      filament: filamentJson is Map<String, dynamic>
          ? SpoolFilament.fromJson(filamentJson)
          : null,
      remainingWeight: (j['remaining_weight'] as num?)?.toDouble(),
      usedWeight: (j['used_weight'] as num?)?.toDouble(),
      location: (j['location'] as String?) ?? '',
      lotNr: (j['lot_nr'] as String?) ?? '',
      comment: (j['comment'] as String?) ?? '',
      archived: (j['archived'] as bool?) ?? false,
    );
  }

  /// Display name for list rows: the filament name, falling back to the
  /// spool id when the filament block is missing.
  String get displayName =>
      (filament?.name.isNotEmpty ?? false) ? filament!.name : 'Spool #$id';

  /// Vendor name for list rows, or '' when unknown.
  String get vendorName => filament?.vendor?.name ?? '';
}

/// Parse a scanned spool-QR payload into a Spoolman spool id.
///
/// Spoolman label QR content varies by template, so this is liberal:
/// a bare integer (`"42"`, whitespace tolerated) or a URL (or any string)
/// whose path ends in `/spool/<id>` (e.g.
/// `https://spoolman.example/spool/8`, trailing slash / query tolerated).
/// Returns null when nothing parses. Never throws.
int? parseScannedSpoolId(String raw) {
  try {
    final t = raw.trim();
    if (t.isEmpty) return null;
    if (RegExp(r'^\d+$').hasMatch(t)) return int.tryParse(t);
    final m = RegExp(r'/spool/(\d+)', caseSensitive: false).firstMatch(t);
    if (m != null) return int.tryParse(m.group(1)!);
    return null;
  } catch (_) {
    return null;
  }
}

/// Accept a JSON list of strings, a single string, or Spoolman v0.27's
/// bare-hex `color_hex` (e.g. "615E5E"); anything else is [].
List<String> _stringList(dynamic raw) {
  if (raw is List) return raw.whereType<String>().toList();
  if (raw is String && raw.isNotEmpty) return [raw];
  return const [];
}
