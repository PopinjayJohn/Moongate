import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../../models/printer_config.dart';
import '../../models/spool.dart';
import '../../services/spoolman_service.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/qr_scanner_sheet.dart';
import 'spool_edit_sheet.dart';

/// The per-printer spool sheet (Phase 2 — view + select + edit + create;
/// Phase 3 — QR scan-to-spool via the shared scanner in
/// `widgets/qr_scanner_sheet.dart` + filament reassignment in the edit
/// sheet): Spoolman's spools for this printer, driven through Moonraker's
/// `[spoolman]` endpoints. Opened from the spool button on a dashboard tile
/// ([TileSpoolButton]). Shows the active spool card on top (filament, vendor,
/// material, remaining weight, location), then a searchable/filterable spool
/// list: tap selects (with confirm), a pencil edits one spool in place
/// ([showSpoolEditSheet]), a clear action drops the active spool, and the
/// header "+" creates one via a filament picker + detail form
/// ([showSpoolCreateFlow], with a "set active" offer on success). Archived
/// spools stay hidden behind a toggle.
///
/// Structure mirrors the print-queue sheet (`queue_overlay.dart`): bottom
/// sheet, SafeArea + keyboard padding, loading/error/empty states, and
/// pull-to-refresh over the list.
Future<void> showSpoolSheet(BuildContext context, PrinterConfig printer) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) => _SpoolSheet(printer: printer),
  );
}

class _SpoolSheet extends StatefulWidget {
  final PrinterConfig printer;

  const _SpoolSheet({required this.printer});

  @override
  State<_SpoolSheet> createState() => _SpoolSheetState();
}

class _SpoolSheetState extends State<_SpoolSheet> {
  late final SpoolmanService _service;
  final TextEditingController _searchCtl = TextEditingController();

  List<Spool> _spools = const [];
  int? _activeId;
  Spool? _activeSpool;
  bool _loading = true;
  bool _error = false;
  bool _busy = false;
  int? _busyId;

  String _query = '';
  String? _location;
  String? _material;
  bool _showArchived = false;

  @override
  void initState() {
    super.initState();
    _service = SpoolmanService(widget.printer);
    _load();
  }

  @override
  void dispose() {
    _searchCtl.dispose();
    super.dispose();
  }

