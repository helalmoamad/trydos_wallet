package com.trydos.trydos_wallet

import android.app.Activity
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.util.concurrent.atomic.AtomicBoolean
import androidx.annotation.NonNull
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * Native half of the AWS Face Liveness step.
 *
 * Dart drives the whole flow — it opens the KYC session, creates the AWS
 * session and reads the verdict. This side does one thing: present the Amplify
 * UI challenge full screen and say whether it ran.
 *
 * It deliberately knows nothing about the user's token or the Worker's URL:
 * when the SDK needs credentials, the request goes back over the channel and
 * Dart fetches them. Nothing secret is stored here.
 */
class TrydosWalletPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    PluginRegistry.ActivityResultListener {

    private lateinit var channel: MethodChannel
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null

    /** Pending `present` call, answered from [onActivityResult]. */
    private var pendingResult: MethodChannel.Result? = null

    private val main = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(@NonNull binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
        // Logged because a second line here means a second engine, which is
        // the whole reason [presenter] exists rather than a plugin-wide static.
        Log.i(TAG, "attached to an engine")
    }

    override fun onDetachedFromEngine(@NonNull binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        if (presenter === this) presenter = null
        // An engine torn down mid-challenge must not leave Dart waiting.
        finishPending(ERROR_CANCELLED, "Engine detached during the liveness challenge.")
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivityForConfigChanges() {
        // A configuration change is followed by a re-attach, which restores
        // the listener — so a running challenge is left to finish.
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onDetachedFromActivity() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
        // Not a configuration change — that path re-attaches and keeps the
        // listener. Here the host activity is going for good, so no result can
        // ever be delivered and Dart would wait forever.
        finishPending(ERROR_CANCELLED, "The host screen closed during the liveness challenge.")
    }

    override fun onMethodCall(@NonNull call: MethodCall, @NonNull result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> result.success(true)
            "present" -> present(call, result)
            else -> result.notImplemented()
        }
    }

    private fun present(call: MethodCall, result: MethodChannel.Result) {
        val host = activity
        if (host == null) {
            result.error(ERROR_SETUP, "No activity to present the challenge on.", null)
            return
        }
        if (pendingResult != null) {
            if (FaceLivenessActivity.isRunning) {
                result.error(ERROR_SETUP, "A liveness challenge is already running.", null)
                return
            }
            // The screen is gone but its result never arrived — seen on a real
            // device after the host app was re-created while the challenge was
            // up, which cost us the activity-result listener. Left as it was,
            // this refused every later attempt for the life of the process and
            // the user could not retry at all. Settle the orphan and carry on.
            Log.w(TAG, "clearing a stale pending result; its screen is already gone")
            finishPending(
                ERROR_CANCELLED,
                "The previous liveness screen closed without reporting."
            )
        }

        val sessionId = call.argument<String>("sessionId")
        val region = call.argument<String>("region")
        if (sessionId.isNullOrEmpty() || region.isNullOrEmpty()) {
            result.error(ERROR_SETUP, "sessionId and region are required.", null)
            return
        }

        // Both are read in attachBaseContext, which runs before the Intent is
        // readable, so they travel as statics rather than extras.
        FaceLivenessActivity.pendingLanguageTag =
            call.argument<String>("languageTag").orEmpty()
        // Not Map<String, Int>: an opaque ARGB value exceeds Int.MAX_VALUE
        // and arrives as a Long. See FaceLivenessActivity.pendingPalette.
        FaceLivenessActivity.pendingPalette =
            call.argument<Map<String, Any?>>("palette").orEmpty()

        pendingResult = result
        // The challenge is served by *this* plugin — the one whose Dart side
        // asked for it — for as long as it is on screen.
        presenter = this
        Log.i(TAG, "presenting the challenge, region=$region")
        val intent = Intent(host, FaceLivenessActivity::class.java).apply {
            putExtra(FaceLivenessActivity.EXTRA_SESSION_ID, sessionId)
            putExtra(FaceLivenessActivity.EXTRA_REGION, region)
            putExtra(
                FaceLivenessActivity.EXTRA_DISABLE_START_VIEW,
                call.argument<Boolean>("disableStartView") ?: false,
            )
        }
        host.startActivityForResult(intent, REQUEST_CODE)
    }

