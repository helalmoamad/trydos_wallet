import '../api/api.dart';
import '../config/trydos_wallet_config.dart';
import '../models/kyc/kyc_aws_liveness.dart';

/// API service for AWS Face Liveness.
///
/// [createAwsSession] / [awsCredentials] / [awsResult] are the whole of it:
/// AWS judges the person from a live stream and returns a confidence NestJS
/// can threshold.
///
/// The older single-frame head-pose route (`POST /api/kyc/liveness`) is gone
/// deliberately. It was a head-pose check on still frames and not
/// anti-spoofing — a photo of the user held up on a second phone passed it —
/// and its `metrics.confidence` was face-*detection* confidence (~99 for
/// anything face-shaped), so submitting it as `livenessConfidence` disabled
/// the backend's own liveness threshold. The KYC team has already closed it
/// for re-verification.
class KycLivenessApiService {
  KycLivenessApiService({ApiClient? client})
    : _client = client ?? TrydosWallet.kycApiClient;

  final ApiClient _client;

  /// Opens an AWS Face Liveness session for the native detector to run.
  ///
  /// Sends no body and needs no KYC session — it is [awsCredentials] that is
  /// tied to one. A session is single-use: create a new one for every retry.
  Future<ApiResult<KycAwsLivenessSession>> createAwsSession() {
    return _client.post<KycAwsLivenessSession>(
      ApiPaths.kycAwsLiveness,
      fromJson: (d) =>
          KycAwsLivenessSession.fromJson(Map<String, dynamic>.from(d as Map)),
    );
  }

  /// Mints ~900 s STS credentials for the native detector.
  ///
  /// [kycSessionId] is validated against the backend first, so a `401` here
  /// means the KYC session is spent or expired: drop it, open a new one, and
  /// retry once.
  Future<ApiResult<KycAwsCredentials>> awsCredentials({
    required String kycSessionId,
  }) {
    return _client.post<KycAwsCredentials>(
      ApiPaths.kycAwsLivenessCredentials,
      data: {'kycSessionId': kycSessionId},
      fromJson: (d) =>
          KycAwsCredentials.fromJson(Map<String, dynamic>.from(d as Map)),
    );
  }

  /// Reads the verdict for an AWS session.
  ///
  /// Call this only after the detector's completion callback — before that it
  /// answers `CREATED` / `IN_PROGRESS`.
  Future<ApiResult<KycAwsLivenessResult>> awsResult({
    required String sessionId,
  }) {
    return _client.get<KycAwsLivenessResult>(
      ApiPaths.kycAwsLiveness,
      queryParameters: {'sessionId': sessionId},
      fromJson: (d) =>
          KycAwsLivenessResult.fromJson(Map<String, dynamic>.from(d as Map)),
    );
  }
}
