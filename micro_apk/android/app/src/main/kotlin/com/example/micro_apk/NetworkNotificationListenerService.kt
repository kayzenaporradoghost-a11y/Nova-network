package com.example.micro_apk

import android.app.Notification
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.os.Build

/**
 * Acesso às notificações somente depois que o usuário habilita o acesso especial
 * do NETWORK nas configurações do Android.
 */
class NetworkNotificationListenerService : NotificationListenerService() {
    override fun onListenerConnected() {
        super.onListenerConnected()
        active = this
    }

    override fun onListenerDisconnected() {
        if (active === this) active = null
        super.onListenerDisconnected()
    }

    override fun onDestroy() {
        if (active === this) active = null
        super.onDestroy()
    }

    companion object {
        @Volatile private var active: NetworkNotificationListenerService? = null

        fun isConnected(): Boolean = active != null

        fun snapshot(limit: Int = 50): Map<String, Any?> {
            val service = active ?: return mapOf(
                "success" to false,
                "accessGranted" to false,
                "connected" to false,
                "notifications" to emptyList<Map<String, Any?>>(),
                "message" to "Ative o acesso às notificações do NETWORK nas configurações do Android."
            )
            return try {
                val items = service.activeNotifications
                    ?.sortedBy { it.postTime }
                    ?.takeLast(limit.coerceIn(1, 100))
                    ?.map { item -> service.toSafeMap(item) }
                    ?: emptyList()
                mapOf(
                    "success" to true,
                    "accessGranted" to true,
                    "connected" to true,
                    "count" to items.size,
                    "notifications" to items
                )
            } catch (error: Exception) {
                mapOf(
                    "success" to false,
                    "accessGranted" to true,
                    "connected" to true,
                    "error" to (error.message ?: "Falha ao consultar notificações.")
                )
            }
        }

        private fun NetworkNotificationListenerService.toSafeMap(item: StatusBarNotification): Map<String, Any?> {
            val extras = item.notification.extras
            val title = extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString()
            val text = extras?.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()
                ?.takeIf { it.isNotBlank() }
                ?: extras?.getCharSequence(Notification.EXTRA_TEXT)?.toString()
            return mapOf(
                "package" to item.packageName,
                "title" to title?.take(500),
                "text" to text?.take(2000),
                "postTime" to item.postTime,
                "key" to item.key,
                "ongoing" to item.isOngoing,
                "clearable" to item.isClearable
            )
        }
    }
}
