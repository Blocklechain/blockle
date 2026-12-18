// pay_scan.dart — the live camera QR scanner for Blockle Pay. Points the camera
// at a merchant's printed/shown QR, decodes each frame, and returns the FIRST
// frame that is a valid Blockle Pay request (PayUri.tryDecode). It never acts on
// a code on its own — it hands the raw string back to the Pay flow, which
// decodes it, shows the amount + live fiat, and routes into the Send review the
// payer must sign.
//
// Needs the camera (iOS NSCameraUsageDescription, Android CAMERA permission —
// both declared in the native manifests). A denied/unavailable camera shows a
// designed message with a "paste instead" way out, never a dead black screen.

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../multichain/pay_uri.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';

/// Full-screen live scanner. Pops with the raw Blockle Pay string once a valid
/// one is seen; the caller decodes + routes it. [onPaste] is offered as the
/// fallback when the camera is unavailable or the person prefers to paste.
class PayScanScreen extends StatefulWidget {
  const PayScanScreen({super.key, this.onPaste});

  final VoidCallback? onPaste;

  @override
  State<PayScanScreen> createState() => _PayScanScreenState();
}

class _PayScanScreenState extends State<PayScanScreen> {
  final MobileScannerController _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );
  bool _handled = false;
  bool _torch = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_handled) return;
    for (final b in capture.barcodes) {
      final raw = b.rawValue;
      if (raw == null) continue;
      // Only OUR requests are accepted; any other QR is ignored so the camera
      // keeps looking instead of bouncing the person out with an error.
      if (PayUri.tryDecode(raw) != null) {
        _handled = true;
        Navigator.of(context).pop(raw.trim());
        return;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        elevation: 0,
        title: const Text('Scan a Blockle Pay code'),
        actions: [
          IconButton(
            tooltip: _torch ? 'Turn off flash' : 'Turn on flash',
            icon: Icon(_torch ? Icons.flash_on_rounded : Icons.flash_off_rounded),
            onPressed: () {
              _controller.toggleTorch();
              setState(() => _torch = !_torch);
            },
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (context, error, _) => _CameraError(
              error: error,
              onPaste: widget.onPaste == null
                  ? null
                  : () {
                      Navigator.of(context).maybePop();
                      widget.onPaste!();
                    },
            ),
          ),
          // A simple reticle so the person knows where to aim.
          IgnorePointer(
            child: Center(
              child: Container(
                width: 236,
                height: 236,
                decoration: BoxDecoration(
                  borderRadius: BkRadius.brXl,
                  border: Border.all(color: Colors.white, width: 3),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(BkSpace.page),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.6),
                    borderRadius: BkRadius.brLg,
                  ),
                  child: const Padding(
                    padding: EdgeInsets.all(BkSpace.md),
                    child: Text(
                      'Point the camera at a Blockle Pay QR. We only read Blockle '
                      'Pay codes — nothing is sent until you review and sign.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white, height: 1.35),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Camera could not start (permission denied, no camera, in use). A designed
/// failure with a way forward, not a black screen.
class _CameraError extends StatelessWidget {
  const _CameraError({required this.error, this.onPaste});

  final MobileScannerException error;
  final VoidCallback? onPaste;

  @override
  Widget build(BuildContext context) {
    final denied =
        error.errorCode == MobileScannerErrorCode.permissionDenied;
    return ColoredBox(
      color: Bk.bgBase,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(BkSpace.page),
          child: BkEmptyState(
            icon: denied
                ? Icons.no_photography_outlined
                : Icons.videocam_off_outlined,
            headline: denied ? 'Camera access is off' : "Camera isn't available",
            body: denied
                ? 'Blockle needs the camera to scan a payment QR. Turn it on in '
                    'Settings, or paste the Blockle Pay link instead.'
                : 'The camera could not be started on this device. You can paste '
                    'the Blockle Pay link instead.',
            actionLabel: onPaste == null ? null : 'Paste instead',
            onAction: onPaste,
          ),
        ),
      ),
    );
  }
}