    /**
     * Delivers the outcome straight from the hosted activity.
     *
     * The Intent round-trip cannot be relied on. A host that overrides
     * `onActivityResult` and returns early — or that happens to reserve the
     * same request code for a screen of its own — swallows the result without
     * ever calling `super`, and Dart then waits on a challenge that finished
     * long ago. Seen on a real device: the host reserved `0x11FE`, which was
     * also ours, so a passed challenge never came back and the screen sat
     * blank.
     *
     * [onActivityResult] stays as the fallback for what this cannot cover —
     * the activity destroyed without running its own code.
     */
    internal fun reportChallengeResult(errorCode: String?, errorMessage: String?) {
        main.post {
            val pending = pendingResult ?: return@post
            pendingResult = null
            if (presenter === this) presenter = null

            if (errorCode == null) {
                Log.i(TAG, "challenge reported completion")
                pending.success(null)
            } else {
                Log.w(TAG, "challenge reported $errorCode: $errorMessage")
                pending.error(errorCode, errorMessage, null)
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE) return false

        val pending = pendingResult ?: return true
        pendingResult = null
        if (presenter === this) presenter = null

        when (resultCode) {
            // The challenge ran. Whether the person passed is AWS's verdict,
            // read by Dart from the result endpoint — not decided here.
            Activity.RESULT_OK -> {
                Log.i(TAG, "challenge screen reported completion")
                pending.success(null)
            }
            else -> {
                val code = data?.getStringExtra(FaceLivenessActivity.EXTRA_ERROR_CODE)
                    ?: ERROR_CANCELLED
                val message = data?.getStringExtra(FaceLivenessActivity.EXTRA_ERROR_MESSAGE)
                Log.w(TAG, "challenge screen reported $code: $message")
                pending.error(code, message, null)
            }
        }
        return true
    }

    private fun finishPending(code: String, message: String) {
        val pending = pendingResult ?: return
        pendingResult = null
        if (presenter === this) presenter = null
        pending.error(code, message, null)
    }

    /**
     * Asks Dart for fresh STS credentials.
     *
     * Called by the activity's credentials provider, which the SDK may invoke
     * more than once — the ~900 s window can close mid-challenge. [onResult]
     * runs on the main thread.
     */
    internal fun fetchCredentials(onResult: (Map<*, *>?, String?) -> Unit) {
        // Answered exactly once, by whichever comes first: Dart, or the
        // timeout. A channel whose engine has gone away swallows the call
        // without ever replying, and the SDK then waits on it forever — which
        // on a device looks like a live camera that does nothing at all.
        val answered = AtomicBoolean(false)
        fun answer(map: Map<*, *>?, failure: String?) {
            if (!answered.compareAndSet(false, true)) return
            if (failure != null) Log.w(TAG, "credentials call failed: $failure")
            onResult(map, failure)
        }

        main.postDelayed({
            answer(null, "Timed out waiting for liveness credentials.")
        }, CREDENTIALS_TIMEOUT_MS)

        main.post {
            Log.i(TAG, "asking Dart for credentials")
            channel.invokeMethod(
                "getCredentials",
                null,
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        answer(result as? Map<*, *>, null)
                    }

                    override fun error(code: String, message: String?, details: Any?) {
                        answer(null, message ?: code)
                    }

                    override fun notImplemented() {
                        answer(null, "Credentials provider is not implemented.")
                    }
                }
            )
        }
    }

    companion object {
        private const val TAG = "TrydosLiveness"
        private const val CHANNEL = "trydos_wallet/face_liveness"
        /**
         * Deliberately not `0x11FE`: the host app reserved that value for a
         * liveness screen of its own and returned early on it, so our results
         * were swallowed. The outcome no longer depends on this code reaching
         * us — see [reportChallengeResult] — but a collision would still cost
         * us the fallback.
         */
        private const val REQUEST_CODE = 0x5AFE

        /**
         * How long the SDK may wait on one credentials call.
         *
         * The fetch is two HTTPS round trips through Dart (and a session
         * renewal if the first is rejected), so this is loose; it exists to
         * turn a silent hang into an error the screen can show.
         */
        private const val CREDENTIALS_TIMEOUT_MS = 20_000L

        const val ERROR_SETUP = "SETUP_FAILED"
        const val ERROR_CANCELLED = "CANCELLED"
        const val ERROR_CAMERA = "CAMERA_PERMISSION"
        const val ERROR_LANDSCAPE = "LANDSCAPE"
        const val ERROR_FRAMERATE = "CAMERA_TOO_SLOW"

        /** The AWS session was already used — Dart must create a new one. */
        const val ERROR_SESSION_SPENT = "SESSION_SPENT"

        /**
         * The plugin that presented the challenge currently on screen.
         *
         * Deliberately *not* "the last plugin attached to an engine". A host
         * that registers a Firebase background message handler runs a second
         * Flutter engine, and `GeneratedPluginRegistrant` attaches every
         * plugin to that one as well. A static written on attach therefore
         * ends up pointing at an isolate that never ran the wallet UI and has
         * no credentials handler registered: the request lands in that
         * isolate's channel buffer and is never answered — on a device, the
         * challenge opens, the camera runs, and nothing else ever happens.
         *
         * Writing it at `present` instead binds the run to the engine whose
         * Dart side actually asked for it, which is the only one that can
         * serve it.
         *
         * Volatile rather than synchronised: written at present and when the
         * result is delivered, read from the activity, all on the main thread.
         */
        @Volatile
        internal var presenter: TrydosWalletPlugin? = null
    }
}
