package com.example.micro_apk

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.app.ActivityManager
import java.util.Locale

/**
 * Read-only Android device facts. Does not inspect private app data or bypass
 * Android permission boundaries. Compatible with API 29 (Android 10).
 */
internal object NetworkNativeCapabilities {
    fun snapshot(context: Context): Map<String, Any?> {
        val battery = context.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        val level = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP)
            battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY) else -1
        val power = context.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
        val storage = StatFs(Environment.getDataDirectory().absolutePath)
        val total = storage.totalBytes
        val free = storage.availableBytes
        val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val network = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) connectivity.activeNetwork else null
        val caps = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && network != null)
            connectivity.getNetworkCapabilities(network) else null
        val transport = when {
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true -> "wifi"
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true -> "cellular"
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true -> "ethernet"
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH) == true -> "bluetooth"
            else -> "offline_or_unknown"
        }
        val activity = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val memory = ActivityManager.MemoryInfo().also { activity.getMemoryInfo(it) }
        return mapOf(
            "android" to mapOf("version" to Build.VERSION.RELEASE, "api" to Build.VERSION.SDK_INT,
                "manufacturer" to Build.MANUFACTURER, "model" to Build.MODEL, "abi" to Build.SUPPORTED_ABIS.firstOrNull()),
            "battery" to mapOf("levelPercent" to level, "charging" to (battery.isCharging),
                "powerSaveMode" to power.isPowerSaveMode),
            "network" to mapOf("transport" to transport, "validatedInternet" to
                (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true),
                "metered" to connectivity.isActiveNetworkMetered),
            "storage" to mapOf("totalBytes" to total, "availableBytes" to free,
                "usedBytes" to (total - free).coerceAtLeast(0)),
            "memory" to mapOf("totalBytes" to memory.totalMem, "availableBytes" to memory.availMem,
                "lowMemory" to memory.lowMemory),
            "runtime" to mapOf("locale" to Locale.getDefault().toLanguageTag(),
                "externalStorageState" to Environment.getExternalStorageState())
        )
    }

    fun launchCommunication(context: Context, action: String, value: String?): Map<String, Any?> {
        val input = value?.trim().orEmpty()
        val intent = when (action) {
            "phone_dial" -> {
                if (input.isBlank() || input.length > 80) return mapOf("success" to false, "error" to "Número ausente ou inválido.")
                Intent(Intent.ACTION_DIAL, android.net.Uri.fromParts("tel", input, null))
            }
            "phone_sms_compose" -> {
                if (input.length > 1000) return mapOf("success" to false, "error" to "Texto acima do limite.")
                Intent(Intent.ACTION_SENDTO, android.net.Uri.fromParts("smsto", "", null)).putExtra("sms_body", input)
            }
            "phone_pick_contact" -> Intent(Intent.ACTION_PICK, android.provider.ContactsContract.Contacts.CONTENT_URI)
            "phone_email_compose" -> {
                if (input.length > 4000) return mapOf("success" to false, "error" to "Texto acima do limite.")
                Intent(Intent.ACTION_SENDTO, android.net.Uri.parse("mailto:")).putExtra(Intent.EXTRA_TEXT, input)
            }
            else -> return mapOf("success" to false, "error" to "Ação de comunicação não reconhecida.")
        }.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            if (intent.resolveActivity(context.packageManager) == null)
                mapOf("success" to false, "error" to "Nenhum aplicativo compatível está disponível.")
            else {
                context.startActivity(intent)
                mapOf("success" to true, "dispatched" to true,
                    "requiresUserConfirmation" to true, "action" to action)
            }
        } catch (error: Exception) {
            mapOf("success" to false, "error" to (error.message ?: "Não foi possível abrir o aplicativo de comunicação."))
        }
    }
}