  /// One refresh: the active spool id plus the whole list (archived included —
  /// the archive toggle filters client-side so it flips instantly). The active
  /// spool resolves from the list when present, via detail fetch otherwise
  /// (an archived active spool may not be listed when the toggle is off).
  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = false;
    });
    try {
      final activeId = await _service.getActiveSpoolId();
      final spools = await _service.listSpools(includeArchived: true);
      if (spools == null) {
        // List fetch failed while the id fetch succeeded (or both failed):
        // surface the error state rather than an empty list.
        if (!mounted) return;
        setState(() {
          _loading = false;
          _error = true;
        });
        return;
      }
      Spool? active;
      if (activeId != null) {
        active = _byId(spools, activeId) ?? await _service.getSpool(activeId);
      }
      if (!mounted) return;
      setState(() {
        _loading = false;
        _activeId = activeId;
        _activeSpool = active;
        _spools = spools;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = true;
      });
    }
  }

  static Spool? _byId(List<Spool> spools, int id) {
    for (final s in spools) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// Spools after the archive toggle + location/material chips + search text.
  /// Search matches filament name, vendor, material and location.
  List<Spool> get _visible {
    var list = _spools;
    if (!_showArchived) {
      list = list.where((s) => !s.archived).toList();
    }
    final loc = _location;
    if (loc != null) list = list.where((s) => s.location == loc).toList();
    final mat = _material;
    if (mat != null) {
      list = list.where((s) => (s.filament?.material ?? '') == mat).toList();
    }
    final q = _query.trim().toLowerCase();
    if (q.isNotEmpty) {
      list = list.where((s) {
        final hay =
            '${s.displayName} ${s.vendorName} ${s.filament?.material ?? ''} ${s.location}'
                .toLowerCase();
        return hay.contains(q);
      }).toList();
    }
    return list.toList()..sort((a, b) => a.id.compareTo(b.id));
  }

  List<String> get _locations {
    final set = <String>{};
    for (final s in _spools) {
      if (_showArchived || !s.archived) {
        if (s.location.isNotEmpty) set.add(s.location);
      }
    }
    final out = set.toList()..sort();
    return out;
  }

  List<String> get _materials {
    final set = <String>{};
    for (final s in _spools) {
      if (_showArchived || !s.archived) {
        final m = s.filament?.material ?? '';
        if (m.isNotEmpty) set.add(m);
      }
    }
    final out = set.toList()..sort();
    return out;
  }

  Future<void> _select(Spool s) async {
    if (_busy || s.id == _activeId) return;
    // No generated getters yet (no Flutter toolchain here to run gen-l10n):
    // hardcoded English meanwhile.
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Use this spool?'),
        content: Text(s.displayName),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(AppLocalizations.of(ctx).commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Select'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _busy = true;
      _busyId = s.id;
    });
    final done = await _service.setActiveSpool(s.id);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _busyId = null;
    });
    if (done) {
      await _load();
      if (!mounted) return;
      // No generated getter yet (no Flutter toolchain here to run gen-l10n):
      // hardcoded English meanwhile.
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Spool selected')),
      );
    } else if (mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).queueFailed)),
      );
    }
  }

  Future<void> _clear(AppLocalizations l) async {
    if (_busy || _activeId == null) return;
    // No generated getters yet (no Flutter toolchain here to run gen-l10n):
    // hardcoded English meanwhile.
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear active spool?'),
        content: Text(_activeSpool?.displayName ?? ''),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(AppLocalizations.of(ctx).commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(AppLocalizations.of(ctx).lightingClear),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    final done = await _service.clearActiveSpool();
    if (!mounted) return;
    setState(() => _busy = false);
    if (done) {
      await _load();
      if (!mounted) return;
      // No generated getter yet (no Flutter toolchain here to run gen-l10n):
      // hardcoded English meanwhile.
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Active spool cleared')),
      );
    } else if (mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(l.queueFailed)),
      );
    }
  }

  /// Pencil action: edit one spool in place. The sheet itself surfaces
  /// validation and save failures; a true answer means refresh + toast here.
  Future<void> _openEdit(Spool s) async {
    if (_busy) return;
    final saved = await showSpoolEditSheet(context, _service, s);
    if (saved != true || !mounted) return;
    await _load();
    if (!mounted) return;
    // No generated getter yet (no Flutter toolchain here to run gen-l10n):
    // hardcoded English meanwhile.
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('Spool saved')),
    );
  }

  /// Scan action (header QR button): scan -> [parseScannedSpoolId] ->
  /// [SpoolmanService.getSpool] -> confirm dialog with the filament summary
  /// + Set-active action; an unparseable payload or an unknown id surfaces
  /// a sheet-local error (SnackBar, hardcoded English until gen-l10n is
  /// available — see the TODO(l10n) convention note at [_fmtWeight]).
  Future<void> _scan() async {
    if (_busy || _loading) return;
    final raw = await showQrScannerSheet(context);
    if (raw == null || raw.isEmpty || !mounted) return;
    final id = parseScannedSpoolId(raw);
    if (id == null) {
      // TODO(l10n): add a real `spoolScanUnparseable` key once gen-l10n is
      // available on a dev machine; hardcoded English meanwhile.
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
            content: Text('Could not read a spool id from that QR code.')),
      );
      return;
    }
    setState(() => _busy = true);
    Spool? found;
    try {
      found = await _service.getSpool(id);
    } catch (_) {
      found = null;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    if (found == null) {
      // TODO(l10n): add a real `spoolScanNotFound` key once gen-l10n is
      // available on a dev machine; hardcoded English meanwhile.
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('Spool #$id not found on this printer.')),
      );
      return;
    }
    final spool = found;
    if (spool.id == _activeId || !mounted) return;
    // TODO(l10n): add real `spoolUseTitle` / `spoolSetActive` keys once
    // gen-l10n is available on a dev machine; hardcoded English meanwhile
    // (mirrors [_select]).
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Use this spool?'),
        content: Text('${spool.displayName}\n${_rowSubtitle(spool)}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(AppLocalizations.of(ctx).commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Set active'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _busy = true;
      _busyId = spool.id;
    });
    final done = await _service.setActiveSpool(spool.id);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _busyId = null;
    });
    if (done) {
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Spool selected')),
      );
    } else if (mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).queueFailed)),
      );
    }
  }

  /// Header "+": filament picker + detail form, then offer to set the new
  /// spool active on success.
  Future<void> _create() async {
    if (_busy) return;
    final created = await showSpoolCreateFlow(context, _service);
    if (created == null || !mounted) return;
    await _load();
    if (!mounted) return;
    // No generated getter yet (no Flutter toolchain here to run gen-l10n):
    // hardcoded English meanwhile.
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('Spool created')),
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Set as active spool?'),
        content: Text(created.displayName),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(AppLocalizations.of(ctx).commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Set active'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _busy = true;
      _busyId = created.id;
    });
    final done = await _service.setActiveSpool(created.id);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _busyId = null;
    });
    if (done) {
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Spool selected')),
      );
    } else if (mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).queueFailed)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final hint = theme.textTheme.bodySmall?.copyWith(color: theme.hintColor);

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.85,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 8, 2),
                child: Row(
                  children: [
                    // No generated getter yet (no Flutter toolchain here to
                    // run gen-l10n): hardcoded English meanwhile.
                    Text('Spool', style: theme.textTheme.titleLarge),
                    const Spacer(),
                    FilterChip(
                      // No generated getter yet (no Flutter toolchain here to
                      // run gen-l10n): hardcoded English meanwhile.
                      label: const Text('Archived'),
                      selected: _showArchived,
                      visualDensity: VisualDensity.compact,
                      onSelected: (v) =>
                          setState(() => _showArchived = v),
                    ),
                    IconButton(
                      icon: const Icon(AppIcons.qr_code_scanner),
                      // No generated getter yet (no Flutter toolchain here to
                      // run gen-l10n): hardcoded English meanwhile.
                      tooltip: 'Scan spool QR',
                      onPressed: (_loading || _busy) ? null : _scan,
                    ),
                    IconButton(
                      icon: const Icon(AppIcons.add),
                      // No generated getter yet (no Flutter toolchain here to
                      // run gen-l10n): hardcoded English meanwhile.
                      tooltip: 'Add spool',
                      onPressed: (_loading || _busy) ? null : _create,
                    ),
                    IconButton(
                      icon: const Icon(AppIcons.refresh),
                      // No generated getter yet (no Flutter toolchain here to
                      // run gen-l10n): hardcoded English meanwhile.
                      tooltip: 'Refresh',
                      onPressed: (_loading || _busy) ? null : _load,
                    ),
                  ],
                ),
              ),
              if (_activeSpool != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  child: _ActiveSpoolCard(
                    spool: _activeSpool!,
                    busy: _busy,
                    onClear: () => _clear(l),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: TextField(
                  controller: _searchCtl,
                  decoration: InputDecoration(
                    isDense: true,
                    border: const OutlineInputBorder(),
                    hintText: l.lightingManualHint,
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(AppIcons.clear),
                            tooltip: l.lightingClear,
                            onPressed: () {
                              _searchCtl.clear();
                              setState(() => _query = '');
                            },
                          ),
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ),
              if (_locations.isNotEmpty || _materials.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_locations.isNotEmpty) ...[
                        // No generated getter yet (no Flutter toolchain here
                        // to run gen-l10n): hardcoded English meanwhile.
                        Text('Location', style: hint),
                        const SizedBox(height: 4),
                        _ChipRow(
                          options: _locations,
                          selected: _location,
                          onSelected: (v) =>
                              setState(() => _location = v),
                        ),
                      ],
                      if (_materials.isNotEmpty) ...[
                        if (_locations.isNotEmpty) const SizedBox(height: 6),
                        // No generated getter yet (no Flutter toolchain here
                        // to run gen-l10n): hardcoded English meanwhile.
                        Text('Material', style: hint),
                        const SizedBox(height: 4),
                        _ChipRow(
                          options: _materials,
                          selected: _material,
                          onSelected: (v) =>
                              setState(() => _material = v),
                        ),
                      ],
                    ],
                  ),
                ),
              Flexible(
                child: RefreshIndicator(
                  onRefresh: _load,
                  child: _body(context, l),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Loading / error / empty states mirror the queue sheet; the list itself
  /// is always a scroll view so pull-to-refresh works in every state.
  Widget _body(BuildContext context, AppLocalizations l) {
    final theme = Theme.of(context);
    const physics = AlwaysScrollableScrollPhysics();
    if (_loading && _spools.isEmpty) {
      // NOTE: not const — CircularProgressIndicator isn't const-constructible.
      return ListView(
        physics: physics,
        children: [
          Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Center(child: CircularProgressIndicator()),
          ),
        ],
      );
    }
    if (_error && _spools.isEmpty) {
      return ListView(
        physics: physics,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l.queueFailed,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.error)),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: _load,
                  child: Text(l.commonRetry),
                ),
              ],
            ),
          ),
        ],
      );
    }
    final visible = _visible;
    if (visible.isEmpty) {
      return ListView(
        physics: physics,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: Text(
              _query.trim().isNotEmpty ||
                      _location != null ||
                      _material != null
                  // Reused: the filter/search matched nothing.
                  ? l.lightingNoMatch
                  // No generated getter yet (no Flutter toolchain here to run
                  // gen-l10n): hardcoded English meanwhile.
                  : 'No spools found',
              style:
                  theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
            ),
          ),
        ],
      );
    }
    return ListView.builder(
      physics: physics,
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      itemCount: visible.length,
      itemBuilder: (context, i) {
        final s = visible[i];
        final selected = s.id == _activeId;
        final busyRow = _busy && _busyId == s.id;
        return ListTile(
          dense: true,
          selected: selected,
          selectedTileColor: theme.colorScheme.primary.withValues(alpha: 0.10),
          leading: _SpoolDot(colors: s.filament?.colors ?? const []),
          title: Text(s.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium
                  ?.copyWith(fontWeight: FontWeight.w500)),
          subtitle: Text(
            _rowSubtitle(s),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
          ),
          trailing: busyRow
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(AppIcons.edit),
                      // No generated getter yet (no Flutter toolchain here to
                      // run gen-l10n): hardcoded English meanwhile.
                      tooltip: 'Edit spool',
                      visualDensity: VisualDensity.compact,
                      onPressed: _busy ? null : () => _openEdit(s),
                    ),
                    if (selected)
                      Icon(AppIcons.check, color: theme.colorScheme.primary)
                    else
                      Icon(AppIcons.chevron_right, color: theme.hintColor),
                  ],
                ),
          onTap: (_busy || selected) ? null : () => _select(s),
        );
      },
    );
  }

  /// Two-line row summary: vendor + material, then location + remaining
  /// weight. Blank parts drop out rather than leaving stray separators.
  /// Weight wording is hardcoded until gen-l10n is available (no Flutter
  /// toolchain here): see the TODO(l10n) convention note at [_fmtWeight].
  String _rowSubtitle(Spool s) {
    final first = [
      s.vendorName,
      s.filament?.material ?? '',
    ].where((p) => p.isNotEmpty).join(' · ');
    final second = [
      s.location,
      _fmtWeight(s.remainingWeight),
    ].where((p) => p.isNotEmpty).join(' · ');
    if (first.isEmpty) return second;
    if (second.isEmpty) return first;
    return '$first\n$second';
  }
}

