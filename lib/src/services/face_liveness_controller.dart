import '../api/api.dart';
import '../models/kyc/kyc_aws_liveness.dart';
import '../utils/kyc_trace.dart';
import 'face_liveness_detector.dart';
import 'kyc_api_service.dart';
import 'kyc_liveness_api_service.dart';

/// What one liveness attempt produced.
class FaceLivenessOutcome {
  const FaceLivenessOutcome._({
    required this.succeeded,
    this.confidence = 0,
    this.selfieImageData,
    this.status,
    this.errorKind,
    this.errorMessage,
  });

  const FaceLivenessOutcome.passed({
    required double confidence,
    required String selfieImageData,
  }) : this._(
         succeeded: true,
         confidence: confidence,
         selfieImageData: selfieImageData,
         status: 'SUCCEEDED',
       );

  const FaceLivenessOutcome.failed({
    String? status,
    FaceLivenessErrorKind? errorKind,
    String? errorMessage,
  }) : this._(
         succeeded: false,
         status: status,
         errorKind: errorKind,
         errorMessage: errorMessage,
       );

  final bool succeeded;

  /// AWS liveness confidence, 0–100. Submitted untouched as
  /// `livenessConfidence`; the device never thresholds it.
  final double confidence;

  /// The reference image AWS captured — the selfie of record for both
  /// compare-face and submit. Non-null whenever [succeeded].
  final String? selfieImageData;

  /// Raw AWS status when the run reached one (`FAILED`, `EXPIRED`, …).
  final String? status;

  final FaceLivenessErrorKind? errorKind;
  final String? errorMessage;
}

/// Runs one AWS Face Liveness attempt end to end.
///
/// The sequence, per the integration guide §7.1:
///
/// 1. ensure a KYC session exists (it is what the credentials call is bound to)
/// 2. `POST /liveness-aws` → the AWS session for the detector
/// 3. present the native detector; its credentials provider calls
///    `POST /liveness-credentials` with the KYC session
/// 4. after the detector completes, `GET /liveness-aws?sessionId=` for the
///    verdict and the reference image
///
/// Nothing here judges the person: a `SUCCEEDED` status is the only thing
/// checked, and the confidence travels on to the backend.
class FaceLivenessController {
  FaceLivenessController({
    required FaceLivenessDetector detector,
    KycLivenessApiService? livenessApi,
    KycApiService? kycApi,
  }) : _detector = detector,
       _livenessApi = livenessApi ?? KycLivenessApiService(),
       _kycApi = kycApi ?? KycApiService();

  final FaceLivenessDetector _detector;
  final KycLivenessApiService _livenessApi;
  final KycApiService _kycApi;

  /// Runs one attempt.
  ///
  /// [kycSessionId] is the session already open for this flow, or null to open
  /// one. [onSessionChanged] reports the id actually used — it changes when a
  /// session is opened here or renewed after a 401, and the caller must keep
  /// the new one for submit.
  ///
  /// Never throws: every failure comes back as a [FaceLivenessOutcome] so the
  /// screen has one thing to render.
  /// [languageTag] and [palette] are handed to the native component so the
  /// challenge speaks the app's language and wears its colours; see
  /// [FaceLivenessDetector.present].
  Future<FaceLivenessOutcome> run({
    required String? kycSessionId,
    required void Function(String? sessionId) onSessionChanged,
    String languageTag = 'en',
    Map<String, int> palette = const {},
    bool disableStartView = false,
  }) async {
    // The first attempt may open or renew the KYC session; a retry has to
    // carry on with that one rather than the id the caller came in with.
    var latestSession = kycSessionId;
    void trackSession(String? sessionId) {
      latestSession = sessionId;
      onSessionChanged(sessionId);
    }

    final outcome = await _attempt(
      kycSessionId: latestSession,
      onSessionChanged: trackSession,
      languageTag: languageTag,
      palette: palette,
      disableStartView: disableStartView,
    );

    // An AWS session is single-use, and the native screen can burn one without
    // the challenge ever running — a recreation, or a permission prompt that
    // reopened it. The user has already held still for the framing guide, so
    // one silent retry on a brand-new session beats sending them round again.
    // Once only: a second spent session means something structural.
    if (outcome.errorKind != FaceLivenessErrorKind.sessionSpent) return outcome;
    KycTrace.step('AWS session was spent — retrying once on a new one');
    return _attempt(
      kycSessionId: latestSession,
      onSessionChanged: trackSession,
      languageTag: languageTag,
      palette: palette,
      disableStartView: disableStartView,
    );
  }

