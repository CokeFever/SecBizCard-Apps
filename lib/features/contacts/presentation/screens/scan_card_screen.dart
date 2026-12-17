import 'dart:io';
import 'dart:isolate';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:permission_handler/permission_handler.dart';
import 'package:secbizcard/features/contacts/data/services/ocr_service.dart';
import 'package:secbizcard/features/contacts/data/services/ocr_tier.dart';
import 'package:secbizcard/features/contacts/data/ocr_usage_provider.dart';
import 'package:secbizcard/features/contacts/presentation/ocr_tier_display.dart';
import 'package:secbizcard/features/contacts/presentation/scan_guide_geometry.dart'
    as guide_geom;
import 'package:secbizcard/features/contacts/data/card_detection_config.dart';
import 'package:secbizcard/features/settings/data/ocr_settings_service.dart';
import 'package:secbizcard/core/responsive/breakpoints.dart';
import 'package:secbizcard/generated/l10n/app_localizations.dart';

/// Pure helper: the width (logical px) of the landscape left column that holds
/// the Horizontal/Vertical toggle plus the hint pill.
///
/// The guide frame is centered; in landscape (always a large screen — phones
/// are portrait-locked) its WIDEST mode is the horizontal guide whose width is
/// `0.75 * shortestSide`. Sizing the column off the wider guide guarantees it
/// clears the frame in BOTH guide modes and never reflows when the user
/// toggles. The column occupies the gutter from the left inset (16) to the
/// frame, minus a 24px gap before the frame, clamped to a readable band.
///
/// Exposed as a top-level pure function so the layout tests can call it with
/// the same constants the widget uses (no [BuildContext] needed).
double landscapeLeftColumnWidth(Size size) {
  final longSide = size.shortestSide * 0.75;
  final widestGuideW = longSide; // horizontal guide is the wider mode
  final frameLeft = (size.width - widestGuideW) / 2;
  final avail = frameLeft - 16 /* left inset */ - 24 /* gap before frame */;
  return avail.clamp(160.0, 360.0);
}

class ScanCardScreen extends ConsumerStatefulWidget {
  const ScanCardScreen({super.key});

  @override
  ConsumerState<ScanCardScreen> createState() => _ScanCardScreenState();
}

