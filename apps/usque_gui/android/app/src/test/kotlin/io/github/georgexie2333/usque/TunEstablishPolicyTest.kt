package io.github.georgexie2333.usque

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TunEstablishPolicyTest {
    @Test
    fun stageCodesAreDistinctAndStable() {
        val codes = TunStage.entries.map { it.code }
        assertEquals(codes.size, codes.toSet().size)
        assertTrue(codes.all { it.startsWith("ANDROID_TUN_") })
    }

    @Test
    fun onlyRouteConflictsRetryWithoutExclusionsOnce() {
        assertTrue(
            TunEstablishPolicy.shouldRetryWithoutExclusions(
                TunStage.ROUTES,
                alreadyRetried = false,
                hasExclusions = true,
            ),
        )
        assertFalse(
            TunEstablishPolicy.shouldRetryWithoutExclusions(
                TunStage.ROUTES,
                alreadyRetried = true,
                hasExclusions = true,
            ),
        )
        assertFalse(
            TunEstablishPolicy.shouldRetryWithoutExclusions(
                TunStage.ROUTES,
                alreadyRetried = false,
                hasExclusions = false,
            ),
        )
        for (stage in TunStage.entries - TunStage.ROUTES) {
            assertFalse(
                TunEstablishPolicy.shouldRetryWithoutExclusions(
                    stage,
                    alreadyRetried = false,
                    hasExclusions = true,
                ),
            )
        }
    }

    @Test
    fun exceptionCarriesStageCodeAndCauseClassOnly() {
        val error =
            TunEstablishException(
                TunStage.ROUTES,
                IllegalArgumentException("secret-ish detail"),
            )
        assertEquals("ANDROID_TUN_ROUTES_FAILED", error.code)
        assertEquals(
            "ANDROID_TUN_ROUTES_FAILED: IllegalArgumentException",
            error.message,
        )
    }
}