  Future<FaceLivenessOutcome> _attempt({
    required String? kycSessionId,
    required void Function(String? sessionId) onSessionChanged,
    required String languageTag,
    required Map<String, int> palette,
    required bool disableStartView,
  }) async {
    KycTrace.begin('liveness attempt');
    var sessionId = kycSessionId;

    // 1. A KYC session has to exist before credentials can be minted.
    if (sessionId == null || sessionId.isEmpty) {
      KycTrace.step('session → (none held)');
      sessionId = await _openSession();
      KycTrace.step('session ←', {'id': KycTrace.id(sessionId)});
      onSessionChanged(sessionId);
      if (sessionId == null) {
        return const FaceLivenessOutcome.failed(
          errorKind: FaceLivenessErrorKind.setupFailed,
          errorMessage: 'Could not open a verification session.',
        );
      }
    }

    // 2. A fresh AWS session for this attempt — never reuse one after a
    //    failure.
    KycTrace.step('liveness-aws →');
    final sessionResult = await _livenessApi.createAwsSession();
    final awsSession = sessionResult.data;
    if (!sessionResult.isSuccess || awsSession == null || !awsSession.isValid) {
      KycTrace.fail('liveness-aws', {
        'http': sessionResult.statusCode,
        'msg': sessionResult.errorMessage,
      });
      return FaceLivenessOutcome.failed(
        errorKind: FaceLivenessErrorKind.setupFailed,
        errorMessage: sessionResult.errorMessage,
      );
    }

    KycTrace.ok('liveness-aws', {
      'aws': KycTrace.id(awsSession.sessionId),
      'region': awsSession.region,
    });

    // 3. The detector owns the screen until the challenge ends.
    KycTrace.step('native detector opening');
    try {
      await _detector.present(
        sessionId: awsSession.sessionId,
        region: awsSession.region,
        languageTag: languageTag,
        palette: palette,
        disableStartView: disableStartView,
        credentialsProvider: () async {
          final credentials = await _credentials(
            kycSessionId: sessionId!,
            onRenewed: (renewed) {
              sessionId = renewed;
              onSessionChanged(renewed);
            },
          );
          if (credentials == null) {
            throw StateError('Could not issue liveness credentials.');
          }
          return credentials;
        },
      );
    } on FaceLivenessException catch (e) {
      KycTrace.fail('native detector', {
        'kind': e.kind.name,
        'code': e.code,
        'msg': e.message,
      });
      return FaceLivenessOutcome.failed(
        errorKind: e.kind,
        errorMessage: e.message,
      );
    }
    KycTrace.ok('native detector completed');

    // 4. Only now does the verdict exist; earlier it reads CREATED.
    final resultResponse = await _livenessApi.awsResult(
      sessionId: awsSession.sessionId,
    );
    final result = resultResponse.data;
    if (!resultResponse.isSuccess || result == null) {
      KycTrace.fail('liveness result', {
        'http': resultResponse.statusCode,
        'msg': resultResponse.errorMessage,
      });
      return FaceLivenessOutcome.failed(
        errorKind: FaceLivenessErrorKind.setupFailed,
        errorMessage: resultResponse.errorMessage,
      );
    }

    KycTrace.step('liveness result ←', {
      'status': result.status,
      'confidence': result.confidence,
      'image': KycTrace.image(result.livenessImageData),
    });

    if (!result.isUsable) {
      KycTrace.fail('liveness not usable', {'status': result.status});
      // A SUCCEEDED verdict with no image is as unusable as a FAILED one:
      // compare-face and submit both need that image.
      return FaceLivenessOutcome.failed(status: result.status);
    }

    KycTrace.ok('liveness passed', {'confidence': result.confidence});
    return FaceLivenessOutcome.passed(
      confidence: result.confidence,
      selfieImageData: result.livenessImageData!,
    );
  }

  /// Fetches STS credentials, renewing the KYC session once if it has been
  /// spent — the guide's prescribed recovery for a 401 here.
  Future<KycAwsCredentials?> _credentials({
    required String kycSessionId,
    required void Function(String sessionId) onRenewed,
  }) async {
    KycTrace.step('liveness-credentials →', {
      'session': KycTrace.id(kycSessionId),
    });
    final first = await _livenessApi.awsCredentials(kycSessionId: kycSessionId);
    if (first.isSuccess && (first.data?.isComplete ?? false)) {
      KycTrace.ok('liveness-credentials', {
        'expires': first.data?.expiration?.toIso8601String(),
      });
      return first.data;
    }

    KycTrace.fail('liveness-credentials', {
      'http': first.statusCode,
      'msg': first.errorMessage,
    });
    if (!_isSessionRejected(first)) return null;
    KycTrace.step('session spent — opening a new one');

    final renewed = await _openSession();
    if (renewed == null) return null;
    onRenewed(renewed);

    final second = await _livenessApi.awsCredentials(kycSessionId: renewed);
    if (second.isSuccess && (second.data?.isComplete ?? false)) {
      return second.data;
    }
    return null;
  }

  /// A 401 from the credentials route means the KYC session is spent or
  /// expired — not that the user's own token is bad.
  bool _isSessionRejected(ApiResult<KycAwsCredentials> result) =>
      result.statusCode == 401;

  Future<String?> _openSession() async {
    final result = await _kycApi.startSession();
    final id = result.data?.sessionId;
    if (!result.isSuccess || id == null || id.isEmpty) return null;
    return id;
  }
}
