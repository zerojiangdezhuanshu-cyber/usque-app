package io.github.georgexie2333.usque

/**
 * Stage-tagged TUN establishment failures (v2.6).
 *
 * The 2026-12-31 diagnostics showed VPN mode failing in ~120-230ms with
 * the generic ANDROID_RUNTIME_FAILED and no TUN, while SOCKS5 connected:
 * the failure is inside Builder configuration / establish(), before the
 * Rust engine starts, but the old code collapsed every stage into one
 * code so the log could not name the stage. Each stage now maps to its
 * own stable code, and a route/exclusion conflict (for example the
 * split-DNS fd00::1/128 exact route inside an excluded fc00::/7 LAN
 * range on Android 13+) retries once without excluded routes — that
 * keeps the split-DNS listener reachable and only widens capture,
 * never weakens it. No user data is touched by the retry.
 */
internal enum class TunStage(val code: String) {
    BUILDER("ANDROID_TUN_BUILDER_FAILED"),
    ADDRESS("ANDROID_TUN_ADDRESS_FAILED"),
    DNS("ANDROID_TUN_DNS_FAILED"),
    ROUTES("ANDROID_TUN_ROUTES_FAILED"),
    PER_APP("ANDROID_TUN_PER_APP_FAILED"),
    ESTABLISH("ANDROID_TUN_ESTABLISH_FAILED"),
}

internal class TunEstablishException(
    val stage: TunStage,
    cause: Throwable,
) : Exception("${stage.code}: ${cause.javaClass.simpleName}", cause) {
    val code: String get() = stage.code
}

internal object TunEstablishPolicy {
    /** Only route/exclusion conflicts get the no-exclusions retry. */
    fun shouldRetryWithoutExclusions(
        stage: TunStage,
        alreadyRetried: Boolean,
        hasExclusions: Boolean,
    ): Boolean = stage == TunStage.ROUTES && !alreadyRetried && hasExclusions

    /** establish() returning null is its own refusal, not a config error. */
    const val ESTABLISH_REFUSED_CODE = "ANDROID_TUN_ESTABLISH_REFUSED"
}