/// Horizontal option chips with an "All" reset: used for the location and
/// material filters. Option labels are Spoolman data, never translated.
class _ChipRow extends StatelessWidget {
  final List<String> options;
  final String? selected;
  final ValueChanged<String?> onSelected;

  const _ChipRow({
    required this.options,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: ChoiceChip(
              // No generated getter yet (no Flutter toolchain here to run
              // gen-l10n): hardcoded English meanwhile.
              label: const Text('All'),
              selected: selected == null,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => onSelected(null),
            ),
          ),
          for (final o in options)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ChoiceChip(
                label: Text(o),
                selected: selected == o,
                visualDensity: VisualDensity.compact,
                onSelected: (_) =>
                    onSelected(selected == o ? null : o),
              ),
            ),
        ],
      ),
    );
  }
}

/// The active spool card pinned above the list: filament name, vendor,
/// material, location and remaining weight, with a clear action.
class _ActiveSpoolCard extends StatelessWidget {
  final Spool spool;
  final bool busy;
  final VoidCallback onClear;

  const _ActiveSpoolCard({
    required this.spool,
    required this.busy,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l = AppLocalizations.of(context);
    final filament = spool.filament;
    final detail = [
      spool.vendorName,
      filament?.material ?? '',
    ].where((p) => p.isNotEmpty).join(' · ');
    final meta = [
      spool.location,
      _fmtWeight(spool.remainingWeight),
    ].where((p) => p.isNotEmpty).join(' · ');
    final subtitle = [
      if (detail.isNotEmpty) detail,
      if (meta.isNotEmpty) meta,
    ].join('\n');
    return Card(
      margin: EdgeInsets.zero,
      color: theme.colorScheme.primaryContainer.withValues(alpha: 0.45),
      child: ListTile(
        dense: true,
        leading: _SpoolDot(colors: filament?.colors ?? const []),
        title: Text(spool.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium
                ?.copyWith(fontWeight: FontWeight.w600)),
        subtitle: subtitle.isEmpty
            ? null
            : Text(subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.hintColor)),
        trailing: TextButton(
          onPressed: busy ? null : onClear,
          child: Text(l.lightingClear),
        ),
      ),
    );
  }
}

