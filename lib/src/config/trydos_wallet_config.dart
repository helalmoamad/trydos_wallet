import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:trydos_wallet/trydos_wallet.dart';

/// Library config - passed when initializing from the consuming app.
///
/// Contains baseURL, token, language, and app version.
class TrydosWalletConfig {
  TrydosWalletConfig({
    required this.baseUrl,
    this.kycBaseUrl,
    this.token,
    this.refreshToken,
    this.languageCode = 'ar',
    this.isKurdish = false,
    this.applicationVersion = '1.0.0',
    this.debug = false,
    this.firstName = 'M*****',
    this.lastName = 'A*****',
    this.email,
    this.phoneNumber,
    this.accountNumber,
    this.profileImageUrl,
    this.userSubtitle,
    this.clientIp,
    this.displayId,
    this.isVerified = false,
    this.isPhoneVerified = false,
    this.isAccountActive = true,
    this.isTwoFactorEnabled = false,
    this.memberSince,
    this.skipSplash = false,
    this.disableWalletOverscrollIndicator = true,
  });

  final String baseUrl;
  final String? kycBaseUrl;
  final String? refreshToken;
  final String? token;
  final String languageCode;
  final bool isKurdish;
  final String applicationVersion;
  final bool debug;
  final String? displayId;
  final String firstName;
  final String lastName;
  final String? email;
  final String? clientIp;
  final String? phoneNumber;
  final String? accountNumber;
  final String? profileImageUrl;
  final String? userSubtitle;
  final bool isVerified;
  final bool isPhoneVerified;
  final bool isAccountActive;
  final bool isTwoFactorEnabled;
  final DateTime? memberSince;
  final bool skipSplash;
  final bool disableWalletOverscrollIndicator;

  /// The language the UI should render in.
  ///
  /// Kurdish reaches the library under two encodings: the wallet's own picker
  /// sets `languageCode: 'ku'`, while the documented host contract passes
  /// `languageCode: 'ar'` with [isKurdish] true. Only the headers used to
  /// resolve that pair, so a host following the contract got Kurdish API
  /// responses behind an Arabic UI. Both encodings resolve here.
  String get effectiveLanguageCode {
    if (isKurdish && (languageCode.isEmpty || languageCode == 'ar')) {
      return 'ku';
    }
    return languageCode;
  }

  ApiHeadersConfig get headersConfig => ApiHeadersConfig(
    languageCode: languageCode,
    clientIp: clientIp ?? '',
    isKurdish: isKurdish,

    applicationVersion: applicationVersion,
    token: token,
    isAndroid: Platform.isAndroid,
  );

  ApiClient createApiClient() =>
      ApiClient(baseUrl: baseUrl, headersConfig: headersConfig, debug: debug);

  ApiClient createKycApiClient() => ApiClient(
    baseUrl: kycBaseUrl ?? baseUrl,
    headersConfig: headersConfig,
    debug: debug,
    // A 401 during KYC must not reach the host (no token refresh expected);
    // the KYC flow shows a message and exits its pages instead.
    emitAuthEvents: false,
  );
}

/// Global config store - set once at app startup.
class TrydosWallet {
  static const String _profileImageUrlPrefKey =
      'trydos_wallet_profile_image_url';
  static const String _fcmTokenPrefKey = 'trydos_wallet_fcm_token';

  /// In-memory cache of the last known FCM token (synchronous access).
  static String? _fcmToken;
  static TrydosWalletConfig? _config;
  static ApiClient? _apiClient;
  static ApiClient? _kycApiClient;
  static final StreamController<TrydosWalletConfig> _configChangesController =
      StreamController<TrydosWalletConfig>.broadcast();

  static Stream<TrydosWalletConfig> get configChanges =>
      _configChangesController.stream;

  /// Incoming session-approval requests delivered out-of-band by the HOST app
  /// (e.g. a Firebase push `approval_request` opened from a closed app). The
  /// WalletBloc listens to this and shows the approve/reject dialog.
  static final StreamController<Map<String, dynamic>>
  _sessionApprovalController =
      StreamController<Map<String, dynamic>>.broadcast();

  /// Buffers an approval that arrives before the WalletBloc has subscribed
  /// (cold start from a notification tap). Drained once via
  /// [consumePendingSessionApproval].
  static Map<String, dynamic>? _pendingSessionApproval;

