import 'package:flutter/material.dart';

import '../../models/spool.dart';
import '../../services/spoolman_service.dart';
import '../../widgets/app_icons.dart';

/// Phase 2 spool sheets: edit one spool, and create a spool (filament picker
/// first, then the detail form). Called from the spool list sheet
/// (`spool_overlay.dart`); the service methods below are the sibling's
/// contract — each call site is a single isolated expression so a signature
/// drift means touching one line, not the form logic:
///
/// - `updateSpool(id, {remainingWeight, usedWeight, location, lotNr, comment,
///   archived, filamentId, price, initialWeight, spoolWeight}) -> Future<bool>`
/// - `createSpool({required filamentId, initialWeight, remainingWeight,
///   spoolWeight, location, lotNr, comment, price}) -> Future<Spool?>`
/// - `listFilaments() -> Future<List<SpoolFilament>?>`
///
/// Validation here is inline (finite >= 0 weights, location/lot <= 64 chars,
/// comment <= 1024) so the sheets never depend on the sibling's validator
/// naming. All user-facing strings are hardcoded English until gen-l10n is
/// available on a dev machine (no Flutter toolchain here) — see the
/// TODO(l10n) notes, following the notification_content_screen convention.

// ── Edit ────────────────────────────────────────────────────────────────────

/// Edit [spool] (remaining weight, location, lot, comment, archived flag).
/// Returns true when the caller should refresh its list (a save went through).
Future<bool?> showSpoolEditSheet(
  BuildContext context,
  SpoolmanService service,
  Spool spool,
) {
  return showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) => _SpoolEditSheet(service: service, spool: spool),
  );
}

class _SpoolEditSheet extends StatefulWidget {
  final SpoolmanService service;
  final Spool spool;

  const _SpoolEditSheet({required this.service, required this.spool});

  @override
  State<_SpoolEditSheet> createState() => _SpoolEditSheetState();
}

class _SpoolEditSheetState extends State<_SpoolEditSheet> {
  late final TextEditingController _remainingCtl;
  late final TextEditingController _locationCtl;
  late final TextEditingController _lotCtl;
  late final TextEditingController _commentCtl;
  late bool _archived;