// TODO(l10n): add a real `spoolWeightGrams` key once gen-l10n is available on
// a dev machine (no Flutter toolchain here); hardcoded English meanwhile,
// following the notification_content_screen convention.
String _fmtWeight(double? grams) {
  if (grams == null) return '';
  return '${grams.toStringAsFixed(0)} g';
}

/// Filament colour dot for a row/card: the spool's first colour when it parses
/// as hex, else a neutral layers glyph. Defensive by design — a bad colour
/// string falls back to the icon, never a throw.
class _SpoolDot extends StatelessWidget {
  final List<String> colors;
  const _SpoolDot({required this.colors});

  static Color? _parse(String raw) {
    final h = raw.trim().replaceAll('#', '');
    if (h.length != 6 && h.length != 8) return null;
    final v = int.tryParse(h, radix: 16);
    if (v == null) return null;
    return Color(h.length == 6 ? 0xFF000000 | v : v);
  }

  @override
  Widget build(BuildContext context) {
    Color? fill;
    for (final c in colors) {
      fill = _parse(c);
      if (fill != null) break;
    }
    if (fill == null) {
      return Icon(AppIcons.layers_outlined,
          color: Theme.of(context).hintColor);
    }
    return Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        color: fill,
        shape: BoxShape.circle,
        border: Border.all(color: Theme.of(context).hintColor),
      ),
    );
  }
}

