package com.example.micro_apk

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.IBinder

/** Keeps the active NETWORK task alive; no bundled local LLM/runtime is installed or launched. */
class MicroRuntimeService : Service() {
    companion object {
        const val ACTION_AGENT_START = "micro.runtime.AGENT_START"
        const val ACTION_AGENT_STOP = "micro.runtime.AGENT_STOP"
        private const val CHANNEL_ID = "network_agent_keepalive"
        private const val NOTIFICATION_ID = 4102
    }

    override fun onCreate() {
        super.onCreate()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Tarefa do NETWORK",
                NotificationManager.IMPORTANCE_LOW
            )
            getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val state = getSharedPreferences("network_runtime", MODE_PRIVATE)
        when (intent?.action) {
            ACTION_AGENT_START -> {
                state.edit().putBoolean("agent_keep_alive", true).apply()
                startForeground(NOTIFICATION_ID, notification("NETWORK está executando sua tarefa"))
                return START_STICKY
            }
            ACTION_AGENT_STOP -> {
                state.edit().putBoolean("agent_keep_alive", false).apply()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            null -> {
                if (state.getBoolean("agent_keep_alive", false)) {
                    startForeground(NOTIFICATION_ID, notification("NETWORK mantém a tarefa em execução"))
                    return START_STICKY
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun notification(message: String): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder.setContentTitle("NETWORK")
            .setContentText(message)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setOngoing(true)
            .build()
    }

    override fun onDestroy() {
        getSharedPreferences("network_runtime", MODE_PRIVATE)
            .edit().putBoolean("agent_keep_alive", false).apply()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
