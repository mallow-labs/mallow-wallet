package com.mallow.wallet.android

import com.google.android.play.core.integrity.model.StandardIntegrityErrorCode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AttestationChannelTest {
    @Test
    fun `errors that no retry can fix map to unsupported`() {
        listOf(
            StandardIntegrityErrorCode.API_NOT_AVAILABLE,
            StandardIntegrityErrorCode.PLAY_STORE_NOT_FOUND,
            StandardIntegrityErrorCode.PLAY_SERVICES_NOT_FOUND,
            StandardIntegrityErrorCode.PLAY_STORE_VERSION_OUTDATED,
            StandardIntegrityErrorCode.PLAY_SERVICES_VERSION_OUTDATED,
            StandardIntegrityErrorCode.CANNOT_BIND_TO_SERVICE,
            StandardIntegrityErrorCode.APP_NOT_INSTALLED,
            StandardIntegrityErrorCode.APP_UID_MISMATCH,
            StandardIntegrityErrorCode.CLOUD_PROJECT_NUMBER_IS_INVALID,
        ).forEach { code ->
            assertEquals(integrityErrorName(code), "unsupported", attestationErrorCode(code))
        }
    }

    @Test
    fun `transient errors map to unavailable`() {
        listOf(
            StandardIntegrityErrorCode.NETWORK_ERROR,
            StandardIntegrityErrorCode.TOO_MANY_REQUESTS,
            StandardIntegrityErrorCode.GOOGLE_SERVER_UNAVAILABLE,
            StandardIntegrityErrorCode.CLIENT_TRANSIENT_ERROR,
            StandardIntegrityErrorCode.INTERNAL_ERROR,
        ).forEach { code ->
            assertEquals(integrityErrorName(code), "unavailable", attestationErrorCode(code))
        }
    }

    @Test
    fun `every other error code maps to failed`() {
        listOf(
            StandardIntegrityErrorCode.REQUEST_HASH_TOO_LONG,
            StandardIntegrityErrorCode.INTEGRITY_TOKEN_PROVIDER_INVALID,
            StandardIntegrityErrorCode.NO_ERROR,
            -999,
        ).forEach { code ->
            assertEquals(integrityErrorName(code), "failed", attestationErrorCode(code))
        }
    }

    @Test
    fun `error names are the library's constant names`() {
        assertEquals("NETWORK_ERROR", integrityErrorName(StandardIntegrityErrorCode.NETWORK_ERROR))
        assertEquals(
            "INTEGRITY_TOKEN_PROVIDER_INVALID",
            integrityErrorName(StandardIntegrityErrorCode.INTEGRITY_TOKEN_PROVIDER_INVALID),
        )
        assertEquals("error -999", integrityErrorName(-999))
    }

    @Test
    fun `a decimal project number parses`() {
        assertEquals(123456789012L, parseCloudProjectNumber("123456789012"))
        assertEquals(42L, parseCloudProjectNumber(" 42 "))
    }

    @Test
    fun `anything but a positive decimal project number is rejected`() {
        listOf(null, "", "  ", "-1", "0", "+12", "12a", "1e9", "0x1F", "99999999999999999999").forEach { value ->
            assertNull("$value", parseCloudProjectNumber(value))
        }
    }
}
