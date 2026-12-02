import 'package:flutter/services.dart';

import '../config/trydos_wallet_config.dart';
import '../models/kyc/kyc_aws_liveness.dart';
import 'face_liveness_detector.dart';

/// [FaceLivenessDetector] backed by the Amplify UI components this package
/// ships natively — `FaceLivenessDetector` on Android (Compose) and
/// `FaceLivenessDetectorView` on iOS (SwiftUI).
///
/// The native side presents the challenge full screen and calls back here for
/// credentials, so the STS fetch keeps running through the app's own Dart API
/// client — the native code never learns the user's token or the Worker's URL.
class PlatformFaceLivenessDetector implements FaceLivenessDetector {
  PlatformFaceLivenessDetector({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  /// Must match the channel name registered by the Android and iOS plugins.
  static const String channelName = 'trydos_wallet/face_liveness';

  final MethodChannel _channel;

  /// Backstop for a reply that never arrives.
  ///
  /// The native side already ends a challenge that reports nothing, so this
  /// covers the other half: a challenge that *did* report, whose answer was
  /// lost on the way back. That happened — a host swallowed the activity
  /// result — and without this the screen waits for ever on a challenge the
  /// user passed, showing nothing and offering no retry.
  ///
  /// Longer than the native watchdog on purpose, so a real stall is reported
  /// with its own cause rather than as a timeout here.
  static const Duration _presentTimeout = Duration(seconds: 90);

  /// Set for the duration of one [present] call. The native side may ask for
  /// credentials more than once — the SDK refreshes them when the ~900 s STS
  /// window closes mid-challenge.
  FaceLivenessCredentialsProvider? _activeProvider;
  bool _handlerInstalled = false;

  @override
  Future<bool> isAvailable() async {
    try {
      final available = await _channel.invokeMethod<bool>('isAvailable');
      return available ?? false;
    } on MissingPluginException {
      // Host built without the native side (or a platform we do not ship).
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> present({
    required String sessionId,
    required String region,
    required FaceLivenessCredentialsProvider credentialsProvider,
    String languageTag = 'en',
    Map<String, int> palette = const {},
    bool disableStartView = false,
  }) async {
    _installHandler();
    _activeProvider = credentialsProvider;
    // The host must not treat the detector's window as a trip to the
    // background: a passcode lock or a route home here kills the stream.
    TrydosWallet.beginNativeScreen();
    try {
      await _channel
          .invokeMethod<void>('present', <String, dynamic>{
            'sessionId': sessionId,
            'region': region,
            'languageTag': languageTag,
            'palette': palette,
            'disableStartView': disableStartView,
          })
          .timeout(
            _presentTimeout,
            onTimeout: () => throw FaceLivenessException(
              FaceLivenessErrorKind.setupFailed,
              message: 'The liveness screen never reported a result.',
            ),
          );
    } on MissingPluginException catch (e) {
      throw FaceLivenessException(
        FaceLivenessErrorKind.setupFailed,
        message: e.message,
      );
    } on PlatformException catch (e) {
      throw FaceLivenessException(
        _kindFromCode(e.code),
        code: e.code,
        message: e.message,
      );
    } finally {
      _activeProvider = null;
      TrydosWallet.endNativeScreen();
    }
  }

  void _installHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler(_onNativeCall);
  }

  /// Serves the native `AWSCredentialsProvider`.
  Future<Object?> _onNativeCall(MethodCall call) async {
    if (call.method != 'getCredentials') {
      throw MissingPluginException('Unknown method ${call.method}');
    }

    final provider = _activeProvider;
    if (provider == null) {
      // The detector asked after the run ended — nothing legitimate to serve.
      throw PlatformException(
        code: 'NO_PROVIDER',
        message: 'No liveness run is active.',
      );
    }

    final KycAwsCredentials credentials;
    try {
      credentials = await provider();
    } catch (e) {
      // Surfaces to the SDK as a credentials failure, which ends the run and
      // comes back to present() as an error rather than hanging the camera.
      throw PlatformException(
        code: 'CREDENTIALS_FAILED',
        message: e.toString(),
      );
    }

    if (!credentials.isComplete) {
      throw PlatformException(
        code: 'CREDENTIALS_FAILED',
        message: 'Incomplete STS credentials.',
      );
    }
    return credentials.toChannelMap();
  }

  /// Maps the codes the two plugins raise onto the shared error kinds.
  static FaceLivenessErrorKind _kindFromCode(String code) {
    switch (code) {
      case 'CAMERA_PERMISSION':
      case 'CAMERA_BLOCKED':
        return FaceLivenessErrorKind.cameraBlocked;
      case 'CAMERA_TOO_SLOW':
      case 'FRAMERATE':
        return FaceLivenessErrorKind.cameraTooSlow;
      case 'LANDSCAPE':
      case 'MOBILE_LANDSCAPE_ERROR':
        return FaceLivenessErrorKind.landscape;
      case 'CANCELLED':
        return FaceLivenessErrorKind.cancelled;
      case 'SESSION_SPENT':
        return FaceLivenessErrorKind.sessionSpent;
      default:
        return FaceLivenessErrorKind.setupFailed;
    }
  }
}
