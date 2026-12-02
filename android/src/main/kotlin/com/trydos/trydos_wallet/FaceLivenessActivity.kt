package com.trydos.trydos_wallet

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color
import androidx.core.content.ContextCompat
import com.amplifyframework.auth.AWSCredentials
import com.amplifyframework.auth.AWSCredentialsProvider
import com.amplifyframework.auth.AWSTemporaryCredentials
import com.amplifyframework.auth.AuthException
import com.amplifyframework.core.Action
import com.amplifyframework.core.Consumer
import com.amplifyframework.ui.liveness.model.FaceLivenessDetectionException
import com.amplifyframework.ui.liveness.ui.FaceLivenessDetector
import java.util.Locale
// The SDK wants Smithy's Instant, not java.time's. Aliased so the difference
// is visible at the call site rather than hidden behind the same short name.
import aws.smithy.kotlin.runtime.time.Instant as SmithyInstant

/**
 * Hosts the Amplify UI Face Liveness challenge full screen.
 *
 * Full screen is not a layout preference. The challenge detects a live person
 * partly by casting a sequence of coloured lights on their face and reading
 * the reflection, so shrinking it into a card inside the app would dim that
 * light and push the pass rate down. AWS documents the oval and the lights as
 * accuracy features that cannot be customised; colours, fonts and every
 * string can be, and are — see [applyTheme] and `liveness_strings.xml`.
 *
 * The activity finishes as soon as the challenge ends. It never decides
 * whether the person passed — Dart reads that verdict from the server.
 */
class FaceLivenessActivity : ComponentActivity() {

    private lateinit var sessionId: String
    private lateinit var region: String
    private var disableStartView: Boolean = false

    /** Guards the second of the two paths that can reach [showChallenge]. */
    private var challengeShown = false

    // ── The three parameters that must not be rebuilt ────────────────────────
    //
    // An AWS liveness session is single-use. Built inside `setContent`, each
    // of these is a fresh instance on every recomposition, so Compose sees new
    // identities, restarts the component, and opens a *second* stream on the
    // same spent sessionId — which AWS refuses with "Liveness session is in
    // progress".
    //
    // `remember` is not enough: onComplete is an `Action` and onError a
    // `Consumer`, and the SAM conversion happens at the call site, producing a
    // new object despite the remembering. They have to be fields.

    private val credentials: AWSCredentialsProvider<AWSCredentials> by lazy {
        DartCredentialsProvider()
    }

    private val onChallengeComplete = Action {
        // The challenge ran to the end. The verdict lives on the server;
        // Dart fetches it next.
        Log.i(TAG, "challenge completed — the verdict comes from the server")
        stall.removeCallbacksAndMessages(null)
        // Straight to the plugin: the activity result alone can be swallowed
        // by the host. setResult still runs, as the fallback.
        TrydosWalletPlugin.presenter?.reportChallengeResult(null, null)
        setResult(Activity.RESULT_OK)
        finish()
    }

    private val onChallengeError = Consumer<FaceLivenessDetectionException> { error ->
        val detail = describe(error)
        Log.e(TAG, "challenge failed: $detail")
        stall.removeCallbacksAndMessages(null)
        finishWithError(mapErrorCode(detail), detail)
    }

    /**
     * Ends a challenge that reports neither completion nor failure.
     *
     * Observed on a real device: the component opened the camera and started
     * its encoder, then sat there — no verdict, no error, and the user left
     * staring at a live preview with nothing to retry. Whatever stalls (a
     * websocket that never opens, a credentials call that never returns), the
     * screen must come back with something Dart can act on.
     */
    private val stall = Handler(Looper.getMainLooper())