  static Stream<Map<String, dynamic>> get sessionApprovalRequests =>
      _sessionApprovalController.stream;

  /// HOST entry point: call when a push notification carrying a session
  /// `approval_request` is received/opened. Pass the request payload (the same
  /// shape the WebSocket `session:approval_request` event delivers). If the
  /// wallet isn't mounted yet (cold start) the payload is buffered and replayed
  /// when the WalletBloc comes up.
  static void handleSessionApprovalRequest(Map<String, dynamic> payload) {
    if (_sessionApprovalController.hasListener) {
      _sessionApprovalController.add(payload);
    } else {
      _pendingSessionApproval = payload;
    }
  }

  /// Returns and clears any buffered cold-start approval payload.
  static Map<String, dynamic>? consumePendingSessionApproval() {
    final pending = _pendingSessionApproval;
    _pendingSessionApproval = null;
    return pending;
  }

  /// True while this package has a NATIVE screen in front of the Flutter
  /// view — today only the AWS Face Liveness detector, which is a separate
  /// Activity on Android and a presented ViewController on iOS.
  ///
  /// HOST contract: every lifecycle observer in the host must check this
  /// before acting on `inactive`/`hidden`. The detector's own window raises
  /// those states without the app going anywhere, and a host that answers
  /// them with a passcode lock or a route back to its own activity steals
  /// focus, closes the camera, and drops the liveness stream mid-challenge.
  static bool get isPresentingNativeScreen => _nativeScreenDepth > 0;

  /// Counted rather than boolean: a retry can open the next detector before
  /// the previous one's teardown has run, and a flag would clear too early.
  static int _nativeScreenDepth = 0;

  /// Internal — bracketed around a native presentation by the package itself.
  /// Hosts read [isPresentingNativeScreen]; they never set it.
  static void beginNativeScreen() => _nativeScreenDepth++;

  /// Lowers the flag, but not at once.
  ///
  /// The `resumed` lifecycle event arrives *after* the native screen has
  /// closed and the call has returned. Clearing the flag immediately means
  /// that last event finds it already down, and the host locks the screen the
  /// user has just come back to — the very thing the flag exists to prevent.
  static void endNativeScreen() {
    Timer(_nativeScreenGrace, () {
      if (_nativeScreenDepth > 0) _nativeScreenDepth--;
    });
  }

  /// Long enough to cover the trailing lifecycle event, short enough that a
  /// host lock the user actually wants is not deferred noticeably.
  static const Duration _nativeScreenGrace = Duration(milliseconds: 800);

  /// Payment codes delivered out-of-band by the HOST app — a universal link, an
  /// Android app link, a custom-scheme URL, or a notification tap. The wallet UI
  /// listens and opens the payment flow.
  static final StreamController<String> _paymentCodeController =
      StreamController<String>.broadcast();

  /// Buffers a code that arrives before the wallet UI is listening — a cold
  /// start from a link tap, or a link opened while the user is still on the
  /// host's login screen. Drained once via [consumePendingPaymentCode].
  static String? _pendingPaymentCode;

  static Stream<String> get paymentCodes => _paymentCodeController.stream;

  /// HOST entry point: call with every incoming link the OS hands your app.
  ///
  /// Accepts a payment link (`<base>/r/v1/<requestCode>`), the custom-scheme
  /// fallback, a `?code=` query link, or a bare code. The code is validated
  /// against the known namespaces before anything happens, so passing unrelated
  /// links — the rest of your app's deep links included — is safe and cheap:
  /// they are ignored and [handleIncomingLink] returns false.
  ///
  /// Returns true when the link carried a payment code this library took
  /// responsibility for. When the wallet UI is not up yet (cold start, or the
  /// user has not signed in), the code is buffered and replayed as soon as the
  /// wallet mounts — so a link tapped from a closed app still lands on the
  /// payment screen after login.
  ///
  /// ```dart
  /// // app_links / uni_links, both the initial link and the stream
  /// final initial = await appLinks.getInitialLink();
  /// TrydosWallet.handleIncomingLink(initial);
  /// appLinks.uriLinkStream.listen(TrydosWallet.handleIncomingLink);
  /// ```
  static bool handleIncomingLink(Uri? uri) {
    if (uri == null) return false;
    return handlePaymentCode(PaymentLink.extractCode(uri));
  }