class _ScanCardScreenState extends ConsumerState<ScanCardScreen>
    with WidgetsBindingObserver {
  CameraController? _controller;
  bool _isProcessing = false;
  final _ocrService = OCRService();
  bool _isVertical = false;
  String? _capturedImagePath;
  String _processingStatus = '';

  // Detection confidence from the most recent processCard call, forwarded to
  // the review screen for the "report bad recognition" low-confidence check.
  double? _lastDetectionScore;
  bool? _lastDetectionFallback;
  double? _lastAreaRatio;
  // Native image-state emitted on the most recent processCard: 'state3'
  // (detected card), 'state2' (guide crop on detection miss), or 'state1'
  // (full frame, last resort). Forwarded to /review-contact. Null on old
  // native that doesn't report it.
  String? _lastFallbackState;
  // Capture/preview aspect-divergence guard result (see design §2a Finding 1).
  // Report-payload/debug scope: forwarded on the /review-contact extra map
  // alongside the other OCR-detection metadata, NOT an always-on analytics
  // event. Null when native did not report it (old native / flag off).
  bool? _lastAspectMismatch;

  // Permission state: null = still checking, true = denied, false = granted
  bool? _isPermissionDenied;
  bool _isPermanentlyDenied = false;
  bool _isCameraError = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkAndRequestPermission();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _recheckPermission();
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      // Dispose camera when app goes to background to prevent resource locks
      _disposeCamera();
    }
  }

  /// Called once on init – requests permission if needed, then starts camera.
  Future<void> _checkAndRequestPermission() async {
    var status = await Permission.camera.status;
    debugPrint('[ScanCard] Initial status: $status');

    if (!status.isGranted && !status.isPermanentlyDenied) {
      status = await Permission.camera.request();
      debugPrint('[ScanCard] After request: $status');
    }

    if (!mounted) return;

    if (status.isGranted) {
      await _startCamera();
    } else {
      setState(() {
        _isPermissionDenied = true;
        _isPermanentlyDenied = status.isPermanentlyDenied;
      });
    }
  }

  /// Called on resume – only checks status, never prompts.
  Future<void> _recheckPermission() async {
    final status = await Permission.camera.status;
    debugPrint('[ScanCard] Recheck status: $status');
    if (!mounted) return;

    if (status.isGranted) {
      // Permission is granted – restart camera
      await _startCamera();
    } else {
      // Permission was revoked
      _disposeCamera();
      setState(() {
        _isPermissionDenied = true;
        _isPermanentlyDenied = status.isPermanentlyDenied;
      });
    }
  }

  Future<void> _startCamera() async {
    // Dispose any existing controller first
    _disposeCamera();

    try {
      final cameras = await availableCameras();
      debugPrint('[ScanCard] Available cameras: ${cameras.length}');
      if (cameras.isEmpty) {
        if (mounted) {
          setState(() {
            _isCameraError = true;
          });
        }
        return;
      }

      final controller = CameraController(
        cameras.first,
        ResolutionPreset.high,
        enableAudio: false,
      );

      await controller.initialize();
      if (mounted) {
        setState(() {
          _controller = controller;
          _isPermissionDenied = false;
          _isPermanentlyDenied = false;
          _isCameraError = false;
        });
      } else {
        controller.dispose();
      }
    } catch (e) {
      debugPrint('[ScanCard] Camera init error: $e');
      if (mounted) {
        setState(() {
          _isCameraError = true;
        });
      }
    }
  }

  void _disposeCamera() {
    _controller?.dispose();
    _controller = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _disposeCamera();
    _ocrService.dispose();
    super.dispose();
  }

  Future<void> _takePicture() async {
    if (_controller == null ||
        !_controller!.value.isInitialized ||
        _isProcessing) {
      return;
    }

    // Immediately show processing state
    HapticFeedback.lightImpact();
    setState(() {
      _isProcessing = true;
      _processingStatus = AppLocalizations.of(context)!.scanCapturing;
    });

    try {
      final image = await _controller!.takePicture();

      // Freeze the screen: show captured image instead of camera preview
      if (mounted) {
        setState(() {
          _capturedImagePath = image.path;
          _processingStatus = AppLocalizations.of(context)!.scanDetectingEdges;
        });
      }

      // Call OpenCV Perspective Correction. We track TWO paths from here on:
      //  - ocrInputPath: the exact bytes fed to recognize() (no brightness bump)
      //  - previewPath: the display/stored "original scan" (contrast-only)
      // They are the same file only when native produced no separate preview.
      String ocrInputPath = image.path;
      String previewPath = image.path;
      try {
        final processed = await _processWithOpenCV(image.path);

        if (processed == null) {
          // User cancelled manual crop or processing failed
          if (mounted) {
            setState(() {
              _isProcessing = false;
              _capturedImagePath = null;
              _processingStatus = '';
            });
          }
          return;
        }

        ocrInputPath = processed.ocrPath;
        previewPath = processed.previewPath;
      } catch (e) {
        debugPrint('OpenCV processing failed, falling back to original: $e');
      }

      // OCR Recognition. We attempt Cloud Vision first (own key or shared),
      // so reflect that in the status; if it falls back, the review screen's
      // badge will show on-device instead.
      if (mounted) {
        final l10n = AppLocalizations.of(context)!;
        final willUseCloud = await _ocrService.willAttemptCloudVision();
        setState(() {
          _processingStatus = willUseCloud
              ? l10n.ocrRecognizingCloudVision
              : l10n.ocrRecognizingOnDevice;
        });
      }

      final outcome = await _ocrService.recognize(
        ocrInputPath,
        previewImagePath: previewPath,
      );

      // Auto-upright the stored/displayed PREVIEW using the server-detected
      // text orientation (from Vision word baselines). Fixes cards that came
      // out 90°/180° off even though detection succeeded. No-op when
      // orientation is 0. The preview is what originalImagePath points at, so
      // it's the image that must be rotated for display; the OCR bytes were
      // already consumed above.
      if (outcome.orientation != 0) {
        final rotated = await _applyOrientation(previewPath, outcome.orientation);
        if (rotated != null) previewPath = rotated;
      }

      if (mounted) {
        final profile = outcome.profile;
        if (profile != null) {
          // Surface a brief note when we fell back or are near a usage limit.
          final msg = _ocrNoteMessage(AppLocalizations.of(context)!, outcome);
          if (msg != null) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(msg), duration: const Duration(seconds: 3)),
            );
          }
          context.push(
            '/review-contact',
            extra: {
              'profile': profile,
              // Displayed/stored "original scan" = the contrast-only preview.
              'imagePath': previewPath,
              // OCR-INPUT image (the exact bytes Vision/ML Kit saw). The
              // feedback corpus uploads THIS, never the preview.
              'ocrImagePath': ocrInputPath,
              // Metadata for the optional "report bad recognition" flow.
              'ocrEngine': outcome.engineName,
              'ocrRecognitionId': outcome.recognitionId,
              'ocrRawLines': outcome.rawOcrLines,
              'ocrDetectionScore': _lastDetectionScore,
              'ocrDetectionFallback': _lastDetectionFallback,
              'ocrBestNameScore': outcome.bestNameScore,
              'ocrAreaRatio': _lastAreaRatio,
              'ocrAspectMismatch': _lastAspectMismatch,
              // Which image state fed OCR / was stored: state3/state2/state1.
              'ocrFallbackState': _lastFallbackState,
              // Non-zero server orientation means the raw capture was tilted/
              // flipped and we had to rotate it upright — the "looked fine
              // geometrically but was misoriented" case the feedback predictor
              // wants to catch. (Cloud Vision path only; 0 for own-key/ML Kit.)
              'ocrOrientation': outcome.orientation,
              // Detected language/region — feedback metadata for grouping
              // reported cards. Null for ML Kit / undetermined.
              'ocrCardLanguage': outcome.cardLanguage,
              'ocrRegion': outcome.region,
            },
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(AppLocalizations.of(context)!.scanRecognizeFailed)),
          );
        }
      }
    } catch (e) {
      debugPrint('Error taking picture: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isProcessing = false;
          _capturedImagePath = null;
          _processingStatus = '';
        });
      }
    }
  }

  /// The on-screen alignment guide, expressed as a normalized rectangle
  /// (0..1) relative to the image. The guide is always centered; its size
  /// mirrors [CameraOverlayPainter] (vertical: 0.6 of the shorter side,
  /// horizontal: 0.85 of the longer side, card aspect 55:90). Passing this to
  /// the native detector lets it use the frame the user aimed with as a soft
  /// prior — matching docs/card_detection_scoring.md (W_GUIDE).
  Map<String, double> _normalizedGuideRect() {
    // Must mirror CameraOverlayPainter EXACTLY so the native detector's guide
    // prior matches what the user sees. Large screens (tablet/iPad) use the new
    // shortest-side 75% sizing; phones keep the ORIGINAL fractions untouched.
    final size = MediaQuery.sizeOf(context);
    final isLargeScreen = size.shortestSide >= Breakpoints.medium;

    final double wFrac;
    final double hFrac;
    if (isLargeScreen) {
      final longSide = size.shortestSide * 0.75;
      final shortSideOfCard = longSide * (55 / 90);
      final cardW = _isVertical ? shortSideOfCard : longSide;
      final cardH = _isVertical ? longSide : shortSideOfCard;
      wFrac = (cardW / size.width).clamp(0.0, 1.0);
      hFrac = (cardH / size.height).clamp(0.0, 1.0);
    } else {
      // Phones — UNCHANGED original fractions.
      final w = _isVertical ? 0.6 : 0.85;
      wFrac = w.clamp(0.0, 1.0);
      hFrac = (_isVertical ? w * (90 / 55) : w * (55 / 90)).clamp(0.0, 1.0);
    }
    return {
      'left': (0.5 - wFrac / 2).clamp(0.0, 1.0),
      'top': (0.5 - hFrac / 2).clamp(0.0, 1.0),
      'width': wFrac,
      'height': hFrac,
    };
  }

  /// Builds the pre-scan status from the app-level cached providers instead of
  /// an on-entry network call. BYOK (own key present) → Flex/own-key engine;
  /// otherwise the shared-key engine with the cached backend tier + usage.
  /// Returns null until we have a definite answer (BYOK flag resolved, and —
  /// for the shared path — a cached/fetched usage), so the badge doesn't flash.
  OcrPreScanStatus? _resolvePreScanStatus(WidgetRef ref) {
    final hasOwnKey = ref.watch(hasOwnVisionKeyProvider).valueOrNull;
    if (hasOwnKey == null) return null; // key flag not resolved yet
    if (hasOwnKey) {
      // BYOK: recognition goes straight to Google with the user's key.
      return OcrPreScanStatus(
        engine: OcrEngineUsed.ownKeyVision,
        tier: OcrTier.flex,
      );
    }
    // Shared path: show the cached backend tier + usage. Null usage (cold, no
    // cache yet) → still show the shared-key badge without a count.
    final usage = ref.watch(ocrUsageNotifierProvider).valueOrNull;
    // Syncing = a just-purchased tier is shown optimistically but the backend
    // hasn't confirmed the real used/cap yet. The badge must NOT present that
    // optimistic tier as a ready "Pro · 0/100" (misleading); it shows a neutral
    // "syncing" state instead. This is display-only — recognition itself is
    // always gated by the backend (resolveTier), so a not-yet-synced tier can
    // never grant cloud quota; it just falls back to ML Kit.
    final syncing = ref.watch(ocrUsageSyncingProvider);
    return OcrPreScanStatus(
      engine: OcrEngineUsed.sharedVision,
      tier: usage?.tier,
      tierUsed: usage?.tierUsed,
      tierCap: usage?.tierCap,
      syncing: syncing,
    );
  }

  /// Camera-preview badge showing the engine that will be used and, for the
  /// shared key, remaining monthly quota (e.g. "Cloud Vision · 2/5 this month").
  Widget _buildPreScanBadge(BuildContext context, OcrPreScanStatus status) {
    final l10n = AppLocalizations.of(context)!;
    late final String label;
    switch (status.engine) {
      case OcrEngineUsed.ownKeyVision:
        // BYOK → Flex tier. Show "Flex · BYOK".
        label = OcrTierDisplay.badgeLabel(l10n, status.tier ?? OcrTier.flex);
        break;
      case OcrEngineUsed.sharedVision:
        if (status.syncing) {
          // A just-purchased tier is still syncing — don't present it as ready.
          label = l10n.ocrSyncing;
        } else if (status.tier != null) {
          // "<Tier> · x/cap this month", "VIP · ∞", etc.
          label = OcrTierDisplay.badgeLabel(
            l10n,
            status.tier!,
            used: status.tierUsed,
            cap: status.tierCap,
          );
        } else {
          label = l10n.ocrRecognizingCloudVision;
        }
        break;
      case OcrEngineUsed.mlKit:
        label = l10n.ocrSourceOnDevice;
        break;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (status.syncing)
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: Colors.white),
            )
          else
            const Icon(Icons.cloud_outlined, size: 14, color: Colors.white),
          const SizedBox(width: 6),
          Text(label, style: const TextStyle(color: Colors.white, fontSize: 12)),
        ],
      ),
    );
  }

  /// Rotates the card image at [path] clockwise by [degrees] (0/90/180/270)
  /// to make its text upright, overwriting the file. Returns the path on
  /// success, or null on failure (caller keeps the original). Runs off the
  /// main isolate to avoid jank on large captures.
  Future<String?> _applyOrientation(String path, int degrees) async {
    final d = ((degrees % 360) + 360) % 360;
    if (d == 0) return path;
    try {
      final rotatedBytes = await Isolate.run(() async {
        final bytes = await File(path).readAsBytes();
        final decoded = img.decodeImage(bytes);
        if (decoded == null) return null;
        final rotated = img.copyRotate(decoded, angle: d);
        return img.encodeJpg(rotated, quality: 90);
      });
      if (rotatedBytes == null) return null;
      await File(path).writeAsBytes(rotatedBytes);
      return path;
    } catch (e) {
      debugPrint('[Scan] orientation rotate failed: $e');
      return null;
    }
  }

  /// Decodes [path] off the main isolate just far enough to read its pixel
  /// dimensions. Used to seed manual-crop over the STATE 2 image (its size
  /// differs from the raw frame). Returns null on failure (caller falls back to
  /// the native-reported size).
  Future<Size?> _imagePixelSize(String path) async {
    try {
      final dims = await Isolate.run(() async {
        final bytes = await File(path).readAsBytes();
        final decoded = img.decodeImage(bytes);
        if (decoded == null) return null;
        return (decoded.width.toDouble(), decoded.height.toDouble());
      });
      if (dims == null) return null;
      return Size(dims.$1, dims.$2);
    } catch (e) {
      debugPrint('[Scan] image size decode failed: $e');
      return null;
    }
  }

  /// A short, friendly message when OCR fell back or is near a usage limit.
  /// Returns null when nothing needs to be surfaced (the common case).
  String? _ocrNoteMessage(AppLocalizations l10n, OcrOutcome outcome) {
    switch (outcome.note) {
      case 'own_key_near_limit':
        return l10n.scanNoteOwnKeyNearLimit;
      case 'shared_near_limit':
        return l10n.scanNoteSharedNearLimit;
    }
    // If we ended on ML Kit while the user expected higher quality, hint gently.
    if (outcome.engine == OcrEngineUsed.mlKit) {
      return l10n.scanNoteUsedOnDevice;
    }
    return null;
  }

  /// Derives the sibling preview path from an OCR-input path by swapping only
  /// the trailing ".jpg" for "_preview.jpg" — the SAME deterministic rule the
  /// native side uses, so Dart and native agree without passing it over the
  /// channel. Anchored to the END so only the extension is swapped.
  String _previewPathFor(String ocrPath) =>
      ocrPath.replaceFirst(RegExp(r'\.jpg$'), '_preview.jpg');

  /// Runs native card processing and returns BOTH image paths: [ocrPath] is the
  /// OCR-input image (fed to recognize()); [previewPath] is the display/stored
  /// "original scan" (contrast-only, no brightness bump). On any native-write
  /// failure the preview degrades to the OCR path so the scan never fails.
  /// Returns null only when the user cancelled / processing failed outright.
  Future<({String ocrPath, String previewPath})?> _processWithOpenCV(
      String inputPath) async {
    const channel = MethodChannel('app.ixo.secbizcard/opencv');
    final outputPath = inputPath.replaceFirst('.jpg', '_processed.jpg');

    // Cover-crop-corrected, image-normalized guide rect for the native hard
    // pre-crop. The on-screen preview is a cover/contain fit of the sensor
    // frame, so the screen-normalized guide is NOT the image-normalized guide;
    // imageNormalizedGuide() mirrors the LIVE preview fit (phone=contain /
    // large-screen=cover) to correct it. See design §2a.
    final size = MediaQuery.sizeOf(context);
    final isLandscape = size.width > size.height;
    final isLargeScreen = size.shortestSide >= Breakpoints.medium;
    final sg = _normalizedGuideRect();
    final imageGuide = guide_geom.imageNormalizedGuide(
      screenGuide: guide_geom.Rect(
        sg['left']!,
        sg['top']!,
        sg['width']!,
        sg['height']!,
      ),
      screenW: size.width,
      screenH: size.height,
      controllerAspect: _controller!.value.aspectRatio,
      isLandscape: isLandscape,
      previewFit: isLargeScreen
          ? guide_geom.PreviewFit.cover
          : guide_geom.PreviewFit.contain,
    );

    try {
      final result = await channel.invokeMethod('processCard', {
        'inputPath': inputPath,
        'outputPath': outputPath,
        'isVertical': _isVertical,
        // UNCHANGED screen-normalized rect — stays the soft IoU prior native
        // already uses (back-compat; drives W_GUIDE scoring, not the crop).
        'guideRect': sg,
        // NEW cover-crop-corrected, image-normalized rect — used ONLY for the
        // hard pre-crop. With usePrecrop off, native ignores it entirely.
        'imageGuideRect': {
          'left': imageGuide.left,
          'top': imageGuide.top,
          'width': imageGuide.width,
          'height': imageGuide.height,
        },
        // NEW: ALWAYS the orientation-free sensor ratio (never the
        // orientation-adjusted previewAspect) for native's aspect-divergence
        // guard. See design §2c "Orientation convention invariant".
        'previewAspectUsed': _controller!.value.aspectRatio,
        // Remote-tunable detection params (route A). Native side treats every
        // entry as optional and falls back to its built-in constants.
        'tuning': CardDetectionConfig.current.toTuningMap(),
      });

      if (result is Map) {
        final success = result['success'] as bool? ?? false;
        final isFallback = result['fallback'] as bool? ?? false;
        // Capture detection confidence + card coverage for the feedback checks.
        _lastDetectionScore = (result['score'] as num?)?.toDouble();
        _lastDetectionFallback = isFallback;
        _lastAreaRatio = (result['areaRatio'] as num?)?.toDouble();
        _lastAspectMismatch = result['aspectMismatch'] as bool?;
        // Which image state native emitted: state3 (detected card),
        // state2 (guide crop on detection miss), or state1 (full frame, only
        // when no usable guide). Forwarded to /review-contact as feedback
        // metadata so degradation is observable. Null on old native.
        _lastFallbackState = result['fallbackState'] as String?;

        if (!success) {
          throw Exception('Processing failed');
        }

        // Preview sibling path reported by native (contrast-only display
        // image). Degrade to the OCR path if native didn't report one (old
        // native / write failure) so the scan never lacks a displayable image.
        final nativePreview = result['previewPath'] as String? ?? outputPath;

        if (isFallback) {
          // Native has ALREADY written STATE 2 (a guide-region crop; STATE 1
          // only when no usable guide) to outputPath — this is the stored
          // original AND the OCR input. We still OFFER manual-crop as intended
          // UX, seeded OVER the STATE 2 image: imagePath=outputPath with
          // full-image corners, so the user fine-crops the already-cropped
          // card. imagePath↔initialPoints stay in the same coordinate space
          // (the STATE 2 image), avoiding the old 80% full-frame default.
          // Whether the user confirms or cancels, the default saved/OCR image
          // is STATE 2 (outputPath) — never null, never the raw input frame.
          final cropW = await _imagePixelSize(outputPath);
          final width = cropW?.width ??
              (result['imageWidth'] as int?)?.toDouble() ??
              1080.0;
          final height = cropW?.height ??
              (result['imageHeight'] as int?)?.toDouble() ??
              1920.0;
          final points = <double>[
            0.0, 0.0,
            width, 0.0,
            width, height,
            0.0, height,
          ];

          if (mounted) {
            final manualResult = await context.push<String>(
              '/manual-crop',
              extra: {
                'imagePath': outputPath,
                'initialPoints': points,
                'imageWidth': width,
                'imageHeight': height,
                'isVertical': _isVertical,
              },
            );

            if (manualResult != null) {
              // Manual crop wrote the OCR-input at manualResult and a preview
              // sibling via the SAME deterministic suffix rule.
              return (
                ocrPath: manualResult,
                previewPath: _previewPathFor(manualResult),
              );
            }
          }
          // User cancelled / plugin missing manual-crop: keep STATE 2.
          return (ocrPath: outputPath, previewPath: nativePreview);
        }

        return (ocrPath: outputPath, previewPath: nativePreview);
      } else if (result is String) {
        // Legacy string result (no preview sibling) → preview = OCR path.
        return (ocrPath: result, previewPath: result);
      }

      return null;
    } on MissingPluginException {
      debugPrint('OpenCV channel not implemented, falling back to original image');
      // No native processing → the raw capture is both OCR input and preview.
      return (ocrPath: inputPath, previewPath: inputPath);
    } catch (e) {
      debugPrint('OpenCV Error: $e');
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    // System bar insets. On Android 15+ (targetSdk 35+) apps draw edge-to-edge
    // by default, so status bar / gesture-nav areas overlap this full-screen
    // camera. Offset the manually-positioned controls by these insets so they
    // never sit under a system bar or camera cutout. On devices without insets
    // (value 0) the layout is unchanged.
    final padding = MediaQuery.paddingOf(context);
    // Landscape only ever happens on tablet/iPad (phones are portrait-locked
    // in main.dart), so the landscape control layout never affects phones.
    final isLandscape = size.width > size.height;

    // 1. Still checking permission
    if (_isPermissionDenied == null) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(child: CircularProgressIndicator(color: Colors.white)),
      );
    }

    // 2. Permission Denied View
    if (_isPermissionDenied == true) {
      return _buildPermissionDeniedView();
    }

    // 3. Camera Error View
    if (_isCameraError) {
      return _buildCameraErrorView();
    }

    // 4. Camera loading
    if (_controller == null || !_controller!.value.isInitialized) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(child: CircularProgressIndicator(color: Colors.white)),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // Camera Preview OR Frozen Snapshot
          Center(
            child: _capturedImagePath != null
                ? Image.file(
                    File(_capturedImagePath!),
                    fit: BoxFit.cover,
                    width: size.width,
                    height: size.height,
                    // Decode only to the physical pixel size of the screen this
                    // frozen snapshot fills. The captured card photo is far
                    // larger than any display (phone/iPad/foldable), so
                    // downsampling at decode time avoids loading the full-res
                    // bitmap into memory. Rounded up to stay crisp on every DPR.
                    cacheWidth: (size.width * devicePixelRatio).ceil(),
                    cacheHeight: (size.height * devicePixelRatio).ceil(),
                  )
                : (size.shortestSide >= Breakpoints.medium)
                    // Tablet/iPad: fill the screen (cover) with NO distortion.
                    // The camera reports its preview aspect as height/width in
                    // portrait, so the on-screen aspect is 1/aspectRatio. We
                    // give a correctly-proportioned box to a cover FittedBox,
                    // which scales uniformly and clips — never stretches — and
                    // works in both portrait and landscape. Phones keep the
                    // original centered path below (untouched).
                    ? _CoverCameraPreview(controller: _controller!)
                    : AspectRatio(
                        aspectRatio: 1 / _controller!.value.aspectRatio,
                        child: CameraPreview(_controller!),
                      ),
          ),

          // Processing Overlay (shown when processing)
          if (_isProcessing && _capturedImagePath != null)
            Positioned.fill(
              child: Container(
                color: Colors.black.withValues(alpha: 0.7),
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(
                        width: 48,
                        height: 48,
                        child: CircularProgressIndicator(
                          color: Colors.white,
                          strokeWidth: 3,
                        ),
                      ),
                      const SizedBox(height: 24),
                      Text(
                        _processingStatus,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // High-performance Custom Overlay (hidden during processing)
          if (!_isProcessing || _capturedImagePath == null)
            Positioned.fill(
              child: CustomPaint(
                painter: CameraOverlayPainter(
                  isVertical: _isVertical,
                  size: size,
                  isLargeScreen: size.shortestSide >= Breakpoints.medium,
                ),
              ),
            ),

          // Toggle + instruction hint (hidden during processing).
          // LANDSCAPE (iPad / unfolded foldables — always a large screen since
          // phones are portrait-locked): a single left-anchored, vertically
          // centered, width-constrained column — Horizontal/Vertical toggle on
          // top, hint beneath. Sizing the column off the WIDER (horizontal)
          // guide keeps it clear of the centered frame in BOTH guide modes and
          // clear of the right-edge capture button, with the hint text wrapping
          // inside the constrained width. This fixes the tall vertical frame
          // overlapping the old top-center hint on iPad / iPad mini landscape.
          // PORTRAIT (phones + iPad portrait): unchanged — toggle top-center,
          // hint just below it, both centered full-width.
          if (!_isProcessing)
            if (isLandscape)
              Positioned(
                left: 16 + padding.left,
                top: padding.top + 16,
                bottom: padding.bottom + 16,
                child: SizedBox(
                  width: _landscapeLeftColumnWidth(size),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _buildToggleContainer(context, Axis.horizontal),
                        const SizedBox(height: 12),
                        _buildHintPill(context),
                      ],
                    ),
                  ),
                ),
              )
            else ...[
              Positioned(
                top: padding.top + 52,
                left: 0,
                right: 0,
                child: Center(
                  child: _buildToggleContainer(context, Axis.horizontal),
                ),
              ),
              Positioned(
                top: padding.top + 52 + 52,
                left: 0,
                right: 0,
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: size.width * 0.9,
                    ),
                    child: _buildHintPill(context),
                  ),
                ),
              ),
            ],

          // Back Button (always visible)
          Positioned(
            top: padding.top + 12,
            left: 16,
            child: CircleAvatar(
              backgroundColor: Colors.black45,
              child: IconButton(
                icon: const Icon(Icons.arrow_back, color: Colors.white),
                onPressed: () => context.pop(),
              ),
            ),
          ),

          // Pre-scan engine + shared-quota indicator (top-right). Derived from
          // the app-level cache-first usage provider (+ the BYOK key flag) so
          // it renders instantly from cache — no on-entry getOcrUsage call.
          if (!_isProcessing)
            Positioned(
              top: padding.top + 16,
              right: 16,
              child: Consumer(
                builder: (context, ref, _) {
                  final status = _resolvePreScanStatus(ref);
                  if (status == null) return const SizedBox.shrink();
                  return _buildPreScanBadge(context, status);
                },
              ),
            ),

          // Capture Button (hidden during processing).
          // Portrait: bottom-center (unchanged). Landscape (iPad): right edge,
          // vertically centered.
          if (!_isProcessing)
            if (isLandscape)
              Positioned(
                right: 32,
                top: 0,
                bottom: 0,
                child: Center(
                  child: FloatingActionButton.large(
                    onPressed: _takePicture,
                    backgroundColor: Colors.white,
                    child: const Icon(
                      Icons.camera_alt,
                      color: Colors.black,
                      size: 36,
                    ),
                  ),
                ),
              )
            else
              Positioned(
                bottom: padding.bottom + 48,
                left: 0,
                right: 0,
                child: Center(
                  child: FloatingActionButton.large(
                    onPressed: _takePicture,
                    backgroundColor: Colors.white,
                    child: const Icon(
                      Icons.camera_alt,
                      color: Colors.black,
                      size: 36,
                    ),
                  ),
                ),
              ),
        ],
      ),
    );
  }

  Widget _buildPermissionDeniedView() {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: () => context.pop(),
        ),
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.camera_alt_outlined,
                size: 80,
                color: Colors.white.withValues(alpha: 0.5),
              ),
              const SizedBox(height: 24),
              Text(
                AppLocalizations.of(context)!.scannerPermissionTitle,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              Text(
                AppLocalizations.of(context)!.scanPermissionBody,
                style: const TextStyle(color: Colors.white70, fontSize: 16),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 32),
              if (_isPermanentlyDenied)
                ElevatedButton.icon(
                  onPressed: () => openAppSettings(),
                  icon: const Icon(Icons.settings),
                  label: Text(AppLocalizations.of(context)!.scannerOpenSettings),
                  style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 12,
                    ),
                  ),
                )
              else
                ElevatedButton.icon(
                  onPressed: _checkAndRequestPermission,
                  icon: const Icon(Icons.security),
                  label: Text(AppLocalizations.of(context)!.scannerGrantPermission),
                  style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 12,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCameraErrorView() {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: () => context.pop(),
        ),
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(
                Icons.error_outline,
                size: 80,
                color: Colors.redAccent,
              ),
              const SizedBox(height: 24),
              Text(
                AppLocalizations.of(context)!.scanCameraUnavailableTitle,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              Text(
                AppLocalizations.of(context)!.scanCameraUnavailableBody,
                style: const TextStyle(color: Colors.white70, fontSize: 16),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 32),
              ElevatedButton(
                onPressed: _checkAndRequestPermission,
                child: Text(AppLocalizations.of(context)!.scanRetry),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The Horizontal/Vertical guide-mode toggle pill. Both portrait and
  /// landscape now pass [Axis.horizontal] so the two chips sit side by side;
  /// the retired landscape vertical [Column] stacking is gone. Chip styling,
  /// icons, labels, and the `setState(() => _isVertical = ...)` callbacks are
  /// unchanged from the inline versions this replaces.
  Widget _buildToggleContainer(BuildContext context, Axis axis) {
    final children = <Widget>[
      _buildToggleOption(
        label: AppLocalizations.of(context)!.scanToggleHorizontal,
        icon: Icons.crop_landscape,
        isSelected: !_isVertical,
        onTap: () => setState(() => _isVertical = false),
      ),
      _buildToggleOption(
        label: AppLocalizations.of(context)!.scanToggleVertical,
        icon: Icons.crop_portrait,
        isSelected: _isVertical,
        onTap: () => setState(() => _isVertical = true),
      ),
    ];
    return Container(
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(30),
      ),
      child: axis == Axis.horizontal
          ? Row(mainAxisSize: MainAxisSize.min, children: children)
          : Column(mainAxisSize: MainAxisSize.min, children: children),
    );
  }

  /// The three-line instruction pill (title + two tip rows). Uses
  /// [MainAxisSize.min] + [Flexible] so the tip text wraps when the caller
  /// constrains the width; the caller supplies any width constraint (portrait
  /// wraps this in its existing [ConstrainedBox], landscape sizes the parent
  /// [SizedBox]). Content, keys, pill styling, and text styles are unchanged
  /// from the inline version this replaces.
  Widget _buildHintPill(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: 24,
        vertical: 12,
      ),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            AppLocalizations.of(context)!.scanCardHint,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 16),
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.credit_card, size: 13, color: Colors.white70),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  AppLocalizations.of(context)!.scanCardSingleTip,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.wallpaper_outlined,
                  size: 13, color: Colors.white70),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  AppLocalizations.of(context)!.scanCardBackgroundTip,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Width (logical px) of the landscape left column that holds the toggle +
  /// hint, chosen so the column clears the centered guide frame and never
  /// reflows when the user toggles guide mode. Delegates to the top-level pure
  /// [landscapeLeftColumnWidth] so the formula is unit-testable without a
  /// [BuildContext].
  double _landscapeLeftColumnWidth(Size size) =>
      landscapeLeftColumnWidth(size);

  Widget _buildToggleOption({
    required String label,
    required IconData icon,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected ? Colors.white : Colors.transparent,
          borderRadius: BorderRadius.circular(30),
        ),
        child: Row(
          children: [
            Icon(
              icon,
              size: 20,
              color: isSelected ? Colors.black : Colors.white,
            ),
            const SizedBox(width: 8),
            Text(
              label,
              style: TextStyle(
                color: isSelected ? Colors.black : Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Full-bleed camera preview that fills its box (cover) WITHOUT distortion, in
/// both portrait and landscape. It sizes a child with the preview's true
/// aspect ratio, then lets a cover [FittedBox] scale it uniformly and clip the
/// overflow. Using the layout constraints (not screen width) keeps it correct
/// when the box is wide (landscape) or tall (portrait).
class _CoverCameraPreview extends StatelessWidget {
  const _CoverCameraPreview({required this.controller});

  final CameraController controller;

  @override
  Widget build(BuildContext context) {
    // controller.value.aspectRatio is the sensor's long/short ratio (e.g. 4:3
    // -> 1.333) and does NOT change with device rotation. The on-screen aspect
    // therefore depends on orientation: in portrait the preview is tall
    // (width/height = 1/aspectRatio); in landscape it's wide (= aspectRatio).
    final controllerAspect = controller.value.aspectRatio;
    final isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final previewAspect =
        isLandscape ? controllerAspect : 1 / controllerAspect;
    return LayoutBuilder(
      builder: (context, constraints) {
        final boxAspect = constraints.maxWidth / constraints.maxHeight;
        // Size the child to COVER the box: if the box is relatively wider than
        // the preview, match width and overflow height; otherwise match height
        // and overflow width. FittedBox(cover) then scales uniformly + clips.
        double w, h;
        if (boxAspect > previewAspect) {
          w = constraints.maxWidth;
          h = w / previewAspect;
        } else {
          h = constraints.maxHeight;
          w = h * previewAspect;
        }
        return ClipRect(
          child: OverflowBox(
            maxWidth: double.infinity,
            maxHeight: double.infinity,
            child: SizedBox(
              width: w,
              height: h,
              child: CameraPreview(controller),
            ),
          ),
        );
      },
    );
  }
}

class CameraOverlayPainter extends CustomPainter {
  final bool isVertical;
  final Size size;
  final bool isLargeScreen;

  CameraOverlayPainter({
    required this.isVertical,
    required this.size,
    this.isLargeScreen = false,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.black.withValues(alpha: 0.6);

    final double cardW;
    final double cardH;
    if (isLargeScreen) {
      // Tablet/iPad ONLY: size the guide off the SHORTER screen dimension so it
      // stays sensible in both portrait and landscape (sizing off width made
      // the box overflow on wide iPad landscape). The card's LONG side spans
      // 75% of the shorter dimension; short side follows ISO card aspect 90:55.
      final longSide = size.shortestSide * 0.75;
      final shortSideOfCard = longSide * (55 / 90);
      cardW = isVertical ? shortSideOfCard : longSide;
      cardH = isVertical ? longSide : shortSideOfCard;
    } else {
      // Phones — UNCHANGED original sizing (portrait-locked), so the phone
      // scanning experience that's already tested stays exactly the same.
      cardW = isVertical ? (size.width * 0.6) : (size.width * 0.85);
      cardH = isVertical ? (cardW * (90 / 55)) : (cardW * (55 / 90));
    }

    final rect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2),
      width: cardW,
      height: cardH,
    );

    // Draw darkened background with a hole
    canvas.drawPath(
      Path.combine(
        PathOperation.difference,
        Path()..addRect(Rect.fromLTWH(0, 0, size.width, size.height)),
        Path()..addRRect(RRect.fromRectAndRadius(rect, const Radius.circular(12))),
      ),
      paint,
    );

    // Draw white border
    final borderPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;
    canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(12)), borderPaint);
  }

  @override
  bool shouldRepaint(covariant CameraOverlayPainter oldDelegate) {
    return oldDelegate.isVertical != isVertical ||
        oldDelegate.isLargeScreen != isLargeScreen ||
        oldDelegate.size != size;
  }
}
