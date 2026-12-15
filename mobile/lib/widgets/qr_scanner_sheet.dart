import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';

import '../l10n/app_localizations.dart';
import 'app_icons.dart';

/// Shared QR scanner sheet (extracted from the pairing screen's inline
/// scanner in `features/auth/pairing_screen.dart`).
///
/// Same camera-permission flow as pairing: request, permanently-denied goes
/// to a settings dialog (never a silent no-op), fresh-grant warmup before
/// the camera binds, and the same [MobileScanner] error overlay. The only
/// difference is the result: the first non-empty barcode's `rawValue` pops
/// as the sheet result, so each caller parses it its own way (pairing parses
/// `moongate://…`, the spool sheet parses a spool id via
/// `parseScannedSpoolId`). Returns null when the user cancels or permission
/// is not granted.
Future<String?> showQrScannerSheet(BuildContext context) async {
  final before = await Permission.camera.status;
  final status = await Permission.camera.request();
  if (!context.mounted) return null;
  if (status.isPermanentlyDenied) {
    _showCameraPermissionDeniedDialog(context);
    return null;
  }
  if (!status.isGranted) return null;

  // Fresh-grant warmup — camera HAL needs ~700ms to register the permission
  // before bind succeeds reliably (same as the pairing screen).
  if (before != PermissionStatus.granted) {
    await Future.delayed(const Duration(milliseconds: 700));
    if (!context.mounted) return null;
  }

  return showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) => const _QrScannerSheet(),
  );
}

void _showCameraPermissionDeniedDialog(BuildContext context) {
  final l = AppLocalizations.of(context);
  showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(l.pairingCameraPermissionTitle),
      content: Text(l.pairingCameraPermissionBody),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx), child: Text(l.commonCancel)),
        FilledButton(
          onPressed: () {
            Navigator.pop(ctx);
            openAppSettings();
          },
          child: Text(l.pairingOpenSettings),
        ),
      ],
    ),
  );
}

class _QrScannerSheet extends StatefulWidget {
  const _QrScannerSheet();

  @override
  State<_QrScannerSheet> createState() => _QrScannerSheetState();
}

class _QrScannerSheetState extends State<_QrScannerSheet> {
  MobileScannerController? _controller;
  StreamSubscription<BarcodeCapture>? _sub;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _controller = MobileScannerController(autoStart: false);
    _sub = _controller!.barcodes.listen((capture) {
      if (_done || !mounted || capture.barcodes.isEmpty) return;
      final raw = capture.barcodes.first.rawValue ?? '';
      if (raw.isEmpty) return;
      _done = true;
      Navigator.pop(context, raw);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _controller?.start();
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _controller?.dispose();
    super.dispose();
  }

  void _restart() {
    _sub?.cancel();
    _sub = null;
    _controller?.stop();
    _controller?.dispose();
    _controller = null;
    _done = false;
    setState(() {
      _controller = MobileScannerController(autoStart: false);
    });
    _sub = _controller!.barcodes.listen((capture) {
      if (_done || !mounted || capture.barcodes.isEmpty) return;
      final raw = capture.barcodes.first.rawValue ?? '';
      if (raw.isEmpty) return;
      _done = true;
      Navigator.pop(context, raw);
    });
    _controller!.start();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final controller = _controller;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (controller != null)
              SizedBox(
                height: 280,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: MobileScanner(
                    controller: controller,
                    errorBuilder: (context, error) {
                      final isDenied = error.errorCode ==
                          MobileScannerErrorCode.permissionDenied;
                      return Container(
                        color: Colors.black87,
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              isDenied
                                  ? AppIcons.no_photography
                                  : AppIcons.videocam_off,
                              color: Colors.orange,
                              size: 40,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              isDenied
                                  ? l.pairingCameraPermissionNeeded
                                  : l.pairingCameraUnavailable,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              onPressed: _restart,
                              icon: const Icon(AppIcons.refresh,
                                  color: Colors.white70),
                              label: Text(l.commonRetry,
                                  style: const TextStyle(
                                      color: Colors.white70)),
                              style: OutlinedButton.styleFrom(
                                side:
                                    const BorderSide(color: Colors.white30),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: const Icon(AppIcons.close),
              label: Text(l.pairingCancelScan),
              onPressed: () => Navigator.pop(context),
            ),
          ],
        ),
      ),
    );
  }
}