  /// [handleIncomingLink] for a link that arrives as a string.
  static bool handleIncomingLinkString(String? link) {
    return handlePaymentCode(PaymentLink.extractCodeFromString(link));
  }

  /// HOST entry point for a bare payment code — for example one carried in a
  /// push notification payload rather than in a URL.
  ///
  /// Returns false, and does nothing, when [code] is not in a known namespace.
  static bool handlePaymentCode(String? code) {
    final normalized = PaymentCode.normalize(code);
    if (!PaymentCode.isResolvable(normalized)) return false;

    if (_paymentCodeController.hasListener) {
      _paymentCodeController.add(normalized);
    } else {
      // Last one wins: if two links arrive before the wallet is up, the most
      // recent is the one the customer is actually looking at.
      _pendingPaymentCode = normalized;
    }
    return true;
  }

  /// Returns and clears any buffered cold-start payment code.
  static String? consumePendingPaymentCode() {
    final pending = _pendingPaymentCode;
    _pendingPaymentCode = null;
    return pending;
  }

  static TrydosWalletConfig get config {
    if (_config == null) {
      throw StateError(
        'TrydosWallet not initialized. Call TrydosWallet.init(config) first.',
      );
    }
    return _config!;
  }

  static ApiClient get apiClient {
    if (_apiClient == null) {
      throw StateError(
        'TrydosWallet not initialized. Call TrydosWallet.init(config) first.',
      );
    }
    return _apiClient!;
  }

  static ApiClient get kycApiClient {
    if (_kycApiClient == null) {
      throw StateError(
        'TrydosWallet not initialized. Call TrydosWallet.init(config) first.',
      );
    }
    return _kycApiClient!;
  }

  /// Initialize the library - call in main() or at app startup.
  static void init(TrydosWalletConfig config) {
    final previousConfig = _config;
    // Compared on the resolved language, so a host re-initializing Kurdish as
    // ('ar', isKurdish: true) while the wallet holds 'ku' is not mistaken for a
    // switch to Arabic — which would echo an 'ar' event back at the host.
    final languageChanged =
        previousConfig != null &&
        previousConfig.effectiveLanguageCode != config.effectiveLanguageCode;

    _applyConfig(config, emitLanguageChanged: languageChanged);
    unawaited(_restorePersistedProfileImageUrl());
    unawaited(loadFcmToken());
  }

  static void _applyConfig(
    TrydosWalletConfig config, {
    bool emitLanguageChanged = false,
  }) {
    _config = config;

    if (_apiClient == null) {
      _apiClient = config.createApiClient();
    } else {
      _apiClient!
        ..updateBaseUrl(config.baseUrl)
        ..updateHeaders(config.headersConfig);
    }

    if (_kycApiClient == null) {
      _kycApiClient = config.createKycApiClient();
    } else {
      _kycApiClient!
        ..updateBaseUrl(config.kycBaseUrl ?? config.baseUrl)
        ..updateHeaders(config.headersConfig);
    }

    if (emitLanguageChanged) {
      // Always the resolved code, so Kurdish reaches the host as 'ku' however
      // it was supplied.
      final language = config.effectiveLanguageCode;
      emitLanguageChangeEvent(
        LanguageChangeEvent(
          language,
          languageName:
              const {
                'en': 'English',
                'ar': 'Arabic',
                'ku': 'Kurdish',
                'tr': 'Turkish',
              }[language] ??
              language,
        ),
      );
    }

    _configChangesController.add(config);
  }

