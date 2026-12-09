package com.mallow.wallet.android

import android.content.Context
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailabilityLight
import com.google.android.play.core.integrity.IntegrityManagerFactory
import com.google.android.play.core.integrity.StandardIntegrityException
import com.google.android.play.core.integrity.StandardIntegrityManager
import com.google.android.play.core.integrity.StandardIntegrityManager.PrepareIntegrityTokenRequest
import com.google.android.play.core.integrity.StandardIntegrityManager.StandardIntegrityTokenProvider
import com.google.android.play.core.integrity.StandardIntegrityManager.StandardIntegrityTokenRequest
import com.google.android.play.core.integrity.model.StandardIntegrityErrorCode
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result

/** Error codes the Dart side switches on. The iOS channel answers the same ones. */
internal object AttestationError {
    /** This device or build can never attest. */
    const val UNSUPPORTED = "unsupported"

    /** A transient failure worth retrying later. */
    const val UNAVAILABLE = "unavailable"

    /** Anything else. The message names the platform error, never request data. */
    const val FAILED = "failed"

    /** A required argument is missing or of the wrong type. */
    const val INVALID_ARGS = "invalid_args"
}

/**
 * The channel error code for a Play Integrity standard-request error code.
 *
 * `unsupported` is everything that will not change by trying again on this
 * device and build: no Play Store or Play services (or ones too old to be
 * reached), an app the Play Store does not know, or a project number Google
 * rejects. The caller stops asking. `unavailable` is everything a later retry
 * can fix. The rest, including a request hash over the length limit, is a
 * plain failure.
 */
internal fun attestationErrorCode(integrityErrorCode: Int): String = when (integrityErrorCode) {
    StandardIntegrityErrorCode.API_NOT_AVAILABLE,
    StandardIntegrityErrorCode.PLAY_STORE_NOT_FOUND,
    StandardIntegrityErrorCode.PLAY_SERVICES_NOT_FOUND,
    StandardIntegrityErrorCode.PLAY_STORE_VERSION_OUTDATED,
    StandardIntegrityErrorCode.PLAY_SERVICES_VERSION_OUTDATED,
    StandardIntegrityErrorCode.CANNOT_BIND_TO_SERVICE,
    StandardIntegrityErrorCode.APP_NOT_INSTALLED,
    StandardIntegrityErrorCode.APP_UID_MISMATCH,
    StandardIntegrityErrorCode.CLOUD_PROJECT_NUMBER_IS_INVALID,
    -> AttestationError.UNSUPPORTED

    StandardIntegrityErrorCode.NETWORK_ERROR,
    StandardIntegrityErrorCode.TOO_MANY_REQUESTS,
    StandardIntegrityErrorCode.GOOGLE_SERVER_UNAVAILABLE,
    StandardIntegrityErrorCode.CLIENT_TRANSIENT_ERROR,
    StandardIntegrityErrorCode.INTERNAL_ERROR,
    -> AttestationError.UNAVAILABLE

    else -> AttestationError.FAILED
}

/** The library's name for an error code, for the error message. */
internal fun integrityErrorName(integrityErrorCode: Int): String = when (integrityErrorCode) {
    StandardIntegrityErrorCode.NO_ERROR -> "NO_ERROR"
    StandardIntegrityErrorCode.API_NOT_AVAILABLE -> "API_NOT_AVAILABLE"
    StandardIntegrityErrorCode.PLAY_STORE_NOT_FOUND -> "PLAY_STORE_NOT_FOUND"
    StandardIntegrityErrorCode.NETWORK_ERROR -> "NETWORK_ERROR"
    StandardIntegrityErrorCode.APP_NOT_INSTALLED -> "APP_NOT_INSTALLED"
    StandardIntegrityErrorCode.PLAY_SERVICES_NOT_FOUND -> "PLAY_SERVICES_NOT_FOUND"
    StandardIntegrityErrorCode.APP_UID_MISMATCH -> "APP_UID_MISMATCH"
    StandardIntegrityErrorCode.TOO_MANY_REQUESTS -> "TOO_MANY_REQUESTS"
    StandardIntegrityErrorCode.CANNOT_BIND_TO_SERVICE -> "CANNOT_BIND_TO_SERVICE"
    StandardIntegrityErrorCode.GOOGLE_SERVER_UNAVAILABLE -> "GOOGLE_SERVER_UNAVAILABLE"
    StandardIntegrityErrorCode.PLAY_STORE_VERSION_OUTDATED -> "PLAY_STORE_VERSION_OUTDATED"
    StandardIntegrityErrorCode.PLAY_SERVICES_VERSION_OUTDATED -> "PLAY_SERVICES_VERSION_OUTDATED"
    StandardIntegrityErrorCode.CLOUD_PROJECT_NUMBER_IS_INVALID -> "CLOUD_PROJECT_NUMBER_IS_INVALID"
    StandardIntegrityErrorCode.REQUEST_HASH_TOO_LONG -> "REQUEST_HASH_TOO_LONG"
    StandardIntegrityErrorCode.CLIENT_TRANSIENT_ERROR -> "CLIENT_TRANSIENT_ERROR"
    StandardIntegrityErrorCode.INTEGRITY_TOKEN_PROVIDER_INVALID -> "INTEGRITY_TOKEN_PROVIDER_INVALID"
    StandardIntegrityErrorCode.INTERNAL_ERROR -> "INTERNAL_ERROR"
    else -> "error $integrityErrorCode"
}