  String? _remainingErr;
  String? _locationErr;
  String? _lotErr;
  String? _commentErr;
  String? _formError;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final s = widget.spool;
    _remainingCtl =
        TextEditingController(text: s.remainingWeight?.toString() ?? '');
    _locationCtl = TextEditingController(text: s.location);
    _lotCtl = TextEditingController(text: s.lotNr);
    _commentCtl = TextEditingController(text: s.comment);
    _archived = s.archived;
  }

  @override
  void dispose() {
    _remainingCtl.dispose();
    _locationCtl.dispose();
    _lotCtl.dispose();
    _commentCtl.dispose();
    super.dispose();
  }

  /// Save: validate inline, then send ONLY the fields that changed (every
  /// other arg stays null so the sibling's PATCH body omits it). Failure
  /// stays on the sheet as [_formError] — never a silent close.
  Future<void> _save() async {
    if (_saving) return;
    final rErr = _weightError(_remainingCtl.text, required: true);
    final lErr = _limitedError(_locationCtl.text, 64);
    final lotErr = _limitedError(_lotCtl.text, 64);
    final cErr = _limitedError(_commentCtl.text, 1024);
    setState(() {
      _remainingErr = rErr;
      _locationErr = lErr;
      _lotErr = lotErr;
      _commentErr = cErr;
      _formError = null;
    });
    if (rErr != null || lErr != null || lotErr != null || cErr != null) return;

    final s = widget.spool;
    final remaining = double.parse(_remainingCtl.text.trim());
    final location = _locationCtl.text.trim();
    final lot = _lotCtl.text.trim();
    final comment = _commentCtl.text.trim();
    final remainingChanged = remaining != s.remainingWeight;
    final locationChanged = location != s.location;
    final lotChanged = lot != s.lotNr;
    final commentChanged = comment != s.comment;
    final archivedChanged = _archived != s.archived;
    if (!remainingChanged &&
        !locationChanged &&
        !lotChanged &&
        !commentChanged &&
        !archivedChanged) {
      Navigator.pop(context, false);
      return;
    }

    setState(() => _saving = true);
    bool ok = false;
    try {
      // Sibling contract — single call site for updateSpool.
      ok = await widget.service.updateSpool(
        s.id,
        remainingWeight: remainingChanged ? remaining : null,
        location: locationChanged ? location : null,
        lotNr: lotChanged ? lot : null,
        comment: commentChanged ? comment : null,
        archived: archivedChanged ? _archived : null,
      );
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) {
      Navigator.pop(context, true);
    } else {
      // TODO(l10n): add a real `spoolSaveFailed` key once gen-l10n is
      // available on a dev machine; hardcoded English meanwhile.
      setState(() => _formError = 'Could not save changes. Try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // TODO(l10n): add a real `spoolEditTitle` key once gen-l10n is
              // available on a dev machine; hardcoded English meanwhile.
              Text('Edit spool', style: theme.textTheme.titleLarge),
              const SizedBox(height: 4),
              Text(
                widget.spool.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _remainingCtl,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                enabled: !_saving,
                decoration: InputDecoration(
                  // TODO(l10n): `spoolRemainingWeight` key; hardcoded meanwhile.
                  labelText: 'Remaining weight (g)',
                  border: const OutlineInputBorder(),
                  isDense: true,
                  errorText: _remainingErr,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                // TODO(l10n): `spoolWeightNote` key; hardcoded meanwhile.
                // Spoolman decrements remaining weight itself while printing,
                // so this field is for corrections only.
                'Spoolman tracks usage during prints automatically — '
                'only change this to correct it.',
                style:
                    theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _locationCtl,
                enabled: !_saving,
                decoration: InputDecoration(
                  // TODO(l10n): `spoolLocation` key; hardcoded meanwhile.
                  labelText: 'Location',
                  border: const OutlineInputBorder(),
                  isDense: true,
                  errorText: _locationErr,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _lotCtl,
                enabled: !_saving,
                decoration: InputDecoration(
                  // TODO(l10n): `spoolLot` key; hardcoded meanwhile.
                  labelText: 'Lot / batch number',
                  border: const OutlineInputBorder(),
                  isDense: true,
                  errorText: _lotErr,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _commentCtl,
                enabled: !_saving,
                maxLines: 3,
                minLines: 1,
                decoration: InputDecoration(
                  // TODO(l10n): `spoolComment` key; hardcoded meanwhile.
                  labelText: 'Comment',
                  border: const OutlineInputBorder(),
                  isDense: true,
                  errorText: _commentErr,
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                // TODO(l10n): `spoolArchived` key; hardcoded meanwhile.
                title: const Text('Archived'),
                value: _archived,
                onChanged: _saving
                    ? null
                    : (v) => setState(() => _archived = v),
              ),
              if (_formError != null) ...[
                Text(_formError!,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.error)),
                const SizedBox(height: 8),
              ],
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _saving ? null : _save,
                  // TODO(l10n): reuse the common `save` key; hardcoded meanwhile.
                  child: _saving
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Save'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Create ──────────────────────────────────────────────────────────────────

/// Create flow: filament picker first, then the detail form. Returns the
/// created [Spool] (so the caller can offer "set active") or null when the
/// user backs out / creation failed.
Future<Spool?> showSpoolCreateFlow(
  BuildContext context,
  SpoolmanService service,
) {
  return showModalBottomSheet<Spool>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) => _SpoolCreateSheet(service: service),
  );
}

class _SpoolCreateSheet extends StatefulWidget {
  final SpoolmanService service;

  const _SpoolCreateSheet({required this.service});

  @override
  State<_SpoolCreateSheet> createState() => _SpoolCreateSheetState();
}

class _SpoolCreateSheetState extends State<_SpoolCreateSheet> {
  /// 0 = filament picker, 1 = detail form.
  int _step = 0;

  List<SpoolFilament>? _filaments;
  bool _loadingFilaments = true;
  bool _filamentsError = false;
  String _query = '';
  final TextEditingController _searchCtl = TextEditingController();

  SpoolFilament? _picked;

  final TextEditingController _initialCtl = TextEditingController();
  final TextEditingController _remainingCtl = TextEditingController();
  final TextEditingController _spoolWeightCtl = TextEditingController();
  final TextEditingController _locationCtl = TextEditingController();
  final TextEditingController _lotCtl = TextEditingController();
  final TextEditingController _commentCtl = TextEditingController();
  final TextEditingController _priceCtl = TextEditingController();
  bool _remainingTouched = false;

  String? _initialErr;
  String? _remainingErr;
  String? _spoolWeightErr;
  String? _locationErr;
  String? _lotErr;
  String? _commentErr;
  String? _priceErr;
  String? _formError;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _loadFilaments();
  }

  @override
  void dispose() {
    _searchCtl.dispose();
    _initialCtl.dispose();
    _remainingCtl.dispose();
    _spoolWeightCtl.dispose();
    _locationCtl.dispose();
    _lotCtl.dispose();
    _commentCtl.dispose();
    _priceCtl.dispose();
    super.dispose();
  }

  Future<void> _loadFilaments() async {
    setState(() {
      _loadingFilaments = true;
      _filamentsError = false;
    });
    try {
      // Sibling contract — single call site for listFilaments.
      final filaments = await widget.service.listFilaments();
      if (!mounted) return;
      setState(() {
        _loadingFilaments = false;
        if (filaments == null) {
          _filamentsError = true;
        } else {
          _filaments = filaments;
        }
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingFilaments = false;
        _filamentsError = true;
      });
    }
  }

  List<SpoolFilament> get _visibleFilaments {
    final all = _filaments ?? const <SpoolFilament>[];
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return all;
    return all.where((f) {
      final hay =
          '${f.name} ${f.vendor?.name ?? ''} ${f.material}'.toLowerCase();
      return hay.contains(q);
    }).toList();
  }

  void _pick(SpoolFilament f) {
    setState(() {
      _picked = f;
      _step = 1;
      _formError = null;
    });
  }

  /// Remaining weight defaults to the initial weight: mirror it until the
  /// user types their own value.
  void _onInitialChanged(String v) {
    if (!_remainingTouched) {
      _remainingCtl.text = v;
    }
  }

  Future<void> _create() async {
    if (_saving || _picked == null) return;
    final iErr = _weightError(_initialCtl.text, required: true);
    final rErr = _weightError(_remainingCtl.text, required: false);
    final sErr = _weightError(_spoolWeightCtl.text, required: false);
    final lErr = _limitedError(_locationCtl.text, 64);
    final lotErr = _limitedError(_lotCtl.text, 64);
    final cErr = _limitedError(_commentCtl.text, 1024);
    final pErr = _weightError(_priceCtl.text, required: false);
    setState(() {
      _initialErr = iErr;
      _remainingErr = rErr;
      _spoolWeightErr = sErr;
      _locationErr = lErr;
      _lotErr = lotErr;
      _commentErr = cErr;
      _priceErr = pErr;
      _formError = null;
    });
    if (iErr != null ||
        rErr != null ||
        sErr != null ||
        lErr != null ||
        lotErr != null ||
        cErr != null ||
        pErr != null) {
      return;
    }
    final filamentId = _filamentId(_picked!);
    if (filamentId == null) {
      // TODO(l10n): `spoolFilamentIdMissing` key; hardcoded meanwhile.
      setState(() => _formError = 'This filament has no id — pick another.');
      return;
    }
    final initial = double.parse(_initialCtl.text.trim());
    final remainingRaw = _remainingCtl.text.trim();
    final spoolRaw = _spoolWeightCtl.text.trim();
    final priceRaw = _priceCtl.text.trim();
    final location = _locationCtl.text.trim();
    final lot = _lotCtl.text.trim();
    final comment = _commentCtl.text.trim();

    setState(() => _saving = true);
    Spool? created;
    try {
      // Sibling contract — single call site for createSpool.
      created = await widget.service.createSpool(
        filamentId: filamentId,
        initialWeight: initial,
        remainingWeight:
            remainingRaw.isEmpty ? initial : double.parse(remainingRaw),
        spoolWeight: spoolRaw.isEmpty ? null : double.parse(spoolRaw),
        location: location.isEmpty ? null : location,
        lotNr: lot.isEmpty ? null : lot,
        comment: comment.isEmpty ? null : comment,
        price: priceRaw.isEmpty ? null : double.parse(priceRaw),
      );
    } catch (_) {
      created = null;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (created != null) {
      Navigator.pop(context, created);
    } else {
      // TODO(l10n): add a real `spoolCreateFailed` key once gen-l10n is
      // available on a dev machine; hardcoded English meanwhile.
      setState(() => _formError = 'Could not create the spool. Try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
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
                    if (_step == 1)
                      IconButton(
                        icon: const Icon(Icons.arrow_back),
                        // TODO(l10n): reuse common `back`; hardcoded meanwhile.
                        tooltip: 'Back',
                        onPressed: _saving
                            ? null
                            : () => setState(() => _step = 0),
                      ),
                    // TODO(l10n): `spoolCreateTitle` / `spoolPickFilament`
                    // keys; hardcoded meanwhile.
                    Text(_step == 0 ? 'Pick filament' : 'New spool',
                        style: theme.textTheme.titleLarge),
                    const Spacer(),
                    if (_step == 1 && _picked != null)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Text(
                          _picked!.name.isNotEmpty
                              ? _picked!.name
                              : 'Filament',
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: theme.hintColor),
                        ),
                      ),
                  ],
                ),
              ),
              Flexible(
                child: _step == 0 ? _pickerBody(theme) : _formBody(theme),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _pickerBody(ThemeData theme) {
    const physics = AlwaysScrollableScrollPhysics();
    if (_loadingFilaments) {
      return const ListView(
        physics: physics,
        shrinkWrap: true,
        children: [
          Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Center(child: CircularProgressIndicator()),
          ),
        ],
      );
    }
    if (_filamentsError) {
      return ListView(
        physics: physics,
        shrinkWrap: true,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  // TODO(l10n): `spoolFilamentsFailed` key; hardcoded meanwhile.
                  'Could not load filaments.',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.error),
                ),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: _loadFilaments,
                  // TODO(l10n): reuse common `retry`; hardcoded meanwhile.
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        ],
      );
    }
    final visible = _visibleFilaments;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
          child: TextField(
            controller: _searchCtl,
            decoration: InputDecoration(
              isDense: true,
              border: const OutlineInputBorder(),
              // TODO(l10n): `spoolSearchFilaments` key; hardcoded meanwhile.
              hintText: 'Search filaments',
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(AppIcons.clear),
                      onPressed: () {
                        _searchCtl.clear();
                        setState(() => _query = '');
                      },
                    ),
            ),
            onChanged: (v) => setState(() => _query = v),
          ),
        ),
        Flexible(
          child: visible.isEmpty
              ? ListView(
                  physics: physics,
                  shrinkWrap: true,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                      child: Text(
                        // TODO(l10n): `spoolNoFilaments` key; hardcoded meanwhile.
                        'No filaments found',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: theme.hintColor),
                      ),
                    ),
                  ],
                )
              : ListView.builder(
                  physics: physics,
                  shrinkWrap: true,
                  padding: EdgeInsets.zero,
                  itemCount: visible.length,
                  itemBuilder: (context, i) {
                    final f = visible[i];
                    final detail = [
                      f.vendor?.name ?? '',
                      f.material,
                      _fmtDiameter(f.diameter),
                    ].where((p) => p.isNotEmpty).join(' · ');
                    return ListTile(
                      dense: true,
                      leading: _ColorDot(colors: f.colors),
                      title: Text(
                        f.name.isNotEmpty ? f.name : 'Filament',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium
                            ?.copyWith(fontWeight: FontWeight.w500),
                      ),
                      subtitle: detail.isEmpty
                          ? null
                          : Text(detail,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall
                                  ?.copyWith(color: theme.hintColor)),
                      trailing: Icon(AppIcons.chevron_right,
                          color: theme.hintColor),
                      onTap: () => _pick(f),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _formBody(ThemeData theme) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _initialCtl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            enabled: !_saving,
            onChanged: _onInitialChanged,
            decoration: InputDecoration(
              // TODO(l10n): `spoolInitialWeight` key; hardcoded meanwhile.
              labelText: 'Initial weight (g)',
              border: const OutlineInputBorder(),
              isDense: true,
              errorText: _initialErr,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _remainingCtl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            enabled: !_saving,
            onChanged: (_) => _remainingTouched = true,
            decoration: InputDecoration(
              // TODO(l10n): `spoolRemainingWeight` key; hardcoded meanwhile.
              labelText: 'Remaining weight (g)',
              border: const OutlineInputBorder(),
              isDense: true,
              errorText: _remainingErr,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            // TODO(l10n): `spoolRemainingDefaults` key; hardcoded meanwhile.
            'Defaults to the initial weight when left as-is.',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _spoolWeightCtl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            enabled: !_saving,
            decoration: InputDecoration(
              // TODO(l10n): `spoolEmptyWeight` key; hardcoded meanwhile.
              labelText: 'Empty spool weight (g, optional)',
              border: const OutlineInputBorder(),
              isDense: true,
              errorText: _spoolWeightErr,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _locationCtl,
            enabled: !_saving,
            decoration: InputDecoration(
              // TODO(l10n): `spoolLocation` key; hardcoded meanwhile.
              labelText: 'Location (optional)',
              border: const OutlineInputBorder(),
              isDense: true,
              errorText: _locationErr,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _lotCtl,
            enabled: !_saving,
            decoration: InputDecoration(
              // TODO(l10n): `spoolLot` key; hardcoded meanwhile.
              labelText: 'Lot / batch number (optional)',
              border: const OutlineInputBorder(),
              isDense: true,
              errorText: _lotErr,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _commentCtl,
            enabled: !_saving,
            maxLines: 3,
            minLines: 1,
            decoration: InputDecoration(
              // TODO(l10n): `spoolComment` key; hardcoded meanwhile.
              labelText: 'Comment (optional)',
              border: const OutlineInputBorder(),
              isDense: true,
              errorText: _commentErr,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _priceCtl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            enabled: !_saving,
            decoration: InputDecoration(
              // TODO(l10n): `spoolPrice` key; hardcoded meanwhile.
              labelText: 'Price (optional)',
              border: const OutlineInputBorder(),
              isDense: true,
              errorText: _priceErr,
            ),
          ),
          if (_formError != null) ...[
            const SizedBox(height: 8),
            Text(_formError!,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.error)),
          ],
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _saving ? null : _create,
              // TODO(l10n): reuse the common `create` key; hardcoded meanwhile.
              child: _saving
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Create spool'),
            ),
          ),
        ],
      ),
    );
  }
}