/// Entry point on the dashboard tile's action row: a spool icon button that
/// opens [showSpoolSheet]. Hides itself entirely when Moonraker has no
/// `[spoolman]` section — probed once per printer, then cached for the
/// session (static map, same idea as the tile's `_uiType` discovery cache),
/// so printers without Spoolman pay one failed probe per session, not one
/// per build.
class TileSpoolButton extends StatefulWidget {
  final PrinterConfig printer;
  const TileSpoolButton({super.key, required this.printer});

  @override
  State<TileSpoolButton> createState() => _TileSpoolButtonState();
}

class _TileSpoolButtonState extends State<TileSpoolButton> {
  static final Map<String, bool> _supportCache = {};
  bool? _supported;

  @override
  void initState() {
    super.initState();
    final cached = _supportCache[widget.printer.id];
    if (cached != null) {
      _supported = cached;
      return;
    }
    SpoolmanService(widget.printer).spoolSupported().then((v) {
      _supportCache[widget.printer.id] = v;
      if (mounted) setState(() => _supported = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_supported != true) return const SizedBox.shrink();
    final theme = Theme.of(context);
    // The leading gap lives inside the visible branch so a hidden (or
    // still-probing) button leaves no stray spacing in the action row.
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(width: 4),
        Tooltip(
          // No generated getter yet (no Flutter toolchain here to run
          // gen-l10n): hardcoded English meanwhile.
          message: 'Spool',
          child: InkWell(
            onTap: () => showSpoolSheet(context, widget.printer),
            borderRadius: BorderRadius.circular(6),
            child: Container(
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(6),
              ),
              padding: const EdgeInsets.all(6),
              child: Icon(
                AppIcons.layers_outlined,
                color: theme.colorScheme.primary,
                size: 20,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