/**
 * A Google Cloud project number, as the build passes it: decimal digits only.
 * Null for anything else, so a malformed build value is an `invalid_args`
 * here rather than a project Google cannot find.
 */
internal fun parseCloudProjectNumber(value: String?): Long? {
    val trimmed = value?.trim() ?: return null
    if (trimmed.isEmpty() || !trimmed.all { it in '0'..'9' }) return null
    return trimmed.toLongOrNull()?.takeIf { it > 0 }
}

/**
 * App attestation on Android, by Play Integrity standard requests.
 *
 * Some backend requests are worth abusing at scale, so the backend can ask for
 * proof that they come from an unmodified build on a real device. On Android
 * that proof is a Play Integrity token, which the backend decodes with Google
 * and checks against the request it came with (`requestHash`).
 *
 * Standard requests split the work in two. `warmUp` prepares a token provider,
 * which talks to Google and can take seconds, so the app does it ahead of time.
 * `requestToken` then asks the held provider for a token bound to one request,
 * which is fast. A provider can go stale (`INTEGRITY_TOKEN_PROVIDER_INVALID`);
 * `requestToken` then prepares a new one, once, and retries.
 *
 * Nothing here is logged: not the tokens, not the hashes, not the project
 * number. Every method call and every Play callback runs on the main thread,
 * which is what keeps the provider state below free of locks.
 */
class AttestationChannel : FlutterPlugin, MethodCallHandler {
    companion object {
        const val CHANNEL_NAME = "mallow_wallet/attestation"
    }

    /** One `prepareIntegrityToken` call, and everyone waiting on its outcome. */
    private class Preparation(val projectNumber: Long) {
        val waiters = mutableListOf<(StandardIntegrityTokenProvider?, Exception?) -> Unit>()
    }

    private lateinit var channel: MethodChannel
    private lateinit var appContext: Context

    private val manager: StandardIntegrityManager by lazy {
        IntegrityManagerFactory.createStandard(appContext)
    }

    /** The project number of the last `warmUp`, which a later re-preparation uses. */
    private var lastProjectNumber: Long? = null

    /** The prepared provider, and the project it was prepared for. */
    private var provider: StandardIntegrityTokenProvider? = null
    private var providerProjectNumber: Long? = null

