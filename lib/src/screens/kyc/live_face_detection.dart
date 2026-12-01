import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_svg/svg.dart';
import 'package:trydos_wallet/src/constent/assets.dart';
import 'package:trydos_wallet/src/constent/build_context.dart';
import 'package:trydos_wallet/src/constent/styles.dart';
import 'package:trydos_wallet/src/constent/theme/typography.dart';
import 'package:trydos_wallet/src/utils/kyc_trace.dart';
import 'package:trydos_wallet/src/utils/face_light_gate.dart';
import 'package:trydos_wallet/trydos_wallet.dart';

/// The liveness step: a light check in the app's own design, then the AWS
/// challenge, then a green hold before the ID comparison.
///
/// Our own camera does one job — read the room's light off the stream's luma
/// plane — and then lets go. A dark or backlit room is worth catching here
/// because every AWS attempt is billed and a user who fails for the light
/// learns nothing from the component's own hints.
///
/// Everything after that belongs to AWS: the native Amplify component owns
/// its whole screen, does its own framing, and the selfie of record comes
/// back from the server rather than from this camera. There is no second
/// framing stage of ours, and no shot taken here — the image judged live has
/// to be the image compared against the ID.
class LiveFaceDetection extends StatefulWidget {
  final Function(String selfiePath)? onSuccessTap;
  final bool isActive;
  const LiveFaceDetection({super.key, this.onSuccessTap, this.isActive = true});

  @override
  State<LiveFaceDetection> createState() => _LiveFaceDetectionState();
}

enum _Stage {
  /// "Checking the lighting…" — the only stage that is ours.
  checkingLight,

  /// AWS has the camera: the native challenge is running.
  capturing,

  /// Passed. The reference image AWS returned holds inside a green frame
  /// before the flow moves on to the ID comparison.
  passed,

  failed,
}

class _LiveFaceDetectionState extends State<LiveFaceDetection> {
  CameraController? _cameraController;
  static const double _defaultFrontZoomLevel = 1.15;

  bool _isCameraInitialized = false;
  bool _isCameraError = false;
  bool _isCameraTimedOut = false;
  bool _isStreaming = false;
  Timer? _cameraInactivityTimer;

  _Stage _stage = _Stage.checkingLight;
  String? _capturedSelfiePath;
  String? _failureMessage;
  bool _didNotifySuccess = false;
  int _flowToken = 0;

  /// Runs the AWS challenge: the AWS session, the native detector, and the
  /// verdict read back afterwards.
  final FaceLivenessController _controller = FaceLivenessController(
    detector: PlatformFaceLivenessDetector(),
  );

  final FaceLightGate _lightGate = FaceLightGate();

  double _progress = 0;

  /// Throttles light sampling: the stream runs at camera rate, and the light
  /// does not change thirty times a second.
  DateTime _lastLightSample = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _lightSampleInterval = Duration(milliseconds: 150);

  /// Stage one is held briefly even when the light passes at once, so the
  /// message is read rather than flashed.
  DateTime? _lightStageSince;
  static const Duration _minLightStage = Duration(milliseconds: 1200);

  // ── Diagnostics for the AWS challenge ───────────────────────────────────
  //
  // Both ship at the behaviour we want. They exist because the component
  // gives no way to ask it what state it is in: when a challenge opens the
  // camera and then does nothing, flipping one of these and reading the log
  // is the only way to divide the search in half.

  /// False restores the component's own "get ready" screen and its button.
  ///
  /// Worth trying when the challenge never starts: the start view is also
  /// where the component does its own warm-up, and skipping it is the one
  /// thing our enrolment path and the host's re-verification path — separate
  /// code, separate channels — have in common.
  static const bool _disableStartView = true;

  /// False hands the component no palette at all, so it draws in the colours
  /// AWS ships and tested.
  ///
  /// Worth trying when the oval never appears: the oval and its scrim take
  /// their colours from the surrounding theme, and a palette of white
  /// surfaces can leave them drawn but invisible on a bright preview.
  static const bool _brandTheChallenge = true;

  static const Duration _greenHold = Duration(seconds: 3);
  static const Duration _cameraInactivityTimeout = Duration(seconds: 45);

  static const Color _ink = Color(0xff1D1D1D);
  static const Color _blue = Color(0xff388CFF);
  static const Color _green = Color(0xffA3FF38);
  static const Color _red = Color(0xffFF6B6B);

