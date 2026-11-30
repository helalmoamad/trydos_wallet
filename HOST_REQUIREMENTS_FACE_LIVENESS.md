# ما على التطبيق المضيف فعله — مرحلة التحقق بالوجه (AWS Face Liveness)

> **إلى:** فريق التطبيق المضيف لحزمة `trydos_wallet`
> **من:** فريق الحزمة
> **التاريخ:** 2026-11-29
> **المرجع:** `AWS_FACE_LIVENESS_PORTING_GUIDE.md` §8 — وهو ملفّكم أنتم

---

## 1. المطلوب الآن: سطر واحد في موضعين

مرحلة التحقق بالوجه في KYC تفتح **نشاطاً أصلياً منفصلاً** (شاشة AWS)، فيُبلّغ
Flutter عن `inactive` ثم `hidden` ثم `paused` — **والتطبيق لم يذهب إلى
الخلفية**. وأيّ منطق يعتبر ذلك خلفيةً يُفسد جلسة البثّ.

عندكم الحارس موجود أصلاً، لكنه يفحص **رايتكم** الخاصّة بمسار «نسيت رمز
المرور»:

```dart
// lib/services/security_service.dart:104
if (FaceLivenessChannel.isPresenting) return;
```

ومسار **تسجيل** KYC في المحفظة يفتح الكاشف عبر **قناة الحزمة**، لا عبر
`FaceLivenessChannel` عندكم. فتبقى رايتكم `false`، ولا يفيد الحارس، ويمضي
`hideContent`.

### التعديل

```dart
import 'package:trydos_wallet/trydos_wallet.dart';

// شاشة أصلية في المقدّمة — ليست خلفية. الرايتان لازمتان:
// الأولى لمسار reverify عندكم، والثانية لمسار التسجيل في المحفظة.
if (FaceLivenessChannel.isPresenting ||
    TrydosWallet.isPresentingNativeScreen) {
  return;
}
```

**الموضعان المعروفان:**

| الملف | السطر | ما يفعله اليوم |
|---|---|---|
| `lib/services/security_service.dart` (داخل `LifecycleObserver`) | **104** | `FLAG_SECURE` + طبقة سوداء فوق النافذة |
| `lib/core/utils/app_lifecycle_manager.dart` | **36** | قفل رمز المرور |

**وابحثوا عن ثالث.** دليلكم نفسه يقول إنّكم غفلتم عن مراقب ثانٍ يوماً كاملاً،
ويعدّ ثلاثة عادةً: مدير دورة الحياة · خدمة الحماية · **مؤقّت القفل بالخمول**.
القاعدة: كل من يستمع إلى `didChangeAppLifecycleState`، أو إلى مؤقّت خمول، أو
إلى `onUserInteraction`، يفحص الرايتين قبل أن يفعل شيئاً.

> **تصويب منكم نأخذ به:** في مؤقّت الخمول لا يكفي التجاهل — **أعيدوا
> الجدولة**: `_schedule(kIdleLockTimeout); return;`. والإلغاء المجرّد يترك
> المستخدم بلا قفل بعد عودته من شاشة دامت دقيقة. هذا أصحّ من نصّ طلبنا الأول.

---

## 2. الدليل — من سجلّ جهاز حقيقي (2026-11-29)

```
12:07:25.242  flutter : [KYC] ✓ liveness-aws  aws=8517…f9e7 region=us-east-1
12:07:25.257  ActivityTaskManager: START com.rdb.www/com.trydos.trydos_wallet.FaceLivenessActivity
12:07:25.282  flutter : 🔄 App Lifecycle: resumed → inactive
12:07:25.303  SecurityService: تم استدعاء hideContent من Flutter      ← هنا العطل
12:07:25.305  SecurityService: تم تفعيل FLAG_SECURE
12:07:25.306  SecurityService: تم إخفاء المحتوى بإضافة Overlay
12:07:26.497  flutter : 👁️ App Hidden   → hideContent (ثانيةً)
12:07:26.500  flutter : ⏸️ App Paused    → hideContent (ثالثةً)
```

ثلاث نداءات `hideContent` في 1.3 ثانية حول فتح الشاشة، **ولا سطر «تجاهُل — كاشف
الوجه في المقدّمة»** واحد. والنتيجة على الجهاز: شاشة AWS تُفتح، الكاميرا تعمل،
ولا يُطلب أي اعتماد ولا يُكتشف وجه — ثم لا شيء.

والسبب موصوف بقلمكم في تعليق `security_service.dart` نفسه:

> «تبديل `FLAG_SECURE` وإضافة/إزالة الطبقة السوداء **يعبث بنوافذ التطبيق أثناء
> بثّ حيّ إلى AWS**، وجلسة البثّ أحادية الاستخدام.»

---

## 3. ملاحظة على الراية: لها ذيل 800 مللي ثانية — لا تختصروه

`TrydosWallet.isPresentingNativeScreen` تبقى `true` لمدة **800 مللي ثانية بعد**
عودة الكاشف. هذا مقصود: حدث `resumed` يصل **بعد** انتهاء النداء، ولو هبطت
الراية فوراً لوجدها المضيف مخفوضةً على آخر حدث فقفل الشاشة التي عاد المستخدم
إليها للتوّ. (نفس ما ينصّ عليه دليلكم §6.1.)