// ── Shared bits ─────────────────────────────────────────────────────────────

/// Inline weight check (the sibling may name its validator differently, so the
/// sheets never import it): empty is fine unless [required], otherwise a
/// finite number >= 0. Returns an English error or null.
String? _weightError(String raw, {required bool required}) {
  final t = raw.trim();
  // TODO(l10n): `spoolWeightRequired` / `spoolWeightInvalid` keys; hardcoded
  // English meanwhile.
  if (t.isEmpty) return required ? 'Enter a weight in grams' : null;
  final v = double.tryParse(t);
  if (v == null || !v.isFinite || v < 0) {
    return 'Enter a weight of 0 or more';
  }
  return null;
}

/// Inline length check: [max] chars at most. Returns an English error or null.
String? _limitedError(String raw, int max) {
  // TODO(l10n): `spoolTooLong` key; hardcoded English meanwhile.
  if (raw.trim().length > max) return 'Keep it under $max characters';
  return null;
}

/// Filament catalogue id for [createSpool]. `SpoolFilament.id` is -1 when the
/// entry carried no id (never for catalogue entries); null degrades to a form
/// error at save time, never a throw.
int? _filamentId(SpoolFilament f) => f.id >= 0 ? f.id : null;

// TODO(l10n): add a real `spoolDiameterMm` key once gen-l10n is available on
// a dev machine; hardcoded English meanwhile.
String _fmtDiameter(double? mm) {
  if (mm == null) return '';
  return '${mm.toStringAsFixed(2)} mm';
}

/// Filament colour dot: the first parseable hex wins, else a neutral glyph.
/// Same defensive parse as the spool list's dot — a bad string falls back,
// never throws.
class _ColorDot extends StatelessWidget {
  final List<String> colors;
  const _ColorDot({required this.colors});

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
      return Icon(AppIcons.layers_outlined, color: Theme.of(context).hintColor);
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
