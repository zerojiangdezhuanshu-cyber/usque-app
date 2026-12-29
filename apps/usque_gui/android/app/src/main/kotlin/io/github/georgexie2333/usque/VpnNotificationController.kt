package io.github.georgexie2333.usque

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import java.util.Locale

/**
 * Owns the foreground VPN notification channel and builder. English phase copy
 * stays on [ServiceSnapshotState.notificationText] for JVM unit tests; this
 * controller resolves the same phases through Android string resources.
 */
internal class VpnNotificationController(
    private val context: Context,
) {
    companion object {
        const val CHANNEL_ID = "usque_vpn"
        const val NOTIFICATION_ID = 1048
    }

    // Last status actually posted. Phase churn (postPhase, network
    // change, locale refresh) re-posted the identical notification,
    // which re-renders in SystemUI and can re-alert; identical copy
    // is now a no-op. Cleared by [invalidate] whenever the service
    // removes the foreground notification, so a later identical
    // status is posted again.
    private var lastPostedStatus: String? = null

    // Immutable and identical for the life of the service; resolving
    // the launch intent through PackageManager on every build was
    // binder IPC on the main thread for no new information.
    private val contentIntent: PendingIntent by lazy {
        PendingIntent.getActivity(
            context,
            0,
            context.packageManager.getLaunchIntentForPackage(context.packageName),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }
    private val disconnectIntent: PendingIntent by lazy {
        PendingIntent.getService(
            context,
            1,
            Intent(context, UsqueVpnService::class.java)
                .setAction(UsqueVpnService.ACTION_DISCONNECT),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    fun createChannel() {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                AndroidLocaleController.getString(context, R.string.vpn_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = AndroidLocaleController.getString(context, R.string.vpn_channel_description)
                setShowBadge(false)
            },
        )
    }

    fun copyFor(snapshot: ServiceSnapshotState): String =
        snapshot.unavailableIpVersion()?.let {
            AndroidLocaleController.getString(context, R.string.vpn_notif_ip_unavailable, it)
        } ?: copyFor(snapshot.phase, snapshot.transport)

    fun copyFor(
        phase: String,
        transport: String? = null,
    ): String =
        when (phase) {
            "preparing" -> {
                AndroidLocaleController.getString(context, R.string.vpn_notif_preparing)
            }

            "connectingH3" -> {
                AndroidLocaleController.getString(context, R.string.vpn_notif_connecting_h3)
            }

            "connectingH2" -> {
                AndroidLocaleController.getString(context, R.string.vpn_notif_connecting_h2)
            }

            "connected" -> {
                transport?.let {
                    AndroidLocaleController.getString(
                        context,
                        R.string.vpn_notif_connected_via,
                        it.uppercase(Locale.US),
                    )
                } ?: AndroidLocaleController.getString(context, R.string.vpn_notif_connected)
            }

            "degraded" -> {
                AndroidLocaleController.getString(context, R.string.vpn_notif_degraded)
            }

            "reconnecting" -> {
                AndroidLocaleController.getString(context, R.string.vpn_notif_reconnecting)
            }

            "error" -> {
                AndroidLocaleController.getString(context, R.string.vpn_notif_error)
            }

            "disconnecting" -> {
                AndroidLocaleController.getString(context, R.string.vpn_notif_disconnecting)
            }

            else -> {
                AndroidLocaleController.getString(context, R.string.vpn_notif_idle)
            }
        }

    fun build(status: String): Notification {
        // startForeground posts this copy; remember it so a following
        // update() with the same status does not re-post it.
        lastPostedStatus = status
        val builder =
            Notification
                .Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_usque)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            // VPN state must be visible immediately, not after Android
            // 12+'s deferred foreground-service notification window.
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        return builder
            // The app's name everywhere else (launcher, tile) is ゼロ.
            .setContentTitle("ゼロ")
            .setContentText(status)
            .setContentIntent(contentIntent)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setOngoing(true)
            // A status readout, not an alert: never re-alert, show no
            // timestamp, and keep it off paired/wearable devices.
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setLocalOnly(true)
            .addAction(
                Notification.Action
                    .Builder(
                        null,
                        AndroidLocaleController.getString(context, R.string.vpn_notif_disconnect),
                        disconnectIntent,
                    ).build(),
            ).build()
    }

    fun update(status: String) {
        if (status == lastPostedStatus) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        manager.notify(NOTIFICATION_ID, build(status))
    }

    /** The foreground notification was removed; forget the posted copy. */
    fun invalidate() {
        lastPostedStatus = null
    }
}
