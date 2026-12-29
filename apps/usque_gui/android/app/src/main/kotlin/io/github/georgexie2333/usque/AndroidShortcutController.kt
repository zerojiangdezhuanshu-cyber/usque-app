package io.github.georgexie2333.usque

import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon

internal object AndroidShortcutController {
    // Labels last pushed to the launcher. sync() runs on every
    // configuration change (rotation, font scale, dark mode) and on
    // locale updates; re-setting identical dynamic shortcuts is
    // launcher IPC on the main thread and counts against the
    // system's shortcut rate limit, so only a label change re-pushes.
    private var lastLabels: List<String>? = null

    @Synchronized
    fun sync(context: Context) {
        val labels =
            listOf(
                AndroidLocaleController.getString(context, R.string.shortcut_connect),
                AndroidLocaleController.getString(context, R.string.shortcut_disconnect),
                AndroidLocaleController.getString(context, R.string.shortcut_profiles),
            )
        if (labels == lastLabels) return
        // ShortcutManager is absent on some TV/embedded builds; a
        // missing launcher shortcut must never crash onCreate.
        val manager = context.getSystemService(ShortcutManager::class.java) ?: return
        val icon = Icon.createWithResource(context, R.drawable.ic_stat_usque)
        val pushed =
            runCatching {
                manager.dynamicShortcuts =
                    listOf(
                        shortcut(
                            context,
                            id = "connect",
                            label = labels[0],
                            action = MainActivity.ACTION_SHORTCUT_CONNECT,
                            icon = icon,
                        ),
                        shortcut(
                            context,
                            id = "disconnect",
                            label = labels[1],
                            action = MainActivity.ACTION_SHORTCUT_DISCONNECT,
                            icon = icon,
                        ),
                        shortcut(
                            context,
                            id = "profiles",
                            label = labels[2],
                            action = MainActivity.ACTION_SHORTCUT_PROFILES,
                            icon = icon,
                        ),
                    )
            }.isSuccess
        if (pushed) lastLabels = labels
    }

    private fun shortcut(
        context: Context,
        id: String,
        label: String,
        action: String,
        icon: Icon,
    ): ShortcutInfo =
        ShortcutInfo
            .Builder(context, id)
            .setShortLabel(label)
            .setLongLabel(label)
            .setIcon(icon)
            .setIntent(
                Intent(context, MainActivity::class.java)
                    .setAction(action)
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            ).build()
}