    private val cameraPermission =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (granted) {
                showChallenge()
            } else {
                finishWithError(
                    TrydosWalletPlugin.ERROR_CAMERA,
                    "Camera permission is required for the liveness check."
                )
            }
        }

    /**
     * Runs the challenge in the app's language rather than the device's.
     *
     * Android resolves resources by system locale, and a Flutter app changes
     * its language internally without touching that. Left alone, a user
     * reading the wallet in Arabic meets an English liveness screen.
     *
     * The language arrives through a static field because this runs before
     * the Intent is available.
     */
    override fun attachBaseContext(newBase: Context) {
        val tag = pendingLanguageTag.ifEmpty { "en" }
        val locale = Locale.forLanguageTag(tag)
        Locale.setDefault(locale)
        val config = Configuration(newBase.resources.configuration).apply {
            setLocale(locale)
            setLayoutDirection(locale)
        }
        super.attachBaseContext(newBase.createConfigurationContext(config))
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Recreated after a process or configuration kill. The sessionId this
        // screen was handed has already been spent by the run that died, and
        // re-presenting it only earns a rejection from AWS.
        if (savedInstanceState != null) {
            finishWithError(
                TrydosWalletPlugin.ERROR_SETUP,
                "Screen recreated; its AWS session is spent."
            )
            return
        }

        sessionId = intent.getStringExtra(EXTRA_SESSION_ID).orEmpty()
        region = intent.getStringExtra(EXTRA_REGION).orEmpty()
        disableStartView = intent.getBooleanExtra(EXTRA_DISABLE_START_VIEW, false)
        if (sessionId.isEmpty() || region.isEmpty()) {
            finishWithError(
                TrydosWalletPlugin.ERROR_SETUP,
                "Missing liveness session details."
            )
            return
        }

        markAlive()
        markedAlive = true
        // Only the first characters of the session id: enough to line this up
        // against the server's log, not enough to be a credential in a log
        // file someone else can read.
        Log.i(
            TAG,
            "challenge starting session=${sessionId.take(8)}… region=$region " +
                "locale=${pendingLanguageTag.ifEmpty { "en" }}"
        )

        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.CAMERA
        ) == PackageManager.PERMISSION_GRANTED

        if (granted) showChallenge() else cameraPermission.launch(Manifest.permission.CAMERA)
    }

    private fun showChallenge() {
        // Some devices deliver the permission result *and* resume the
        // activity, taking both paths into here.
        if (challengeShown) {
            Log.w(TAG, "showChallenge ignored — already running on this session")
            return
        }
        challengeShown = true
        Log.i(TAG, "showing the challenge, startView disabled=$disableStartView")

        stall.postDelayed({
            Log.e(TAG, "no verdict and no error after ${STALL_TIMEOUT_MS}ms — giving up")
            finishWithError(
                TrydosWalletPlugin.ERROR_SETUP,
                "The liveness challenge never reported a result."
            )
        }, STALL_TIMEOUT_MS)

        setContent {
            applyTheme {
                FaceLivenessDetector(
                    sessionId = sessionId,
                    region = region,
                    credentialsProvider = credentials,
                    disableStartView = disableStartView,
                    onComplete = onChallengeComplete,
                    onError = onChallengeError,
                )
            }
        }
    }

    /**
     * The host's palette, passed over the channel.
     *
     * AWS fixes the oval and the lights; everything else is ours, so a wallet
     * does not hand its user a screen in somebody else's colours.
     */
    @androidx.compose.runtime.Composable
    private fun applyTheme(content: @androidx.compose.runtime.Composable () -> Unit) {
        val palette = pendingPalette
        if (palette.isEmpty()) {
            // No palette: leave the component's own theme alone. Its oval,
            // scrim and hints then draw in the colours AWS ships and tested,
            // which is the comparison to reach for when a branded run looks
            // wrong — a white surface can leave the oval drawn but invisible.
            Log.i(TAG, "no palette given — using the component's own theme")
            content()
            return
        }
        // Read as Number, never cast to Int: an opaque ARGB colour such as
        // 0xFF388CFF is larger than Int.MAX_VALUE, so Flutter's codec sends
        // it as a Long. Casting that to Int threw ClassCastException here and
        // took the whole host app down the moment the challenge opened.
        // toLong().toInt() keeps the low 32 bits, which is the ARGB pattern.
        fun colour(key: String, fallback: Color): Color {
            val raw = palette[key] as? Number ?: return fallback
            return Color(raw.toLong().toInt())
        }

        MaterialTheme(
            colorScheme = lightColorScheme(
                primary = colour("primary", Color(0xFF2E4C8E)),
                onPrimary = colour("onPrimary", Color.White),
                secondary = colour("secondary", Color(0xFFF5C542)),
                onSecondary = colour("onSecondary", Color(0xFF1D1D1D)),
                background = colour("background", Color.White),
                onBackground = colour("onBackground", Color(0xFF1D1D1D)),
                surface = colour("surface", Color.White),
                onSurface = colour("onSurface", Color(0xFF1D1D1D)),
                error = colour("error", Color(0xFFFF5F61)),
                onError = colour("onError", Color.White),
            ),
            content = content,
        )
    }

    /**
     * Serves the SDK from Dart, which holds the user's token and the Worker's
     * address. Called again whenever the ~900 s credentials lapse mid-run.
     */
    private inner class DartCredentialsProvider : AWSCredentialsProvider<AWSCredentials> {
        override fun fetchAWSCredentials(
            onSuccess: Consumer<AWSCredentials>,
            onError: Consumer<AuthException>
        ) {
            Log.i(TAG, "the SDK asked for credentials")
            // The plugin that presented this screen — not whichever engine
            // attached last. See TrydosWalletPlugin.presenter.
            val plugin = TrydosWalletPlugin.presenter
            if (plugin == null) {
                Log.e(TAG, "no presenting plugin — cannot reach Dart for credentials")
                onError.accept(credentialsError("The wallet plugin is not attached."))
                return
            }

            plugin.fetchCredentials { map, failure ->
                if (map == null) {
                    Log.e(TAG, "credentials refused: $failure")
                    onError.accept(
                        credentialsError(failure ?: "Could not issue liveness credentials.")
                    )
                    return@fetchCredentials
                }

                val accessKeyId = map["accessKeyId"] as? String
                val secretAccessKey = map["secretAccessKey"] as? String
                val sessionToken = map["sessionToken"] as? String
                if (accessKeyId.isNullOrEmpty() ||
                    secretAccessKey.isNullOrEmpty() ||
                    sessionToken.isNullOrEmpty()
                ) {
                    onError.accept(credentialsError("Incomplete STS credentials."))
                    return@fetchCredentials
                }

                // An unparsable or absent expiry is treated as "already past",
                // so the SDK refreshes rather than trusting credentials whose
                // lifetime we cannot vouch for.
                val expiration = (map["expiration"] as? String)
                    ?.let { runCatching { SmithyInstant.fromIso8601(it) }.getOrNull() }
                    ?: SmithyInstant.now()

                Log.i(TAG, "credentials served, expiring $expiration")
                onSuccess.accept(
                    AWSTemporaryCredentials(
                        accessKeyId,
                        secretAccessKey,
                        sessionToken,
                        expiration
                    )
                )
            }
        }

        private fun credentialsError(message: String) =
            AuthException(message, "Check the liveness credentials endpoint.")
    }

    /**
     * Unpacks a failure into something a log reader can act on.
     *
     * `FaceLivenessDetectionException` does not override `toString()`, so the
     * default prints an object identity — `…model.FaceLivenessDetectionException@2dd94a7`
     * — and every failure looks alike. Reflection is used deliberately: it
     * survives Amplify reshaping the type between versions, where naming its
     * fields would not.
     */
    private fun describe(error: Any?): String {
        if (error == null) return "null error"
        val parts = mutableListOf(error::class.java.name)

        if (error is Throwable) {
            parts += "message=${error.message ?: "(none)"}"
            var cause = error.cause
            var depth = 0
            while (cause != null && depth < 4) {
                parts += "cause[$depth]=${cause::class.java.name}: ${cause.message}"
                cause = cause.cause
                depth++
            }
        }

        runCatching {
            error::class.java.declaredFields.forEach { field ->
                field.isAccessible = true
                val value = field.get(error)
                if (value != null && !field.isSynthetic) parts += "${field.name}=$value"
            }
        }
        return parts.joinToString(" | ")
    }

    /**
     * Maps a failure onto the codes Dart branches on.
     *
     * Reads the unpacked text from [describe], not the object's identity:
     * matching on the latter put every failure in the same bucket.
     */
    private fun mapErrorCode(detail: String): String {
        val text = detail.lowercase()
        return when {
            "landscape" in text -> TrydosWalletPlugin.ERROR_LANDSCAPE
            "framerate" in text || "frame rate" in text ->
                TrydosWalletPlugin.ERROR_FRAMERATE
            "session is in progress" in text || "sessionnotfound" in text ->
                TrydosWalletPlugin.ERROR_SESSION_SPENT
            "permission" in text || "camera" in text ->
                TrydosWalletPlugin.ERROR_CAMERA
            else -> TrydosWalletPlugin.ERROR_SETUP
        }
    }

    /** Whether this instance counted itself alive; see [isRunning]. */
    private var markedAlive = false

    override fun onDestroy() {
        stall.removeCallbacksAndMessages(null)
        if (markedAlive) {
            markedAlive = false
            markGone()
        }
        super.onDestroy()
    }

    private fun finishWithError(code: String, message: String) {
        Log.w(TAG, "finishing with $code: $message")
        TrydosWalletPlugin.presenter?.reportChallengeResult(code, message)
        setResult(
            Activity.RESULT_CANCELED,
            Intent().apply {
                putExtra(EXTRA_ERROR_CODE, code)
                putExtra(EXTRA_ERROR_MESSAGE, message)
            }
        )
        finish()
    }

    companion object {
        private const val TAG = "TrydosLiveness"

        /**
         * How long a challenge may run without reporting anything at all.
         *
         * Generous on purpose — a real challenge takes a few seconds, but a
         * slow network plus the light sequence can stretch it. This is not a
         * deadline for the user; it is the point past which silence is a bug.
         */
        private const val STALL_TIMEOUT_MS = 45_000L

        /**
         * True while a challenge screen is alive.
         *
         * The plugin reads it to tell "a challenge is genuinely running" from
         * "a previous run's result never came back" — the second must not
         * refuse every future attempt.
         *
         * Counted rather than boolean so that an outgoing screen's onDestroy
         * cannot clear the flag an incoming one just set.
         */
        internal val isRunning: Boolean get() = liveScreens > 0

        @Volatile
        private var liveScreens = 0

        private fun markAlive() { liveScreens++ }

        private fun markGone() { if (liveScreens > 0) liveScreens-- }

        const val EXTRA_SESSION_ID = "sessionId"
        const val EXTRA_REGION = "region"
        const val EXTRA_DISABLE_START_VIEW = "disableStartView"
        const val EXTRA_ERROR_CODE = "errorCode"
        const val EXTRA_ERROR_MESSAGE = "errorMessage"

        /**
         * Set by the plugin before `startActivityForResult`.
         *
         * Static because [attachBaseContext] runs before the Intent exists,
         * and the locale has to be in place by then or the resources are
         * already resolved in the wrong language.
         */
        @Volatile
        internal var pendingLanguageTag: String = ""

        /**
         * Host palette, ARGB keyed by Material role.
         *
         * Typed loosely on purpose: the channel delivers each value as an Int
         * or a Long depending on its magnitude, and the generic type of a Map
         * is erased, so a `Map<String, Int>` declaration would not fail at the
         * cast — it would fail later, inside composition, as a crash.
         */
        @Volatile
        internal var pendingPalette: Map<String, Any?> = emptyMap()
    }
}