  @override
  void initState() {
    super.initState();
    WalletAnalytics.screen(WalletScreens.kycLiveness);
    // AWS refuses the challenge in landscape (MOBILE_LANDSCAPE_ERROR), so the
    // whole step is pinned upright.
    SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
    if (widget.isActive) _initCamera();
  }

  @override
  void didUpdateWidget(covariant LiveFaceDetection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive != widget.isActive) {
      _handlePageActivityChange(widget.isActive);
    }
  }

  Future<void> _handlePageActivityChange(bool isActive) async {
    if (!mounted) return;

    if (!isActive) {
      _flowToken++;
      _cameraInactivityTimer?.cancel();
      await _releaseCamera();
      if (mounted) setState(() => _isCameraInitialized = false);
      return;
    }

    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      await _initCamera();
    }
  }

  // ── Camera ────────────────────────────────────────────────────────────────

  Future<void> _initCamera() async {
    try {
      _cameraInactivityTimer?.cancel();
      if (_isCameraTimedOut && mounted) {
        setState(() => _isCameraTimedOut = false);
      }

      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        if (mounted) setState(() => _isCameraError = true);
        return;
      }

      final frontCamera = cameras.firstWhere(
        (cam) => cam.lensDirection == CameraLensDirection.front,
        orElse: () => cameras.first,
      );

      _cameraController = CameraController(
        frontCamera,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: Platform.isAndroid
            ? ImageFormatGroup.nv21
            : ImageFormatGroup.bgra8888,
      );

      await _cameraController!.initialize();
      await _applyDefaultCameraZoom();
      if (!mounted) return;

      _lightGate.reset();
      _lightStageSince = DateTime.now();
      setState(() {
        _isCameraInitialized = true;
        _stage = _Stage.checkingLight;
        _progress = 0;
        _failureMessage = null;
      });
      _resetCameraInactivityTimer();
      await _startStream();
    } catch (_) {
      if (mounted) setState(() => _isCameraError = true);
    }
  }

  Future<void> _startStream() async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) return;
    if (_isStreaming) return;

    final token = ++_flowToken;
    _isStreaming = true;
    try {
      await controller.startImageStream((image) => _onFrame(image, token));
    } catch (_) {
      _isStreaming = false;
      if (mounted) setState(() => _isCameraError = true);
    }
  }

  /// Hands the camera back to the system.
  ///
  /// Required before the AWS detector opens: the native component takes the
  /// front camera for itself, and a stream still holding it makes that fail.
  Future<void> _releaseCamera() async {
    final controller = _cameraController;
    _cameraController = null;
    if (controller == null) return;

    try {
      if (_isStreaming) {
        _isStreaming = false;
        await controller.stopImageStream();
      }
    } catch (_) {}
    try {
      await controller.dispose();
    } catch (_) {}
  }

  Future<void> _applyDefaultCameraZoom() async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) return;
    try {
      final minZoom = await controller.getMinZoomLevel();
      final maxZoom = await controller.getMaxZoomLevel();
      await controller.setZoomLevel(
        _defaultFrontZoomLevel.clamp(minZoom, maxZoom).toDouble(),
      );
    } catch (_) {
      // Keep the device default when zoom levels are unavailable.
    }
  }

  void _resetCameraInactivityTimer() {
    _cameraInactivityTimer?.cancel();
    if (!widget.isActive ||
        _stage == _Stage.passed ||
        _stage == _Stage.capturing ||
        _isCameraError) {
      return;
    }
    _cameraInactivityTimer = Timer(
      _cameraInactivityTimeout,
      _handleCameraInactivityTimeout,
    );
  }

  Future<void> _handleCameraInactivityTimeout() async {
    if (!mounted || !widget.isActive) return;
    // Never while AWS has the camera. The timer is cancelled at the handover,
    // but one already in flight would otherwise land the screen in the
    // "camera closed" state with the challenge still running behind it — an
    // empty white preview, no error, and nothing to retry.
    if (_stage == _Stage.passed || _stage == _Stage.capturing) return;
    _flowToken++;
    _cameraInactivityTimer?.cancel();
    await _releaseCamera();
    if (!mounted) return;
    setState(() {
      _isCameraInitialized = false;
      _isCameraTimedOut = true;
      _isCameraError = false;
    });
  }

  Future<void> _reopenCameraAfterTimeout() async {
    if (!widget.isActive || _stage == _Stage.passed) return;
    if (mounted) {
      setState(() {
        _isCameraTimedOut = false;
        _isCameraError = false;
      });
    }
    await _initCamera();
  }

  // ── The light gate ────────────────────────────────────────────────────────

  Future<void> _onFrame(CameraImage image, int token) async {
    if (!_isTokenValid(token)) return;

    switch (_stage) {
      case _Stage.checkingLight:
        // The gate is the whole of our own camera work: once the light is
        // good enough to be worth a billed attempt, AWS takes the camera.
        if (!_readLight(image)) return;
        // The stage flips synchronously so no further frame enters here, but
        // the handover waits for this callback to return. Calling
        // `stopImageStream()` from inside the stream's own handler is how a
        // camera ends up half-released: the next consumer — AWS's CameraX —
        // then binds a preview that works while its analysis stream is
        // starved, which looks exactly like a live camera that never finds a
        // face.
        setState(() => _stage = _Stage.capturing);
        Timer.run(() => _runChallenge(token));
        return;
      case _Stage.capturing:
      case _Stage.passed:
      case _Stage.failed:
        return;
    }
  }

  /// Is the room lit well enough to be worth a billed attempt?
  ///
  /// True once the light has passed and the message has been up long enough
  /// to read — the caller then hands over to AWS.
  bool _readLight(CameraImage image) {
    final now = DateTime.now();
    if (now.difference(_lastLightSample) < _lightSampleInterval) return false;
    _lastLightSample = now;

    final sample = measureLumaPlane(
      luma: image.planes.first.bytes,
      width: image.width,
      height: image.height,
      bytesPerRow: image.planes.first.bytesPerRow,
    );

    // A frame that yields no reading waives the gate rather than stranding a
    // user whose camera will not give one.
    final passed = sample == null ? true : _lightGate.accept(sample, now: now);
    final since = _lightStageSince ?? now;
    final heldLongEnough = now.difference(since) >= _minLightStage;

    if (!mounted) return false;
    setState(() {
      _progress = passed ? 1.0 : (_progress + 0.05).clamp(0.0, 0.9).toDouble();
    });

    if (!passed || !heldLongEnough) return false;
    KycTrace.ok('light gate passed');
    return true;
  }

  // ── The AWS challenge ─────────────────────────────────────────────────────

  /// Hands the camera to AWS Face Liveness.
  ///
  /// Fired by the light gate rather than by a button: AWS runs its own
  /// framing — the oval, the hints and the countdown are the component's —
  /// so a second framing step of ours would only ask for the same thing
  /// twice.
  ///
  /// The selfie of record comes back from the server, and the device captures
  /// none of its own: the image that was judged live has to be the image that
  /// is compared against the ID and stored. A locally taken shot, even one
  /// taken a second after a pass, is one a photo on another phone could have
  /// supplied.
  Future<void> _runChallenge(int token) async {
    // The stage was already flipped by the frame that passed the gate, so no
    // further frame is being processed while this runs.
    if (!_isTokenValid(token) || _stage != _Stage.capturing) return;

    KycTrace.ok('handing the camera to AWS');
    final bloc = context.read<WalletBloc>();
    final languageCode = bloc.state.languageCode;
    _cameraInactivityTimer?.cancel();

    // The native component takes the front camera for itself; ours must let
    // go first or it fails to open.
    await _releaseCamera();
    if (mounted) setState(() => _isCameraInitialized = false);

    final outcome = await _controller.run(
      kycSessionId: bloc.state.kycSessionId,
      onSessionChanged: (sessionId) {
        if (!mounted) return;
        bloc.add(WalletKycSessionIdChanged(sessionId));
      },
      // Android resolves the component's strings by system locale, which a
      // Flutter app never touches. Without this the challenge is English
      // however the wallet is being read.
      languageTag: languageCode,
      palette: _brandTheChallenge ? _livenessPalette : const <String, int>{},
      // The app has already explained itself and framed the face; the
      // component's own "get ready" screen would ask again.
      disableStartView: _disableStartView,
    );

    if (!mounted || !widget.isActive) return;

    if (!outcome.succeeded) {
      _failChallenge(outcome);
      return;
    }

    bloc.add(
      WalletKycAwsLivenessSucceeded(
        selfieImageData: outcome.selfieImageData!,
        confidence: outcome.confidence,
      ),
    );
    await _completeWithSelfie(
      await _saveFaceImageToFile(outcome.selfieImageData!) ?? '',
    );
  }

  /// The wallet's own colours, for the parts of the challenge AWS lets us
  /// style — buttons, text and the error state.
  ///
  /// The oval, its placement and the coloured-light sequence are not in here
  /// and cannot be: AWS documents them as accuracy features, since the server
  /// judges a live face by how that light falls inside that oval.
  static Map<String, int> get _livenessPalette => {
    'primary': _blue.toARGB32(),
    'onPrimary': Colors.white.toARGB32(),
    'secondary': _green.toARGB32(),
    'onSecondary': _ink.toARGB32(),
    'background': Colors.white.toARGB32(),
    'onBackground': _ink.toARGB32(),
    'surface': Colors.white.toARGB32(),
    'onSurface': _ink.toARGB32(),
    'error': _red.toARGB32(),
    'onError': Colors.white.toARGB32(),
  };

  /// Writes the reference image AWS returned to a file.
  ///
  /// The ID-comparison page previews it with `Image.file`.
  Future<String?> _saveFaceImageToFile(String dataUrl) async {
    if (dataUrl.trim().isEmpty) return null;
    try {
      final comma = dataUrl.indexOf(',');
      final base64Part = comma >= 0 ? dataUrl.substring(comma + 1) : dataUrl;
      final path =
          '${Directory.systemTemp.path}${Platform.pathSeparator}'
          'kyc_liveness_${DateTime.now().millisecondsSinceEpoch}.jpg';
      final file = File(path);
      await file.writeAsBytes(base64Decode(base64Part), flush: true);
      return file.path;
    } catch (_) {
      return null;
    }
  }

  void _failChallenge(FaceLivenessOutcome outcome) {
    KycTrace.fail('liveness attempt', {
      'status': outcome.status,
      'kind': outcome.errorKind?.name,
      'msg': outcome.errorMessage,
    });
    if (!mounted) return;
    final lang = context.read<WalletBloc>().state.languageCode;
    setState(() {
      _stage = _Stage.failed;
      _progress = 0;
      // Only an outcome AWS actually judged may say the liveness check
      // failed. Everything else never got that far — a camera it could not
      // open, a spent session, a challenge that never reported — and telling
      // the user their face failed a check that never ran sends them trying
      // to hold stiller for a problem that is ours.
      _failureMessage = switch (outcome.errorKind) {
        null => null,
        FaceLivenessErrorKind.cameraBlocked => AppStrings.get(
          lang,
          'kyc_camera_error',
        ),
        _ => AppStrings.get(lang, 'kyc_liveness_unavailable'),
      };
    });
  }

  Future<void> _completeWithSelfie(String path) async {
    if (_stage == _Stage.passed || !mounted) return;

    setState(() {
      _stage = _Stage.passed;
      _progress = 1;
      _capturedSelfiePath = path;
    });

    // The face holds inside the green frame long enough to register before
    // the flow moves on to the ID comparison.
    await Future<void>.delayed(_greenHold);

    if (!_didNotifySuccess && mounted) {
      _didNotifySuccess = true;
      widget.onSuccessTap?.call(_capturedSelfiePath ?? '');
    }
  }

  Future<void> _restartLiveness() async {
    _flowToken++;
    _didNotifySuccess = false;
    _capturedSelfiePath = null;
    _cameraInactivityTimer?.cancel();
    _lightGate.reset();

    context.read<WalletBloc>().add(const WalletKycLivenessResetRequested());
    if (!mounted) return;

    setState(() {
      _stage = _Stage.checkingLight;
      _progress = 0;
      _failureMessage = null;
    });

    // Every retry opens a brand-new AWS session; the old one is never reused.
    await _initCamera();
  }

  bool _isTokenValid(int token) =>
      mounted && widget.isActive && _flowToken == token;

  // ── What the user is told ─────────────────────────────────────────────────

  String _statusText(String lang) {
    switch (_stage) {
      case _Stage.passed:
        return AppStrings.get(lang, 'kyc_liveness_done');
      case _Stage.failed:
        return _failureMessage ?? AppStrings.get(lang, 'kyc_liveness_failed');
      case _Stage.capturing:
        return AppStrings.get(lang, 'kyc_liveness_verifying');
      case _Stage.checkingLight:
        return _lightText(lang);
    }
  }

  String _lightText(String lang) {
    switch (_lightGate.verdict) {
      case FaceLightVerdict.tooBright:
        return AppStrings.get(lang, 'kyc_light_too_bright');
      case FaceLightVerdict.backlit:
        return AppStrings.get(lang, 'kyc_light_backlit');
      case FaceLightVerdict.tooDark:
        return AppStrings.get(lang, 'kyc_light_too_dark');
      case FaceLightVerdict.tooBlurry:
        return AppStrings.get(lang, 'kyc_light_too_blurry');
      case FaceLightVerdict.ok:
        return AppStrings.get(lang, 'kyc_light_ok');
    }
  }

  Color get _borderColor {
    switch (_stage) {
      case _Stage.passed:
        return _green;
      case _Stage.failed:
        return _red;
      case _Stage.checkingLight:
      case _Stage.capturing:
        return _blue;
    }
  }

  @override
  void dispose() {
    _flowToken++;
    _cameraInactivityTimer?.cancel();
    unawaited(_releaseCamera());
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  // ── Layout ────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<WalletBloc, WalletState>(
      builder: (context, state) {
        final lang = state.languageCode;
        final passed = _stage == _Stage.passed;
        final failed = _stage == _Stage.failed;

        return Column(
          mainAxisAlignment: MainAxisAlignment.start,
          children: [
            SizedBox(height: 100.h),
            Text(
              AppStrings.get(lang, 'kyc_identity_verification'),
              style: context.textTheme.titleLarge?.bq.copyWith(
                color: _ink,
                letterSpacing: 0.14,
                height: 1.43,
                fontSize: 30.sp,
              ),
            ),
            SizedBox(height: 15.h),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 30.w),
              child: SizedBox(
                height: 20.h,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SvgPicture.asset(
                      TrydosWalletAssets.liveFace,
                      package: TrydosWalletStyles.packageName,
                      height: 20.h,
                    ),
                    SizedBox(width: 10.w),
                    Text(
                      AppStrings.get(lang, 'kyc_live_face_detection'),
                      style: context.textTheme.titleLarge?.mq.copyWith(
                        color: _ink,
                        letterSpacing: 0.14,
                        height: 1.1,
                        fontSize: 16.sp,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SizedBox(height: 12.h),
            Directionality(
              textDirection: TextDirection.ltr,
              child: Container(
                height: 400.h,
                width: 1.sw,
                margin: EdgeInsets.symmetric(horizontal: 40.w),
                decoration: BoxDecoration(
                  border: Border.all(
                    color: _borderColor,
                    width: passed ? 2 : 0.5,
                  ),
                  borderRadius: BorderRadius.circular(30.r),
                ),
                child: Stack(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(30.r),
                      child: _buildCardBody(lang, context),
                    ),
                    ..._corners(),
                    // Over the preview where the eye already is, rather than
                    // below the card where it would be missed.
                    if (!_isCameraError && !_isCameraTimedOut)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 14.h,
                        child: Center(child: _hintPill(lang, context)),
                      ),
                  ],
                ),
              ),
            ),
            SizedBox(height: 12.h),
            if (!passed && !failed)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: 45.w),
                child: SizedBox(
                  height: 5.h,
                  width: 330.w,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(5.r),
                    child: Stack(
                      children: [
                        Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(5.r),
                            border: Border.all(color: _blue, width: 0.5),
                          ),
                        ),
                        TweenAnimationBuilder<double>(
                          tween: Tween(begin: 0, end: _progress),
                          duration: const Duration(milliseconds: 150),
                          curve: Curves.easeOut,
                          builder: (context, value, child) =>
                              FractionallySizedBox(
                                alignment: Alignment.centerLeft,
                                widthFactor: value,
                                child: child,
                              ),
                          child: Container(
                            decoration: BoxDecoration(
                              color: _blue,
                              borderRadius: BorderRadius.circular(5.r),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            if (failed) ...[
              SizedBox(height: 6.h),
              InkWell(
                highlightColor: Colors.transparent,
                splashColor: Colors.transparent,
                onTap: _restartLiveness,
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 8.h),
                  child: Text(
                    AppStrings.get(lang, 'kyc_incorrect_try_again'),
                    style: context.textTheme.titleLarge?.rq.copyWith(
                      color: const Color(0xff4D84FF),
                      fontSize: 14.sp,
                    ),
                  ),
                ),
              ),
            ],
            const Spacer(),
            SvgPicture.asset(
              TrydosWalletAssets.privacy,
              package: TrydosWalletStyles.packageName,
              height: 15.h,
            ),
            SizedBox(height: 10.h),
            Text(
              AppStrings.get(lang, 'kyc_privacy_safe'),
              style: context.textTheme.titleLarge?.rq.copyWith(
                color: const Color(0xff4D84FF),
                letterSpacing: 0.14,
                height: 1.43,
                fontSize: 12.sp,
              ),
            ),
            SizedBox(height: 35.h),
          ],
        );
      },
    );
  }

  Widget _buildCardBody(String lang, BuildContext context) {
    if (_isCameraError) {
      return Container(
        color: const Color(0xffF5F5F5),
        alignment: Alignment.center,
        child: Text(
          AppStrings.get(lang, 'kyc_camera_error'),
          textAlign: TextAlign.center,
          style: context.textTheme.titleLarge?.rq.copyWith(
            color: _ink,
            fontSize: 14.sp,
          ),
        ),
      );
    }

    if (_isCameraTimedOut) {
      return Container(
        color: Colors.black,
        alignment: Alignment.center,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 24.w),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                AppStrings.get(lang, 'kyc_camera_auto_closed'),
                textAlign: TextAlign.center,
                style: context.textTheme.titleLarge?.rq.copyWith(
                  color: Colors.white,
                  fontSize: 12.sp,
                ),
              ),
              SizedBox(height: 12.h),
              InkWell(
                onTap: _reopenCameraAfterTimeout,
                child: Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: 16.w,
                    vertical: 10.h,
                  ),
                  decoration: BoxDecoration(
                    color: _blue,
                    borderRadius: BorderRadius.circular(10.r),
                  ),
                  child: Text(
                    AppStrings.get(lang, 'kyc_reopen_camera'),
                    style: context.textTheme.titleLarge?.rq.copyWith(
                      color: Colors.white,
                      fontSize: 12.sp,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    // Empty when the reference image could not be written to disk; the data
    // URL still reached the bloc, so the flow goes on without the preview.
    if (_stage == _Stage.passed && (_capturedSelfiePath ?? '').isNotEmpty) {
      return SizedBox.expand(
        child: Image.file(File(_capturedSelfiePath!), fit: BoxFit.cover),
      );
    }

    if (_isCameraInitialized && _cameraController != null) {
      return SizedBox.expand(child: _buildCameraPreview());
    }
    return Container(color: const Color(0xffF5F5F5));
  }

  /// The instruction, on a dark pill over the preview where the eye already
  /// is — rather than below the card, where it would be missed.
  Widget _hintPill(String lang, BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 14.w, vertical: 7.h),
      decoration: BoxDecoration(
        color: _ink.withValues(alpha: 0.82),
        borderRadius: BorderRadius.circular(20.r),
      ),
      child: Text(
        _statusText(lang),
        textAlign: TextAlign.center,
        style: context.textTheme.titleLarge?.rq.copyWith(
          color: Colors.white,
          fontSize: 12.sp,
          height: 1.2,
        ),
      ),
    );
  }

  List<Widget> _corners() {
    final corners = <(String, double?, double?, double?, double?)>[
      (TrydosWalletAssets.topLeft, 15.w, null, 20.h, null),
      (TrydosWalletAssets.topRight, null, 15.w, 20.h, null),
      (TrydosWalletAssets.bottomLeft, 15.w, null, null, 20.h),
      (TrydosWalletAssets.bottomRight, null, 15.w, null, 20.h),
    ];
    return [
      for (final (asset, left, right, top, bottom) in corners)
        Positioned(
          left: left,
          right: right,
          top: top,
          bottom: bottom,
          child: SvgPicture.asset(
            asset,
            package: TrydosWalletStyles.packageName,
            height: 18.h,
          ),
        ),
    ];
  }

  Widget _buildCameraPreview() {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) {
      return Container(color: const Color(0xffF5F5F5));
    }

    final previewSize = controller.value.previewSize;
    if (previewSize == null) return CameraPreview(controller);

    // The mesh lives inside this FittedBox, not beside it.
    //
    // Drawn as a sibling it had to re-derive the same "cover" transform from
    // the stream frame's size — and on Android the preview surface and the
    // image stream are routinely handed different resolutions for one preset.
    // Two sources, two transforms, and the web sat a little below the face.
    // Inside the box there is one transform, applied to both.
    return FittedBox(
      fit: BoxFit.cover,
      child: SizedBox(
        width: previewSize.height,
        height: previewSize.width,
        child: CameraPreview(controller),
      ),
    );
  }
}