    /** The preparation in flight, which concurrent callers join instead of starting their own. */
    private var inFlight: Preparation? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL_NAME)
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "isSupported" -> result.success(playServicesPresent())
            "warmUp" -> {
                val projectNumber = parseCloudProjectNumber(call.argument<Any>("cloudProjectNumber") as? String)
                if (projectNumber == null) {
                    result.error(AttestationError.INVALID_ARGS, "Missing or malformed cloudProjectNumber", null)
                    return
                }
                warmUp(projectNumber, result)
            }
            "requestToken" -> {
                val requestHash = call.argument<Any>("requestHash") as? String
                if (requestHash.isNullOrEmpty()) {
                    result.error(AttestationError.INVALID_ARGS, "Missing requestHash", null)
                    return
                }
                requestToken(requestHash, result)
            }
            else -> result.notImplemented()
        }
    }

    /**
     * False only when Google Play services is plainly not on the device. Any
     * other answer, an outdated or disabled copy included, is left for
     * `warmUp` to settle with a real error code.
     */
    private fun playServicesPresent(): Boolean = try {
        when (GoogleApiAvailabilityLight.getInstance().isGooglePlayServicesAvailable(appContext)) {
            ConnectionResult.SERVICE_MISSING, ConnectionResult.SERVICE_INVALID -> false
            else -> true
        }
    } catch (e: Exception) {
        true
    }

    private fun warmUp(projectNumber: Long, result: Result) {
        lastProjectNumber = projectNumber
        if (provider != null && providerProjectNumber == projectNumber) {
            result.success(null)
            return
        }
        prepare(projectNumber) { prepared, error ->
            if (prepared != null) result.success(null) else fail(result, error)
        }
    }

    private fun requestToken(requestHash: String, result: Result) {
        val projectNumber = lastProjectNumber
        if (projectNumber == null) {
            result.error(AttestationError.FAILED, "warmUp was never called", null)
            return
        }
        val held = provider
        if (held != null && providerProjectNumber == projectNumber) {
            request(held, requestHash, result, retryOnInvalidProvider = true)
            return
        }
        prepare(projectNumber) { prepared, error ->
            if (prepared != null) {
                request(prepared, requestHash, result, retryOnInvalidProvider = false)
            } else {
                fail(result, error)
            }
        }
    }

    private fun request(
        tokenProvider: StandardIntegrityTokenProvider,
        requestHash: String,
        result: Result,
        retryOnInvalidProvider: Boolean,
    ) {
        val request = StandardIntegrityTokenRequest.builder().setRequestHash(requestHash).build()
        try {
            tokenProvider.request(request)
                .addOnSuccessListener { response -> result.success(response.token()) }
                .addOnFailureListener { error ->
                    val staleProvider = error is StandardIntegrityException &&
                        error.errorCode == StandardIntegrityErrorCode.INTEGRITY_TOKEN_PROVIDER_INVALID
                    val projectNumber = lastProjectNumber
                    if (!staleProvider || !retryOnInvalidProvider || projectNumber == null) {
                        fail(result, error)
                        return@addOnFailureListener
                    }
                    if (provider === tokenProvider) {
                        provider = null
                        providerProjectNumber = null
                    }
                    prepare(projectNumber) { prepared, prepareError ->
                        if (prepared != null) {
                            request(prepared, requestHash, result, retryOnInvalidProvider = false)
                        } else {
                            fail(result, prepareError)
                        }
                    }
                }
        } catch (e: Exception) {
            fail(result, e)
        }
    }

    /**
     * Prepare a provider for [projectNumber], joining a preparation already in
     * flight for the same project. A preparation for a different project
     * replaces the one in flight; the older one still answers its own callers
     * but no longer becomes the held provider.
     */
    private fun prepare(
        projectNumber: Long,
        then: (StandardIntegrityTokenProvider?, Exception?) -> Unit,
    ) {
        inFlight?.let { pending ->
            if (pending.projectNumber == projectNumber) {
                pending.waiters.add(then)
                return
            }
        }
        val preparation = Preparation(projectNumber).also { it.waiters.add(then) }
        inFlight = preparation

        fun finish(prepared: StandardIntegrityTokenProvider?, error: Exception?) {
            if (inFlight === preparation) {
                inFlight = null
                if (prepared != null) {
                    provider = prepared
                    providerProjectNumber = projectNumber
                }
            }
            val waiters = preparation.waiters.toList()
            preparation.waiters.clear()
            waiters.forEach { it(prepared, error) }
        }

        val request = PrepareIntegrityTokenRequest.builder().setCloudProjectNumber(projectNumber).build()
        try {
            manager.prepareIntegrityToken(request)
                .addOnSuccessListener { prepared -> finish(prepared, null) }
                .addOnFailureListener { error -> finish(null, error) }
        } catch (e: Exception) {
            // Constructing the manager or starting the call can throw on a
            // device without the Play libraries' service; settle the waiters
            // rather than leave them hanging.
            finish(null, e)
        }
    }

    private fun fail(result: Result, error: Exception?) {
        if (error is StandardIntegrityException) {
            result.error(attestationErrorCode(error.errorCode), integrityErrorName(error.errorCode), null)
        } else {
            result.error(AttestationError.FAILED, error?.javaClass?.simpleName ?: "Unknown error", null)
        }
    }
}
