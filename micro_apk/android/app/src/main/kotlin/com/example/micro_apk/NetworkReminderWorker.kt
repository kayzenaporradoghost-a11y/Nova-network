package com.example.micro_apk

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.work.Worker
import androidx.work.WorkerParameters

/** Lembrete local persistente; não executa comandos arbitrários. */
class NetworkReminderWorker(appContext: Context, params: WorkerParameters) : Worker(appContext, params) {
    override fun doWork(): Result {
        val title = inputData.getString("title")?.take(100) ?: return Result.failure()
        val message = inputData.getString("message")?.take(1000) ?: return Result.failure()
        val reminderId = inputData.getString("id") ?: id.toString()
        return try {
            val manager = applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channelId = "network_reminders"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                manager.createNotificationChannel(NotificationChannel(channelId, "Lembretes do NETWORK", NotificationManager.IMPORTANCE_DEFAULT))
            }
            val notification = NotificationCompat.Builder(applicationContext, channelId)
                .setSmallIcon(applicationContext.applicationInfo.icon)
                .setContentTitle(title)
                .setContentText(message)
                .setStyle(NotificationCompat.BigTextStyle().bigText(message))
                .setAutoCancel(true).build()
            manager.notify(reminderId.hashCode(), notification)
            Result.success()
        } catch (_: SecurityException) { Result.failure() }
        catch (_: Exception) { Result.retry() }
    }
}