  /// Trigger logout event for the host app.
  static void logout() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();
    emitLogoutEvent(LogoutEvent('user_logout'));
  }

  /// Update the token later (e.g. after login).
  static void updateToken(String? token) {
    if (_config == null) return;
    _applyConfig(
      TrydosWalletConfig(
        baseUrl: _config!.baseUrl,
        kycBaseUrl: _config!.kycBaseUrl,
        token: token,
        languageCode: _config!.languageCode,
        isKurdish: _config!.isKurdish,
        applicationVersion: _config!.applicationVersion,
        debug: _config!.debug,
        firstName: _config!.firstName,
        refreshToken: _config!.refreshToken,
        lastName: _config!.lastName,
        email: _config!.email,
        clientIp: _config!.clientIp,
        phoneNumber: _config!.phoneNumber,
        profileImageUrl: _config!.profileImageUrl,
        userSubtitle: _config!.userSubtitle,
        isVerified: _config!.isVerified,
        isPhoneVerified: _config!.isPhoneVerified,
        isAccountActive: _config!.isAccountActive,
        isTwoFactorEnabled: _config!.isTwoFactorEnabled,
        memberSince: _config!.memberSince,
        skipSplash: _config!.skipSplash,
        disableWalletOverscrollIndicator:
            _config!.disableWalletOverscrollIndicator,
      ),
    );
  }

  /// Update the language later.
  static void updateLanguage(String languageCode, {bool? isKurdish}) {
    if (_config == null) return;
    final kurdish = isKurdish ?? (languageCode == 'ku');
    _applyConfig(
      TrydosWalletConfig(
        baseUrl: _config!.baseUrl,
        kycBaseUrl: _config!.kycBaseUrl,
        token: _config!.token,
        languageCode: languageCode,
        isKurdish: kurdish,
        applicationVersion: _config!.applicationVersion,
        debug: _config!.debug,
        refreshToken: _config!.refreshToken,
        firstName: _config!.firstName,
        lastName: _config!.lastName,
        email: _config!.email,
        phoneNumber: _config!.phoneNumber,
        profileImageUrl: _config!.profileImageUrl,
        userSubtitle: _config!.userSubtitle,
        clientIp: _config!.clientIp,
        isVerified: _config!.isVerified,
        isPhoneVerified: _config!.isPhoneVerified,
        isAccountActive: _config!.isAccountActive,
        isTwoFactorEnabled: _config!.isTwoFactorEnabled,
        memberSince: _config!.memberSince,
        skipSplash: _config!.skipSplash,
        disableWalletOverscrollIndicator:
            _config!.disableWalletOverscrollIndicator,
      ),
      emitLanguageChanged: true,
    );
  }

  /// Update user info later.
  static void updateUserInfo({
    String? firstName,
    String? lastName,
    String? displayId,
    String? email,
    String? clientIp,
    String? phoneNumber,
    String? refreshToken,
    String? profileImageUrl,
    String? userSubtitle,
    bool? isVerified,
    bool? isPhoneVerified,
    bool? isAccountActive,
    bool? isTwoFactorEnabled,
    DateTime? memberSince,
  }) {
    if (_config == null) return;
    final resolvedProfileImageUrl = profileImageUrl ?? _config!.profileImageUrl;
    _applyConfig(
      TrydosWalletConfig(
        baseUrl: _config!.baseUrl,
        kycBaseUrl: _config!.kycBaseUrl,
        token: _config!.token,
        languageCode: _config!.languageCode,
        isKurdish: _config!.isKurdish,
        applicationVersion: _config!.applicationVersion,
        debug: _config!.debug,
        firstName: firstName ?? _config!.firstName,
        displayId: displayId ?? _config!.displayId,
        lastName: lastName ?? _config!.lastName,
        refreshToken: refreshToken ?? _config!.refreshToken,
        email: email ?? _config!.email,
        phoneNumber: phoneNumber ?? _config!.phoneNumber,
        profileImageUrl: resolvedProfileImageUrl,
        userSubtitle: userSubtitle ?? _config!.userSubtitle,
        clientIp: clientIp ?? _config!.clientIp,
        isVerified: isVerified ?? _config!.isVerified,
        isPhoneVerified: isPhoneVerified ?? _config!.isPhoneVerified,
        isAccountActive: isAccountActive ?? _config!.isAccountActive,
        isTwoFactorEnabled: isTwoFactorEnabled ?? _config!.isTwoFactorEnabled,
        memberSince: memberSince ?? _config!.memberSince,
        skipSplash: _config!.skipSplash,
        disableWalletOverscrollIndicator:
            _config!.disableWalletOverscrollIndicator,
      ),
    );

    unawaited(_persistProfileImageUrl(resolvedProfileImageUrl));
  }

  /// Last known FCM token (in-memory). Returns null until [setFcmToken] runs or
  /// [loadFcmToken] restores it from storage.
  static String? get fcmToken => _fcmToken;

  /// HOST entry point: call whenever Firebase creates or refreshes the FCM
  /// token (`onTokenRefresh` / after `getToken()`). Persists it to
  /// SharedPreferences and caches it in memory. Pass null/empty to clear it
  /// (e.g. on logout).
  static Future<void> setFcmToken(String? token) async {
    final normalized = token?.trim();
    _fcmToken = (normalized == null || normalized.isEmpty) ? null : normalized;

    // The in-memory value above is already updated; persistence is best-effort.
    final prefs = await _prefs();
    if (prefs == null) return;

    if (_fcmToken == null) {
      await prefs.remove(_fcmTokenPrefKey);
    } else {
      // An FCM registration token is a push *delivery address*, not a
      // credential: it grants nothing without the project's server key, and
      // Firebase rotates it on reinstall. Plaintext prefs are the standard
      // place for it — secure storage would add a native dependency for no
      // security gain. Auth tokens are never persisted here.
      // nosemgrep: trydos-secret-in-shared-preferences
      await prefs.setString(_fcmTokenPrefKey, _fcmToken!);
    }
  }

  /// Reads the persisted FCM token from SharedPreferences into the in-memory
  /// cache and returns it (null if none stored).
  static Future<String?> loadFcmToken() async {
    final prefs = await _prefs();
    if (prefs == null) return _fcmToken;

    final stored = prefs.getString(_fcmTokenPrefKey)?.trim();
    _fcmToken = (stored == null || stored.isEmpty) ? null : stored;
    return _fcmToken;
  }

  /// SharedPreferences handle, or null when the platform store is unavailable.
  ///
  /// Every caller here is a best-effort cache read/write reached through
  /// `unawaited(...)`, so a throw would surface as an *unhandled* async error
  /// in the host app's zone — reported as a crash by Crashlytics/Sentry even
  /// though nothing the user cares about failed. Degrade quietly instead.
  static Future<SharedPreferences?> _prefs() async {
    try {
      return await SharedPreferences.getInstance();
    } catch (e) {
      if (kDebugMode) {
        debugPrint('[TrydosWallet] SharedPreferences unavailable: $e');
      }
      return null;
    }
  }

  static Future<void> _persistProfileImageUrl(String? profileImageUrl) async {
    final prefs = await _prefs();
    if (prefs == null) return;

    final normalizedValue = profileImageUrl?.trim();
    if (normalizedValue == null || normalizedValue.isEmpty) {
      await prefs.remove(_profileImageUrlPrefKey);
      return;
    }

    await prefs.setString(_profileImageUrlPrefKey, normalizedValue);
  }

  static Future<void> _restorePersistedProfileImageUrl() async {
    if (_config == null) return;

    final prefs = await _prefs();
    if (prefs == null) return;
    if (!prefs.containsKey(_profileImageUrlPrefKey)) return;

    final persistedValue = prefs.getString(_profileImageUrlPrefKey);
    final normalizedValue =
        (persistedValue == null || persistedValue.trim().isEmpty)
        ? null
        : persistedValue.trim();

    if (_config!.profileImageUrl == normalizedValue) return;

    _applyConfig(
      TrydosWalletConfig(
        baseUrl: _config!.baseUrl,
        kycBaseUrl: _config!.kycBaseUrl,
        token: _config!.token,
        refreshToken: _config!.refreshToken,
        languageCode: _config!.languageCode,
        isKurdish: _config!.isKurdish,
        applicationVersion: _config!.applicationVersion,
        debug: _config!.debug,
        firstName: _config!.firstName,
        lastName: _config!.lastName,
        email: _config!.email,
        phoneNumber: _config!.phoneNumber,
        clientIp: _config!.clientIp,
        profileImageUrl: normalizedValue,
        userSubtitle: _config!.userSubtitle,
        isVerified: _config!.isVerified,
        isPhoneVerified: _config!.isPhoneVerified,
        isAccountActive: _config!.isAccountActive,
        isTwoFactorEnabled: _config!.isTwoFactorEnabled,
        memberSince: _config!.memberSince,
        skipSplash: _config!.skipSplash,
        disableWalletOverscrollIndicator:
            _config!.disableWalletOverscrollIndicator,
      ),
    );
  }
}