فلا تنتظروا سقوطها لتبدأوا شيئاً، ولا تستبدلوها بفحصٍ لحظيّ خاصّ بكم.

---

## 4. شروط البناء

### أندرويد — **مستوفاة عندكم أصلاً، للعلم فقط**

قرأتُ `android/app/build.gradle.kts` في تطبيقكم: Java 17 ✓ · إزالة السكّر
مُفعَّلة مع `desugar_jdk_libs:2.1.4` ✓ · `compileSdk`/`minSdk` من إعدادات
Flutter وتعليقكم يقرّ بأنّ 36/24 متوفّران ✓. فلا شيء عليكم هنا.

الحزمة تُسجّل `FaceLivenessActivity` وإذن الكاميرا في manifest الخاص بها،
وتثبّت الاتجاه عمودياً بنفسها. ما تفرضه على مشروعكم: `minSdk ≥ 24`،
`compileSdk 36`، Java 17، وإزالة السكّر — إن تراجع أيّ منها كسر البناء.

### iOS — **مطلوب، ولم يُنجَز بعد**

`amplify-ui-swift-liveness` حزمة Swift **لا يستطيع CocoaPods جلبها**، فتُضاف من
Xcode يدوياً في مشروع المضيف:

1. `File ▸ Add Package Dependencies…`
2. `https://github.com/aws-amplify/amplify-ui-swift-liveness` — الإصدار **1.2+**
   (أقلّ منه لا يملك `disableStartView` ولا يُترجم)
3. أضف `FaceLiveness` إلى هدف التطبيق
4. `NSCameraUsageDescription` في `Info.plist`
5. أدنى إصدار iOS: **14.0**

وقبل إضافتها يجيب الكاشف `isAvailable = false` **بتصميم**، فتُخبرون المستخدم
مقدّماً بدل أن يفشل بعد أن يصوّر هويّته.

> جانب iOS في الحزمة **لم يُترجَم قطّ** مقابل الحزمة الحقيقية (لا ماك عندنا)،
> وتواقيعه مكتوبة على وثائق 1.2+. أوّل بناء على ماك هو ما سيحكم عليها، وأبلغونا
> بأي خطأ ترجمة.

---

## 5. كيف تتحقّقون أنّه عمل

```bash
adb logcat -c && adb logcat | grep -aE "TrydosLiveness|\[KYC\]|hideContent"
```

**التسلسل المنتظر:**

```
[KYC] ✓ light gate passed
[KYC] ▶ liveness attempt
[KYC] ✓ liveness-aws  aws=…  region=us-east-1
[KYC] · native detector opening
TrydosLiveness: challenge starting session=…… region=us-east-1 locale=ar
TrydosLiveness: showing the challenge, startView disabled=true
TrydosLiveness: asking Dart for credentials
[KYC] · liveness-credentials →
[KYC] ✓ liveness-credentials
TrydosLiveness: credentials served, expiring …
TrydosLiveness: challenge completed — the verdict comes from the server
```

**علامتان على أنّ التعديل لم يُطبَّق:**
- ظهور `hideContent` بعد `native detector opening`.
- توقّف التسلسل عند `showing the challenge` بلا `asking Dart for credentials`.

وإن توقّف هناك، فالحزمة تُنهي الشاشة من نفسها بعد 45 ثانية برسالة «لم نتمكّن من
بدء التحقق من الحيوية» بدل أن تُترك الكاميرا معلّقة — فلن تعود الشاشة ميّتة في
كل الأحوال، لكن الجلسة تُهدر.

---

## 6. ما لا يجب فعله أثناء عمل الكاشف

- لا قفل رمز مرور، ولا `FLAG_SECURE`، ولا طبقة إخفاء، ولا انتقال مسارات.
- لا `TrydosWallet.logout()` ولا تحديث توكن يُبطل الجلسة.
- لا فتح كاميرا أخرى: مستهلكان لنفس الكاميرا يُفشلان الجلسة.
- لا تدوير الشاشة: AWS يفشل أفقياً بـ `MOBILE_LANDSCAPE_ERROR` (الحزمة تثبّت
  الاتجاه بنفسها، فلا تُجبروه من جهتكم).

**ولماذا كل هذا الحزم:** جلسة AWS **أحادية الاستخدام ومدفوعة**. كل انقطاع يحرق
جلسة ويُجبر المستخدم على البدء من جديد، وكل محاولة فاشلة تكلّف مالاً.

---

## 7. قائمة تحقّق

- [ ] `TrydosWallet.isPresentingNativeScreen` مفحوصة في `security_service.dart`
- [ ] ومفحوصة في `app_lifecycle_manager.dart`
- [ ] البحث عن مراقب ثالث (مؤقّت الخمول) وفحصها فيه
- [ ] `minSdk 24` · `compileSdk 36` · Java 17 · إزالة السكّر مُفعَّلة
- [ ] iOS: حزمة Swift مضافة + `NSCameraUsageDescription` + iOS 14
- [ ] تجربة على جهاز، والسجلّ يُظهر `credentials served`
