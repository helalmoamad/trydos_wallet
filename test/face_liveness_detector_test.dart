import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trydos_wallet/trydos_wallet.dart';

/// عقد القناة بين Dart والكاشف الأصلي (أندرويد/iOS).
///
/// ما يُفحَص هنا ليس تفاصيل تنفيذ: اللغة واللوحة وإلغاء شاشة البدء تعبر
/// القناة فعلاً، وأكواد الأخطاء تُترجم لما تتفرّع عليه الشاشة، وراية الشاشة
/// الأصلية تُرفع وتُخفَض — وهي الراية التي يعتمد عليها المضيف لئلا يقفل
/// التطبيق أثناء البثّ.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(PlatformFaceLivenessDetector.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;

  /// يردّ على `present` بما يُطلب منه: نجاحاً أو خطأً بكودٍ معيّن.
  void mockNative({String? errorCode}) {
    calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'present' && errorCode != null) {
        throw PlatformException(code: errorCode, message: 'mock');
      }
      return null;
    });
  }

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    // الراية تبقى مرفوعة 800ms بعد كل عرض (انظر الاختبار أدناه)، وهي حالة
    // ساكنة مشتركة — فتُترك لتهبط لئلّا تسرّب إلى الاختبار التالي.
    if (TrydosWallet.isPresentingNativeScreen) {
      await Future<void>.delayed(const Duration(milliseconds: 900));
    }
  });

  Future<void> present(
    PlatformFaceLivenessDetector detector, {
    String languageTag = 'ar',
    Map<String, int> palette = const {'primary': 0xFF388CFF},
    bool disableStartView = true,
  }) {
    return detector.present(
      sessionId: 'aws-session',
      region: 'us-east-1',
      languageTag: languageTag,
      palette: palette,
      disableStartView: disableStartView,
      credentialsProvider: () async => KycAwsCredentials.fromJson(const {
        'accessKeyId': 'ASIAEXAMPLE',
        'secretAccessKey': 'secret',
        'sessionToken': 'token',
        'expiration': '2030-01-01T00:00:00Z',
      }),
    );
  }

  group('PlatformFaceLivenessDetector', () {
    test('يمرّر اللغة واللوحة وإلغاء شاشة البدء إلى الأصلي', () async {
      mockNative();
      await present(PlatformFaceLivenessDetector(channel: channel));

      final args = Map<String, dynamic>.from(
        calls.single.arguments as Map<Object?, Object?>,
      );
      expect(calls.single.method, 'present');
      expect(args['sessionId'], 'aws-session');
      expect(args['region'], 'us-east-1');
      // بدونها تبقى شاشة AWS إنجليزية مهما اختار المستخدم: موارد الأصلي
      // تُحسم بلغة النظام لا بلغة تطبيق Flutter.
      expect(args['languageTag'], 'ar');
      expect(args['palette'], {'primary': 0xFF388CFF});
      expect(args['disableStartView'], isTrue);
    });

    test('يرفع راية الشاشة الأصلية أثناء العمل', () async {
      mockNative();
      expect(TrydosWallet.isPresentingNativeScreen, isFalse);

      bool? duringPresent;
      messenger.setMockMethodCallHandler(channel, (call) async {
        duringPresent = TrydosWallet.isPresentingNativeScreen;
        return null;
      });
      await present(PlatformFaceLivenessDetector(channel: channel));

      expect(duringPresent, isTrue);
    });

    test('تبقى الراية مرفوعة لحظةً بعد العودة ثم تُخفَض', () async {
      mockNative();
      await present(PlatformFaceLivenessDetector(channel: channel));

      // حدث `resumed` يصل **بعد** انتهاء النداء. لو خُفِضت فوراً لوجده
      // المضيفُ مخفوضاً فقفل الشاشة التي عاد إليها المستخدم للتوّ.
      expect(TrydosWallet.isPresentingNativeScreen, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(TrydosWallet.isPresentingNativeScreen, isFalse);
    });

    test('تُخفَض الراية حتى لو فشل التحدّي', () async {
      mockNative(errorCode: 'SETUP_FAILED');
      await expectLater(
        present(PlatformFaceLivenessDetector(channel: channel)),
        throwsA(isA<FaceLivenessException>()),
      );
      // لو بقيت مرفوعة لعطّل المضيف قفل الخمول إلى الأبد.
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(TrydosWallet.isPresentingNativeScreen, isFalse);
    });

    test('الجلسة المحروقة تُترجَم إلى sessionSpent لا إلى فشل تهيئة', () async {
      mockNative(errorCode: 'SESSION_SPENT');
      await expectLater(
        present(PlatformFaceLivenessDetector(channel: channel)),
        throwsA(
          isA<FaceLivenessException>().having(
            (e) => e.kind,
            'kind',
            FaceLivenessErrorKind.sessionSpent,
          ),
        ),
      );
    });

    test('يترجم بقيّة الأكواد لما تتفرّع عليه الشاشة', () async {
      final expected = <String, FaceLivenessErrorKind>{
        'CAMERA_PERMISSION': FaceLivenessErrorKind.cameraBlocked,
        'CAMERA_BLOCKED': FaceLivenessErrorKind.cameraBlocked,
        'CAMERA_TOO_SLOW': FaceLivenessErrorKind.cameraTooSlow,
        'LANDSCAPE': FaceLivenessErrorKind.landscape,
        'CANCELLED': FaceLivenessErrorKind.cancelled,
        'WHAT_IS_THIS': FaceLivenessErrorKind.setupFailed,
      };

      for (final entry in expected.entries) {
        mockNative(errorCode: entry.key);
        await expectLater(
          present(PlatformFaceLivenessDetector(channel: channel)),
          throwsA(
            isA<FaceLivenessException>().having(
              (e) => e.kind,
              entry.key,
              entry.value,
            ),
          ),
        );
      }
    });

    test('مضيف بلا الجزء الأصلي: غير متاح بدل انفجار', () async {
      calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw MissingPluginException('no native side');
      });
      final detector = PlatformFaceLivenessDetector(channel: channel);

      expect(await detector.isAvailable(), isFalse);
      // وإن استُدعي رغم ذلك، يفشل فشلاً مفهوماً لا يعلّق الكاميرا.
      await expectLater(
        present(detector),
        throwsA(
          isA<FaceLivenessException>().having(
            (e) => e.kind,
            'kind',
            FaceLivenessErrorKind.setupFailed,
          ),
        ),
      );
    });

    test('ردٌّ لا يأتي أبداً ينتهي بخطأ لا بانتظار أبديّ', () {
      // حدث فعلاً: المضيف ابتلع نتيجة النشاط، فاكتمل التحدّي ولم يصل جوابه —
      // وبلا هذه المهلة تنتظر الشاشة إلى الأبد على تحدٍّ نجح، بيضاءَ بلا
      // رسالة ولا إعادة محاولة.
      return fakeAsync((async) {
        calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(
          channel,
          // لا تُكمل أبداً.
          (call) => Completer<Object?>().future,
        );

        Object? thrown;
        present(
          PlatformFaceLivenessDetector(channel: channel),
        ).catchError((Object e) => thrown = e);

        async.elapse(const Duration(seconds: 89));
        expect(thrown, isNull, reason: 'لا تُقطع جولة ما زالت تعمل');

        async.elapse(const Duration(seconds: 2));
        expect(
          thrown,
          isA<FaceLivenessException>().having(
            (e) => e.kind,
            'kind',
            FaceLivenessErrorKind.setupFailed,
          ),
        );
      });
    });

    test('الاعتمادات تُخدَم أثناء الجولة وتُرفض بعدها', () async {
      const codec = StandardMethodCodec();

      /// يحاكي سؤال الأصلي عن اعتمادات STS عبر القناة.
      Future<Object?> askForCredentials() async {
        Object? reply;
        await messenger.handlePlatformMessage(
          PlatformFaceLivenessDetector.channelName,
          codec.encodeMethodCall(const MethodCall('getCredentials')),
          (data) => reply = data == null ? null : codec.decodeEnvelope(data),
        );
        return reply;
      }

      Object? served;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'present') served = await askForCredentials();
        return null;
      });

      await present(PlatformFaceLivenessDetector(channel: channel));

      // الـ SDK قد يسأل أكثر من مرّة: نافذة الـ 900 ثانية قد تُغلق أثناء
      // التحدّي، ولكل سؤال جلبٌ جديد.
      expect(
        Map<String, dynamic>.from(served! as Map<Object?, Object?>),
        containsPair('accessKeyId', 'ASIAEXAMPLE'),
      );

      // وسؤالٌ بعد انتهاء الجولة لا مزوّد شرعي له، فيُرفض بدل أن يُخدَم.
      await expectLater(askForCredentials(), throwsA(isA<PlatformException>()));
    });
  });
}
