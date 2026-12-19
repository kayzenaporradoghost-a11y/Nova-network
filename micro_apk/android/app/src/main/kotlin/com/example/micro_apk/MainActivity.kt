package com.example.micro_apk

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.app.AppOpsManager
import android.app.usage.UsageStatsManager
import java.text.Normalizer
import java.util.Locale
import android.content.Intent
import android.app.PendingIntent
import android.app.Activity
import android.media.projection.MediaProjectionManager
import android.os.ResultReceiver
import android.os.Bundle
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.net.Uri
import android.content.ComponentName
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.EventChannel
import java.io.File
import android.provider.OpenableColumns
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.work.*
import java.util.concurrent.TimeUnit

class MainActivity : FlutterFragmentActivity() {
    private val channel = "micro/runtime"
    @Volatile private var cachedInstalledApps: List<Map<String, Any>>? = null
    @Volatile private var installedAppsCacheAtMs = 0L
    private var voiceEventSink: EventChannel.EventSink? = null
    private var radioEventSink: EventChannel.EventSink? = null
    private var radioBridge: NetworkRadioBridge? = null
    private var pendingBluetoothResult: MethodChannel.Result? = null
    private var pendingCameraResult: MethodChannel.Result? = null
    private var pendingTermuxPermissionResult: MethodChannel.Result? = null
    private var cameraCapture: NetworkCameraCapture? = null
    private var screenCaptureResult: MethodChannel.Result? = null
    private var filePickerResult: MethodChannel.Result? = null
    private var biometricResult: MethodChannel.Result? = null
    private var voiceReceiverRegistered = false
    private var termuxReceiverRegistered = false
    private val termuxCallbacks = ConcurrentHashMap<String, MethodChannel.Result>()
    private val termuxResultReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val id = intent?.getStringExtra("request_id") ?: return
            val callback = termuxCallbacks.remove(id) ?: return
            val bundle = intent.getBundleExtra("result")
            if (bundle == null) {
                callback.success(mapOf(
                    "request_id" to id,
                    "success" to false,
                    "error" to "Termux não retornou o pacote de resultado. Verifique Termux >= 0.109, a permissão RUN_COMMAND e allow-external-apps=true."
                ))
                return
            }
            val stdout = bundle.getString("stdout") ?: ""
            val stderr = bundle.getString("stderr") ?: ""
            val exitCode = bundle.getInt("exitCode", -1)
            val internalError = bundle.getInt("err", android.app.Activity.RESULT_OK)
            val internalMessage = bundle.getString("errmsg") ?: ""
            callback.success(mapOf(
                "request_id" to id,
                "success" to (internalError == android.app.Activity.RESULT_OK && exitCode == 0),
                "stdout" to stdout,
                "stderr" to stderr,
                "exit_code" to exitCode,
                "termux_error_code" to internalError,
                "termux_error" to internalMessage,
                "stdout_truncated" to ((bundle.getString("stdout_original_length")?.toIntOrNull() ?: stdout.length) > stdout.length),
                "stderr_truncated" to ((bundle.getString("stderr_original_length")?.toIntOrNull() ?: stderr.length) > stderr.length)
            ))
        }
    }
    private val voiceCommandReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            voiceEventSink?.success(intent?.getStringExtra("event") ?: "toggle")
        }
    }

    private fun normalizedAppName(value: String): String {
        return Normalizer.normalize(value.trim(), Normalizer.Form.NFD)
            .replace(Regex("\\p{Mn}+"), "")
            .lowercase(Locale.ROOT)
            .replace(Regex("[^a-z0-9]+"), "")
    }

    private fun installedAppsInventory(): List<Map<String, Any>> {
        val now = android.os.SystemClock.elapsedRealtime()
        cachedInstalledApps?.let { cached ->
            if (now - installedAppsCacheAtMs < 30_000L) return cached
        }
        val launcherPackages = packageManager.queryIntentActivities(
            Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0
        ).map { it.activityInfo.packageName }.toSet()
        val inventory = packageManager.getInstalledPackages(0)
            .mapNotNull { pkg ->
                val appInfo = pkg.applicationInfo ?: return@mapNotNull null
                val packageId = pkg.packageName
                val label = try { appInfo.loadLabel(packageManager).toString() } catch (_: Exception) { packageId }
                mapOf(
                    "name" to label,
                    "package" to packageId,
                    "system" to ((appInfo.flags and android.content.pm.ApplicationInfo.FLAG_SYSTEM) != 0),
                    "enabled" to appInfo.enabled,
                    "launchable" to launcherPackages.contains(packageId)
                )
            }
            .sortedWith(compareBy<Map<String, Any>> { (it["name"] as String).lowercase(Locale.ROOT) }.thenBy { it["package"] as String })
        cachedInstalledApps = inventory
        installedAppsCacheAtMs = now
        return inventory
    }

    private fun resolveAppByName(appQuery: String): Map<String, Any?> {
        if (appQuery.isBlank() || appQuery.length > 200) return mapOf("success" to false, "error" to "Nome ou pacote inválido.")
        val apps = installedAppsInventory().filter { it["launchable"] == true }
        val exactPackage = apps.firstOrNull { (it["package"] as String).equals(appQuery, true) }
        val queryNormalized = normalizedAppName(appQuery)
        if (queryNormalized.isEmpty() && exactPackage == null) return mapOf("success" to false, "error" to "Nome inválido.")
        val exactLabel = apps.filter { normalizedAppName(it["name"] as String) == queryNormalized }
        val partial = if (exactLabel.isEmpty()) apps.filter {
            val label = normalizedAppName(it["name"] as String)
            label.contains(queryNormalized) || queryNormalized.contains(label)
        } else emptyList()
        val matches = when {
            exactPackage != null -> listOf(exactPackage)
            exactLabel.size == 1 -> exactLabel
            exactLabel.size > 1 -> exactLabel
            partial.size == 1 -> partial
            else -> partial
        }
        if (matches.size != 1) {
            return mapOf(
                "success" to false,
                "error" to if (matches.isEmpty()) "Nenhum aplicativo inicializável corresponde a '$appQuery'." else "Nome ambíguo; não abri nenhum aplicativo.",
                "candidates" to matches.take(12).map { mapOf("name" to it["name"], "package" to it["package"]) }
            )
        }
        val chosen = matches.single()
        val packageId = chosen["package"] as String
        if (packageManager.getLaunchIntentForPackage(packageId) == null) {
            return mapOf("success" to false, "error" to "O app foi listado, mas não tem atividade de abertura.", "name" to chosen["name"], "package" to packageId)
        }
        return mapOf("success" to true, "name" to chosen["name"], "package" to packageId)
    }


    private fun notificationListenerEnabled(): Boolean {
        val enabled = Settings.Secure.getString(contentResolver, "enabled_notification_listeners") ?: return false
        val component = ComponentName(this, NetworkNotificationListenerService::class.java).flattenToString()
        return enabled.split(':').any { it.equals(component, true) }
    }

    private fun usageAccessEnabled(): Boolean {
        return try {
            val appOps = getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
            appOps.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, android.os.Process.myUid(), packageName) == AppOpsManager.MODE_ALLOWED
        } catch (_: Exception) { false }
    }

    private fun usageStatsSnapshot(): Map<String, Any?> {
        if (!usageAccessEnabled()) return mapOf(
            "success" to false,
            "accessGranted" to false,
            "message" to "O acesso de uso está desativado. Abra as configurações e autorize o NETWORK."
        )
        return try {
            val now = System.currentTimeMillis()
            val start = now - 24L * 60L * 60L * 1000L
            val manager = getSystemService(Context.USAGE_STATS_SERVICE) as UsageStatsManager
            val usage = manager.queryUsageStats(UsageStatsManager.INTERVAL_DAILY, start, now)
                .orEmpty()
                .filter { it.totalTimeInForeground > 0L }
                .sortedByDescending { it.totalTimeInForeground }
                .take(30)
                .map { item -> mapOf(
                    "package" to item.packageName,
                    "foregroundMs" to item.totalTimeInForeground,
                    "lastTimeUsed" to item.lastTimeUsed
                ) }
            val events = manager.queryEvents(start, now)
            val event = android.app.usage.UsageEvents.Event()
            var foregroundPackage: String? = null
            var foregroundAt = 0L
            while (events.hasNextEvent()) {
                events.getNextEvent(event)
                if (event.eventType == android.app.usage.UsageEvents.Event.MOVE_TO_FOREGROUND &&
                    event.timeStamp >= foregroundAt) {
                    foregroundPackage = event.packageName
                    foregroundAt = event.timeStamp
                }
            }
            mapOf(
                "success" to true,
                "accessGranted" to true,
                "window" to "last_24_hours",
                "foregroundPackage" to foregroundPackage,
                "foregroundSince" to if (foregroundAt > 0L) foregroundAt else null,
                "apps" to usage
            )
        } catch (error: Exception) {
            mapOf("success" to false, "accessGranted" to true, "error" to (error.message ?: "Falha ao consultar uso dos aplicativos."))
        }
    }

    private fun androidSensitivitySnapshot(): Map<String, Any?> {
        val packageInfo = packageManager.getPackageInfo(packageName, PackageManager.GET_PERMISSIONS)
        val declaredPermissions = packageInfo.requestedPermissions?.toList() ?: emptyList()
        fun permissionState(permission: String, declared: Boolean): Map<String, Any?> {
            val special = when (permission) {
                Manifest.permission.SYSTEM_ALERT_WINDOW -> "overlay"
                else -> null
            }
            val applicable = when (permission) {
                Manifest.permission.READ_EXTERNAL_STORAGE -> Build.VERSION.SDK_INT <= 32
                Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO -> Build.VERSION.SDK_INT >= 33
                Manifest.permission.POST_NOTIFICATIONS -> Build.VERSION.SDK_INT >= 33
                else -> true
            }
            val granted = when (special) {
                "overlay" -> Build.VERSION.SDK_INT < 23 || Settings.canDrawOverlays(this)
                else -> if (Build.VERSION.SDK_INT >= 23) checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
                    else packageManager.checkPermission(permission, packageName) == PackageManager.PERMISSION_GRANTED
            }
            val state = when {
                !applicable -> "not_applicable_on_this_android"
                !declared -> "not_requested"
                special != null -> if (granted) "special_access_granted" else "special_access_missing"
                granted -> "granted"
                else -> "denied_or_not_granted"
            }
            return mapOf("permission" to permission, "declared" to declared, "granted" to granted,
                "specialAccess" to special, "applicable" to applicable, "state" to state)
        }
        val permissions = (declaredPermissions.map { permissionState(it, true) } + listOf(
            Manifest.permission.RECORD_AUDIO, Manifest.permission.CAMERA,
            Manifest.permission.READ_CONTACTS, Manifest.permission.READ_MEDIA_IMAGES,
            Manifest.permission.READ_MEDIA_VIDEO, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
            Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.POST_NOTIFICATIONS,
            Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION
        ).filterNot { declaredPermissions.contains(it) }.map { permissionState(it, false) })
        val enabledAccessibility = Settings.Secure.getString(contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: ""
        val accessibilityComponent = ComponentName(this, NetworkAccessibilityService::class.java).flattenToString()
        val accessibilityEnabled = enabledAccessibility.split(':').any { it.equals(accessibilityComponent, true) }
        val overlayGranted = Build.VERSION.SDK_INT < 23 || Settings.canDrawOverlays(this)
        val usageAccess = usageAccessEnabled()
        val notificationAccess = notificationListenerEnabled()
        val batteryOptimizationsIgnored = if (Build.VERSION.SDK_INT >= 23) {
            (getSystemService(Context.POWER_SERVICE) as android.os.PowerManager).isIgnoringBatteryOptimizations(packageName)
        } else true
        return mapOf(
            "androidVersion" to Build.VERSION.RELEASE, "apiLevel" to Build.VERSION.SDK_INT,
            "manufacturer" to Build.MANUFACTURER, "model" to Build.MODEL,
            "permissions" to permissions,
            "specialAccess" to mapOf("accessibility" to accessibilityEnabled, "accessibilityServiceConnected" to NetworkAccessibilityService.isConnected(), "overlay" to overlayGranted,
                "usageAccess" to usageAccess, "notificationListener" to notificationAccess, "notificationListenerConnected" to NetworkNotificationListenerService.isConnected(), "batteryOptimizationExemption" to batteryOptimizationsIgnored,
                "screenCapture" to if (ScreenOcrCaptureService.isActive()) "active_user_approved_session" else "user_consent_required_to_start; session_can_be_reused_until_stopped"),
            "capabilities" to mapOf("appInventory" to "QUERY_ALL_PACKAGES; installed package metadata only, no app private data",
                "screenUnderstanding" to "Accessibility snapshots and OCR via user-approved MediaProjection",
                "privacyLimitations" to "Protected content, secure windows, private app databases and denied permissions are not accessible")
        )
    }

    override fun onDestroy() {
        if (voiceReceiverRegistered) {
            try { unregisterReceiver(voiceCommandReceiver) } catch (_: Exception) {}
            voiceReceiverRegistered = false
        }
        cameraCapture?.close()
        cameraCapture = null
        pendingCameraResult?.error("ACTIVITY_CLOSED", "NETWORK foi encerrado durante a captura da câmera.", null)
        pendingCameraResult = null
        pendingTermuxPermissionResult?.error("ACTIVITY_CLOSED", "NETWORK foi encerrado durante a solicitação de permissão Termux.", null)
        pendingTermuxPermissionResult = null
        radioBridge?.close()
        radioBridge = null
        pendingBluetoothResult?.error("ACTIVITY_CLOSED", "NETWORK foi encerrado durante a operação Bluetooth.", null)
        pendingBluetoothResult = null
        if (termuxReceiverRegistered) {
            try { unregisterReceiver(termuxResultReceiver) } catch (_: Exception) {}
            termuxReceiverRegistered = false
        }
        termuxCallbacks.values.forEach { it.error("ACTIVITY_CLOSED", "NETWORK foi encerrado antes do retorno do Termux.", null) }
        termuxCallbacks.clear()
        screenCaptureResult?.error("ACTIVITY_CLOSED", "NETWORK foi encerrado durante a captura de tela.", null)
        screenCaptureResult = null
        filePickerResult?.error("ACTIVITY_CLOSED", "NETWORK foi encerrado durante a seleção de arquivo.", null)
        filePickerResult = null
        biometricResult?.error("ACTIVITY_CLOSED", "NETWORK foi encerrado durante a autenticação.", null)
        biometricResult = null
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "micro/screen_events").setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    NetworkAccessibilityService.setScreenEventSink(events)
                }
                override fun onCancel(arguments: Any?) {
                    NetworkAccessibilityService.setScreenEventSink(null)
                }
            }
        )
        // BLE/NFC são recursos opcionais: uma falha do fabricante/serviço Bluetooth
        // nunca pode impedir o Flutter de abrir a tela principal.
        radioBridge = try {
            NetworkRadioBridge(this) { event ->
                runOnUiThread { radioEventSink?.success(event) }
            }
        } catch (_: Throwable) {
            null
        }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "micro/radio_events").setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) { radioEventSink = events }
                override fun onCancel(arguments: Any?) { radioEventSink = null }
            }
        )
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "micro/voice_events").setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) { voiceEventSink = events }
                override fun onCancel(arguments: Any?) { voiceEventSink = null }
            }
        )
        // Os receptores são auxiliares. Falhas de registro não devem derrubar
        // a Activity durante a inicialização, especialmente em ROMs Samsung.
        if (!voiceReceiverRegistered) {
            try {
                val filter = IntentFilter(NetworkBubbleService.ACTION_VOICE_TOGGLE)
                if (Build.VERSION.SDK_INT >= 33) registerReceiver(voiceCommandReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
                else registerReceiver(voiceCommandReceiver, filter)
                voiceReceiverRegistered = true
            } catch (_: Throwable) {
                voiceReceiverRegistered = false
            }
        }
        if (!termuxReceiverRegistered) {
            try {
                val filter = IntentFilter("$packageName.TERMUX_RESULT")
                if (Build.VERSION.SDK_INT >= 33) registerReceiver(termuxResultReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
                else registerReceiver(termuxResultReceiver, filter)
                termuxReceiverRegistered = true
            } catch (_: Throwable) {
                termuxReceiverRegistered = false
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channel).setMethodCallHandler { call, result ->
            when (call.method) {
                "phone_bluetooth_start_scan" -> {
                    if (pendingBluetoothResult != null) result.error("BLUETOOTH_BUSY", "Solicitação de permissão Bluetooth já está em andamento.", null)
                    else {
                        val required = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
                        } else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
                        val missing = required.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
                        if (missing.isNotEmpty()) {
                            pendingBluetoothResult = result
                            requestPermissions(missing.toTypedArray(), 4301)
                        } else result.success(radioBridge?.startBluetoothScan() ?: mapOf("success" to false, "error" to "Bridge Bluetooth indisponível."))
                    }
                }
                "phone_bluetooth_stop_scan" -> result.success(radioBridge?.stopBluetoothScan() ?: mapOf("success" to true, "scanning" to false))
                "phone_nfc_start_reading" -> result.success(radioBridge?.startNfcReading() ?: mapOf("success" to false, "error" to "Bridge NFC indisponível."))
                "phone_nfc_stop_reading" -> result.success(radioBridge?.stopNfcReading() ?: mapOf("success" to true, "reading" to false))
                "phone_samsung_knox_status" -> result.success(NetworkSamsungBridge(this).status())
                "phone_camera_capture" -> {
                    if (pendingCameraResult != null || cameraCapture != null) result.error("CAMERA_BUSY", "Já existe uma captura em andamento.", null)
                    else if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                        pendingCameraResult = result
                        requestPermissions(arrayOf(Manifest.permission.CAMERA), 4302)
                    } else startCameraCapture(result)
                }
                "agent_keep_alive_start" -> {
                    val serviceIntent = Intent(this, MicroRuntimeService::class.java).setAction(MicroRuntimeService.ACTION_AGENT_START)
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(serviceIntent) else startService(serviceIntent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("AGENT_SERVICE", "Não foi possível manter a tarefa ativa em segundo plano: ${e.message}", null)
                    }
                }
                "agent_keep_alive_stop" -> {
                    try {
                        startService(Intent(this, MicroRuntimeService::class.java).setAction(MicroRuntimeService.ACTION_AGENT_STOP))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("AGENT_SERVICE", e.message, null)
                    }
                }
                "phone_android_sensitivity" -> result.success(androidSensitivitySnapshot())
                "phone_notification_access_status" -> result.success(mapOf(
                    "accessGranted" to notificationListenerEnabled(),
                    "connected" to NetworkNotificationListenerService.isConnected()
                ))
                "phone_notifications_read" -> {
                    val limit = (call.argument<Number>("limit")?.toInt() ?: 50).coerceIn(1, 100)
                    result.success(NetworkNotificationListenerService.snapshot(limit))
                }
                "phone_open_notification_access_settings" -> {
                    try {
                        startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        result.success(true)
                    } catch (error: Exception) {
                        result.error("NOTIFICATION_SETTINGS", error.message ?: "Não foi possível abrir as configurações de notificações.", null)
                    }
                }
                "phone_file_pick" -> {
                    if (filePickerResult != null) result.error("FILE_PICKER_BUSY", "Seletor de arquivo já está aberto.", null)
                    else {
                        filePickerResult = result
                        try {
                            val picker = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                                addCategory(Intent.CATEGORY_OPENABLE)
                                type = call.argument<String>("mimeType")?.takeIf { it.isNotBlank() } ?: "*/*"
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                            }
                            startActivityForResult(picker, 4201)
                        } catch (e: Exception) {
                            filePickerResult = null
                            result.error("FILE_PICKER", e.message, null)
                        }
                    }
                }
                "phone_biometric_auth" -> {
                    if (biometricResult != null) result.error("BIOMETRIC_BUSY", "Autenticação já está aberta.", null)
                    else {
                        // Android 10 supports biometric-only prompts; DEVICE_CREDENTIAL
                        // as an allowed authenticator is enabled from Android 11 onward.
                        val authenticators = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            BiometricManager.Authenticators.BIOMETRIC_WEAK or BiometricManager.Authenticators.DEVICE_CREDENTIAL
                        } else {
                            BiometricManager.Authenticators.BIOMETRIC_WEAK
                        }
                        val availability = BiometricManager.from(this).canAuthenticate(authenticators)
                        if (availability != BiometricManager.BIOMETRIC_SUCCESS) {
                            result.success(mapOf("success" to false, "code" to availability, "message" to "Configure biometria ou bloqueio de tela no Android."))
                        } else {
                            biometricResult = result
                            val prompt = BiometricPrompt(this, ContextCompat.getMainExecutor(this), object : BiometricPrompt.AuthenticationCallback() {
                                override fun onAuthenticationSucceeded(authResult: BiometricPrompt.AuthenticationResult) {
                                    biometricResult?.success(mapOf("success" to true, "authenticated" to true))
                                    biometricResult = null
                                }
                                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                                    biometricResult?.success(mapOf("success" to false, "cancelled" to true, "message" to errString.toString()))
                                    biometricResult = null
                                }
                            })
                            val promptBuilder = BiometricPrompt.PromptInfo.Builder()
                                .setTitle(call.argument<String>("title")?.take(60)?.ifBlank { "Confirmar identidade" } ?: "Confirmar identidade")
                                .setSubtitle(call.argument<String>("subtitle")?.take(100) ?: "Autentique para continuar no NETWORK")
                            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) promptBuilder.setNegativeButtonText("Cancelar")
                            val info = promptBuilder.setAllowedAuthenticators(authenticators).build()
                            prompt.authenticate(info)
                        }
                    }
                }
                "phone_schedule_reminder" -> {
                    val title = call.argument<String>("title")?.trim().orEmpty()
                    val message = call.argument<String>("message")?.trim().orEmpty()
                    val delay = (call.argument<Number>("delayMinutes")?.toLong() ?: 1L).coerceIn(1L, 525600L)
                    val id = call.argument<String>("id")?.trim()?.takeIf { it.isNotEmpty() } ?: UUID.randomUUID().toString()
                    if (title.isBlank() || message.isBlank()) result.error("REMINDER_ARGUMENTS", "Título e mensagem são obrigatórios.", null)
                    else {
                        val request = OneTimeWorkRequestBuilder<NetworkReminderWorker>()
                            .setInitialDelay(delay, TimeUnit.MINUTES)
                            .setInputData(workDataOf("title" to title.take(100), "message" to message.take(1000), "id" to id))
                            .addTag("network-reminder").build()
                        WorkManager.getInstance(this).enqueueUniqueWork("network-reminder-$id", ExistingWorkPolicy.REPLACE, request)
                        result.success(mapOf("success" to true, "id" to id, "scheduled" to true, "delayMinutes" to delay))
                    }
                }
                "phone_cancel_reminder" -> {
                    val id = call.argument<String>("id")?.trim().orEmpty()
                    if (id.isBlank()) result.error("REMINDER_ID", "ID obrigatório.", null)
                    else {
                        WorkManager.getInstance(this).cancelUniqueWork("network-reminder-$id")
                        result.success(mapOf("success" to true, "id" to id, "cancelRequested" to true))
                    }
                }
                "phone_reminder_status" -> {
                    val id = call.argument<String>("id")?.trim().orEmpty()
                    if (id.isBlank()) result.error("REMINDER_ID", "ID obrigatório.", null)
                    else WorkManager.getInstance(this).getWorkInfosForUniqueWork("network-reminder-$id").addListener({
                        try {
                            val states = WorkManager.getInstance(this).getWorkInfosForUniqueWork("network-reminder-$id").get().map { it.state.name }
                            result.success(mapOf("id" to id, "states" to states))
                        } catch (e: Exception) { result.error("REMINDER_STATUS", e.message, null) }
                    }, ContextCompat.getMainExecutor(this))
                }

                "phone_open_usage_access_settings" -> {
                    try {
                        startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        result.success(true)
                    } catch (error: Exception) {
                        result.error("USAGE_SETTINGS", error.message ?: "Não foi possível abrir as configurações de acesso de uso.", null)
                    }
                }
                "phone_device_snapshot", "phone_battery_info", "phone_network_info", "phone_storage_info" -> {
                    val snapshot = NetworkNativeCapabilities.snapshot(this)
                    val selected = when (call.method) {
                        "phone_battery_info" -> snapshot["battery"]
                        "phone_network_info" -> snapshot["network"]
                        "phone_storage_info" -> snapshot["storage"]
                        else -> snapshot
                    }
                    result.success(selected)
                }
                "phone_dial", "phone_sms_compose", "phone_pick_contact", "phone_email_compose" -> {
                    val value = call.argument<String>("value")
                        ?: call.argument<String>("number")
                        ?: call.argument<String>("text")
                    result.success(NetworkNativeCapabilities.launchCommunication(this, call.method, value))
                }
                "phone_list_apps" -> result.success(installedAppsInventory())
                "open_app_resolved" -> {
                    // Compatibilidade com os formatos de argumentos usados pelos agentes.
                    val appQuery = sequenceOf("app", "app_name", "appName", "name", "package", "package_name", "packageName")
                        .mapNotNull { key -> call.argument<String>(key)?.trim()?.takeIf { it.isNotEmpty() } }
                        .firstOrNull().orEmpty()
                    val resolved = resolveAppByName(appQuery)
                    val packageId = resolved["package"]?.toString().orEmpty()
                    if (resolved["success"] != true || packageId.isBlank()) {
                        result.success(resolved)
                    } else {
                        try {
                            // Antes de iniciar outro processo, reutilize uma janela pop-up
                            // que já exista para qualquer aplicativo, não apenas um específico.
                            val windows = NetworkAccessibilityService.execute("phone_window_list", emptyMap()).toString()
                            val existingWindow = windows.lineSequence().any { line ->
                                line.trim().startsWith("APP=$packageId ")
                            }
                            if (existingWindow) {
                                val currentWindow = NetworkAccessibilityService.execute(
                                    "phone_window_read", mapOf("package" to packageId)
                                ).toString()
                                result.success(mapOf(
                                    "success" to true, "alreadyOpen" to true,
                                    "windowMode" to true, "name" to resolved["name"],
                                    "package" to packageId, "screen" to currentWindow
                                ))
                            } else if (call.argument<Boolean>("windowMode") == true) {
                                val status = NetworkAccessibilityService.execute(
                                    "phone_open_app_window", mapOf("package" to packageId)
                                ).toString()
                                val alreadyOpen = status.startsWith("JANELA_JA_ABERTA")
                                val limited = status.startsWith("LIMITE_JANELAS_ATINGIDO")
                                val failed = status.startsWith("ERRO:") || limited ||
                                    status.startsWith("JANELA_FLUTUANTE_NAO_CONFIRMADA")
                                result.success(mapOf(
                                    "success" to (!failed || alreadyOpen),
                                    "alreadyOpen" to alreadyOpen,
                                    "dispatched" to (!limited && !alreadyOpen),
                                    "windowMode" to true,
                                    "name" to resolved["name"], "package" to packageId,
                                    "result" to status, "error" to if (failed) status else null
                                ))
                            } else {
                                // Não considerar sucesso só porque startActivity foi disparado.
                                NetworkAccessibilityService.openAppAndRead(packageId) { screen ->
                                    val opened = screen.startsWith("APP_ABERTO_TELA_DETECTADA") ||
                                        screen.startsWith("APP_JA_ATIVO")
                                    result.success(mapOf(
                                        "success" to opened, "dispatched" to true,
                                        "name" to resolved["name"], "package" to packageId,
                                        "screen" to screen, "error" to if (opened) null else screen
                                    ))
                                }
                            }
                        } catch (e: Exception) {
                            result.success(mapOf(
                                "success" to false, "name" to resolved["name"],
                                "package" to packageId,
                                "error" to (e.message ?: "Falha ao abrir ou reutilizar a janela do aplicativo.")
                            ))
                        }
                    }
                }
                "launch_app" -> {
                    val packageName = call.argument<String>("package")?.trim().orEmpty()
                    if (packageName.isBlank() || packageName.length > 200) {
                        result.error("APP_PACKAGE", "Identificador de aplicativo inválido.", null)
                    } else {
                        val launch = packageManager.getLaunchIntentForPackage(packageName)
                        if (launch == null) result.success(false)
                        else {
                            launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            try { startActivity(launch); result.success(true) }
                            catch (e: Exception) { result.error("APP_LAUNCH", e.message, null) }
                        }
                    }
                }
                "hasOverlayPermission" -> result.success(Build.VERSION.SDK_INT < 23 || Settings.canDrawOverlays(this))
                "requestOverlayPermission" -> {
                    if (Build.VERSION.SDK_INT >= 23 && !Settings.canDrawOverlays(this)) {
                        startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")))
                    }
                    result.success(true)
                }
                "isAccessibilityEnabled" -> {
                    val enabled = Settings.Secure.getString(contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: ""
                    val component = ComponentName(this, NetworkAccessibilityService::class.java).flattenToString()
                    result.success(enabled.split(':').any { it.equals(component, true) })
                }
                "openAccessibilitySettings" -> {
                    startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                    result.success(true)
                }
                "setBubbleState" -> {
                    val state = call.argument<String>("state") ?: "idle"
                    sendBroadcast(Intent(NetworkBubbleService.ACTION_BUBBLE_STATE).setPackage(packageName).putExtra("state", state))
                    result.success(true)
                }
                "startFloatingBubble" -> {
                    if (Build.VERSION.SDK_INT >= 23 && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                        requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 4105)
                        result.error("MICROPHONE_PERMISSION_REQUIRED", "Autorize o microfone e toque novamente em Assistente flutuante.", null)
                    } else if (Build.VERSION.SDK_INT >= 23 && !Settings.canDrawOverlays(this)) {
                        result.error("OVERLAY_PERMISSION", "Permissão de sobreposição não concedida.", null)
                    } else {
                        val serviceIntent = Intent(this, NetworkBubbleService::class.java)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(serviceIntent) else startService(serviceIntent)
                        result.success(true)
                    }
                }
                "stopFloatingBubble" -> {
                    stopService(Intent(this, NetworkBubbleService::class.java))
                    result.success(true)
                }
                "screen_capture_active" -> result.success(ScreenOcrCaptureService.isActive())
                "request_screen_capture_permission" -> {
                    val enabled = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
                        .getBoolean("flutter.network_screen_reading_enabled_v1", true)
                    if (!enabled) {
                        result.error("SCREEN_READING_DISABLED", "A leitura de tela está desativada nas personalizações do NETWORK.", null)
                    } else if (screenCaptureResult != null) {
                        result.error("CAPTURE_BUSY", "Já existe uma captura de tela em andamento.", null)
                    } else {
                        startMediaProjectionCapture(result)
                    }
                }
                "stop_screen_capture" -> {
                    screenCaptureResult?.error("CAPTURE_STOPPED", "A leitura visual foi desativada nas personalizações.", null)
                    screenCaptureResult = null
                    stopService(Intent(this, ScreenOcrCaptureService::class.java))
                    result.success(true)
                }
                "phone_screen_ocr_capture" -> {
                    val enabled = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
                        .getBoolean("flutter.network_screen_reading_enabled_v1", true)
                    if (!enabled) {
                        result.error("SCREEN_READING_DISABLED", "A leitura de tela está desativada nas personalizações do NETWORK.", null)
                    } else if (screenCaptureResult != null) {
                        result.error("CAPTURE_BUSY", "Já existe uma captura de tela em andamento.", null)
                    } else {
                        val nativeStarted = NetworkAccessibilityService.captureScreenshot { path ->
                            if (!path.isNullOrBlank()) result.success(path)
                            else startMediaProjectionCapture(result)
                        }
                        if (!nativeStarted) startMediaProjectionCapture(result)
                    }
                }
                "phone_termux_status" -> result.success(termuxStatus())
                "phone_termux_request_permission" -> {
                    if (pendingTermuxPermissionResult != null) result.error("TERMUX_PERMISSION_BUSY", "Já existe uma solicitação de permissão Termux em andamento.", null)
                    else if (!termuxStatus()["installed"].let { it == true }) result.success(mapOf("success" to false, "error" to "Termux não está instalado."))
                    else if (checkSelfPermission("com.termux.permission.RUN_COMMAND") == PackageManager.PERMISSION_GRANTED) result.success(mapOf("success" to true, "granted" to true))
                    else {
                        pendingTermuxPermissionResult = result
                        requestPermissions(arrayOf("com.termux.permission.RUN_COMMAND"), 4303)
                    }
                }
                "local_shell_exec" -> {
                    val command = call.argument<String>("command")?.trim().orEmpty()
                    val workdir = call.argument<String>("workdir")?.trim().orEmpty()
                    if (command.isEmpty() || command.length > 8000 || command.contains('\u0000')) {
                        result.error("LOCAL_SHELL_ARGUMENT", "Comando vazio, inválido ou acima de 8000 caracteres.", null)
                        return@setMethodCallHandler
                    }
                    if (checkSelfPermission("com.termux.permission.RUN_COMMAND") != PackageManager.PERMISSION_GRANTED) {
                        result.success(mapOf("success" to false, "error" to "Permissão RUN_COMMAND ainda não concedida. Use phone_termux_request_permission e autorize o NETWORK nas permissões adicionais do Android."))
                        return@setMethodCallHandler
                    }
                    val requestId = UUID.randomUUID().toString()
                    // Termux >= 0.109 returns output and exit status in the "result" Bundle.
                    val callbackIntent = Intent("$packageName.TERMUX_RESULT").setPackage(packageName)
                        .putExtra("request_id", requestId)
                    val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_ONE_SHOT or
                        (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
                    val callback = PendingIntent.getBroadcast(this, requestId.hashCode(), callbackIntent, pendingFlags)
                    val run = Intent("com.termux.RUN_COMMAND").setClassName(
                        "com.termux", "com.termux.app.RunCommandService"
                    ).putExtra("com.termux.RUN_COMMAND_PATH", "/data/data/com.termux/files/usr/bin/bash")
                        .putExtra("com.termux.RUN_COMMAND_ARGUMENTS", arrayOf("-lc", command))
                        .putExtra("com.termux.RUN_COMMAND_WORKDIR",
                            if (workdir.isEmpty()) "/data/data/com.termux/files/home" else workdir)
                        .putExtra("com.termux.RUN_COMMAND_BACKGROUND", true)
                        .putExtra("com.termux.RUN_COMMAND_PENDING_INTENT", callback)
                    try {
                        termuxCallbacks[requestId] = result
                        startService(run)
                    } catch (e: Exception) {
                        termuxCallbacks.remove(requestId)
                        result.error("LOCAL_SHELL_UNAVAILABLE",
                            "Não foi possível iniciar o Termux. Confira se está instalado (versão 0.109+), se NETWORK tem a permissão “Executar comandos no Termux” e se allow-external-apps=true está configurado no Termux: ${e.message}", null)
                    }
                }
                "phone_open_app_and_read" -> {
                    val packageName = call.argument<String>("package")?.trim().orEmpty()
                    NetworkAccessibilityService.openAppAndRead(packageName) { screen ->
                        result.success(screen)
                    }
                }
                "phone_browser_search" -> {
                    val query = call.argument<String>("query")?.trim().orEmpty()
                    NetworkAccessibilityService.browserSearch(query) { screen ->
                        result.success(screen)
                    }
                }
                "phone_cancel_pending" -> {
                    result.success(NetworkAccessibilityService.cancelPendingActions())
                }
                "phone_wait_for_text" -> {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    val query = args["text"]?.toString().orEmpty()
                    try {
                        NetworkAccessibilityService.waitForTextVisible(query, { accepted ->
                            result.success(accepted)
                        }, (args["timeoutMs"] as? Number)?.toLong() ?: 0L)
                    } catch (e: Exception) {
                        result.error("PHONE_ACTION", e.message ?: "Falha ao aguardar elemento.", null)
                    }
                }
                "phone_focus_input" -> {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    try {
                        NetworkAccessibilityService.waitForInputFocus({ accepted ->
                            result.success(accepted)
                        }, (args["timeoutMs"] as? Number)?.toLong() ?: 0L)
                    } catch (e: Exception) {
                        result.error("PHONE_ACTION", e.message ?: "Falha ao focar campo.", null)
                    }
                }
                "phone_tap_text" -> {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    val query = args["text"]?.toString().orEmpty()
                    try {
                        // Busca semântica imediata; se a árvore não expuser o alvo,
                        // o Flutter pode usar OCR e bounds visuais sem ficar pendurado.
                        result.success(NetworkAccessibilityService.execute("phone_tap_text", mapOf("text" to query)))
                    } catch (e: Exception) {
                        result.error("PHONE_ACTION", e.message ?: "Falha ao localizar elemento.", null)
                    }
                }
                "phone_agent_status", "phone_screen_read", "phone_ui_index", "phone_execute_batch", "phone_tap", "phone_double_tap", "phone_scroll", "phone_long_press", "phone_swipe", "phone_drag", "phone_key", "phone_edit_action", "phone_type_text", "phone_press_back", "phone_home", "phone_recents", "phone_notifications", "phone_quick_settings", "phone_power_dialog", "phone_lock_screen", "phone_take_screenshot", "phone_split_screen", "phone_open_app", "phone_open_app_window", "phone_window_capabilities", "phone_window_list", "phone_window_read", "phone_window_tap_text", "phone_window_type_text", "phone_window_scroll" -> {
                    @Suppress("UNCHECKED_CAST")
                    val args = call.arguments as? Map<String, Any?> ?: emptyMap()
                    try {
                        result.success(NetworkAccessibilityService.execute(call.method, args))
                    } catch (e: Exception) {
                        result.error("PHONE_ACTION", e.message ?: "Falha na ação de acessibilidade.", null)
                    }
                }
                "isArm64" -> result.success(Build.SUPPORTED_ABIS.any { it == "arm64-v8a" })
                "installBundled" -> {
                    val prefix = call.argument<String>("prefix")
                    if (prefix.isNullOrBlank()) {
                        result.error("ARGUMENT", "Destino ausente", null)
                        return@setMethodCallHandler
                    }
                    // A cópia do modelo tem cerca de 9 GB: nunca executar na thread da interface.
                    Thread {
                        try {
                            val root = File(prefix)
                            val binary = File(root, "bin/ollama")
                            val modelManifests = File(filesDir, "models/manifests")
                            val marker = File(filesDir, "bundle-installed.marker")
                            if (!marker.exists() || !binary.exists() || !modelManifests.exists()) {
                                marker.delete()
                                copyAssetTree("flutter_assets/assets/bundle/runtime", root)
                                copyAssetTree("flutter_assets/assets/bundle/models", File(filesDir, "models"))
                                if (!binary.exists() || !modelManifests.exists()) {
                                    throw IllegalStateException("Runtime ou manifestos do modelo não foram copiados")
                                }
                                marker.writeText("CODEX bundle v1")
                            }
                            Handler(Looper.getMainLooper()).post { result.success(true) }
                        } catch (e: Exception) {
                            Handler(Looper.getMainLooper()).post {
                                result.error("BUNDLE_INSTALL", e.message, null)
                            }
                        }
                    }.start()
                }
                "startAgentKeepAlive" -> {
                    val intent = Intent(this, MicroRuntimeService::class.java).apply {
                        action = MicroRuntimeService.ACTION_AGENT_START
                    }
                    if (Build.VERSION.SDK_INT >= 33 &&
                        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4104)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
                    result.success(true)
                }
                "stopAgentKeepAlive" -> {
                    val intent = Intent(this, MicroRuntimeService::class.java).apply {
                        action = MicroRuntimeService.ACTION_AGENT_STOP
                    }
                    startService(intent)
                    result.success(true)
                }
                "startOllama" -> {
                    val prefix = call.argument<String>("prefix")
                    if (prefix.isNullOrBlank()) {
                        result.error("ARGUMENT", "Prefix ausente", null)
                        return@setMethodCallHandler
                    }
                    val intent = Intent(this, MicroRuntimeService::class.java).apply {
                        action = MicroRuntimeService.ACTION_START
                        putExtra(MicroRuntimeService.EXTRA_PREFIX, prefix)
                    }
                    if (Build.VERSION.SDK_INT >= 33 &&
                        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4103)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
                    result.success(true)
                }
                "stopOllama" -> {
                    val intent = Intent(this, MicroRuntimeService::class.java).apply {
                        action = MicroRuntimeService.ACTION_STOP
                    }
                    startService(intent)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onResume() {
        super.onResume()
        radioBridge?.onResume()
    }

    override fun onPause() {
        radioBridge?.onPause()
        super.onPause()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 4303) {
            val callback = pendingTermuxPermissionResult ?: return
            pendingTermuxPermissionResult = null
            val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
            callback.success(mapOf(
                "success" to granted,
                "granted" to granted,
                "error" to if (granted) null else "Permissão RUN_COMMAND negada. Ative-a nas permissões adicionais do NETWORK."
            ))
            return
        }
        if (requestCode == 4302) {
            val callback = pendingCameraResult ?: return
            pendingCameraResult = null
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) startCameraCapture(callback)
            else callback.success(mapOf("success" to false, "permissionGranted" to false, "error" to "Permissão de câmera não concedida."))
            return
        }
        if (requestCode == 4301) {
            val callback = pendingBluetoothResult ?: return
            pendingBluetoothResult = null
            if (grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }) {
                callback.success(radioBridge?.startBluetoothScan() ?: mapOf("success" to false, "error" to "Bridge Bluetooth indisponível."))
            } else {
                callback.success(mapOf("success" to false, "permissionGranted" to false, "error" to "Permissão necessária para buscar dispositivos Bluetooth não concedida."))
            }
        }
    }

    private fun termuxStatus(): Map<String, Any?> {
        val installed = try {
            val info = packageManager.getPackageInfo("com.termux", 0)
            @Suppress("DEPRECATION")
            val legacyVersionCode = info.versionCode.toLong()
            mapOf("versionName" to info.versionName, "versionCode" to if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else legacyVersionCode)
        } catch (_: Exception) { null }
        val permissionGranted = checkSelfPermission("com.termux.permission.RUN_COMMAND") == PackageManager.PERMISSION_GRANTED
        return mapOf(
            "success" to true,
            "installed" to (installed != null),
            "version" to installed?.get("versionName"),
            "versionCode" to installed?.get("versionCode"),
            "runCommandPermissionGranted" to permissionGranted,
            "allowExternalApps" to "not_readable_from_NETWORK; enable allow-external-apps=true in Termux settings file",
            "minimumVersionForResultCallback" to "0.109",
            "readyToRun" to (installed != null && permissionGranted),
            "setup" to listOf(
                "Termux instalado (versão >= 0.109 para retorno de resultados)",
                "Permitir NETWORK em Android > Apps > NETWORK > Permissões adicionais > Executar comandos no Termux",
                "Em ~/.termux/termux.properties, configurar allow-external-apps=true e reiniciar/recarregar Termux"
            )
        )
    }

    private fun startCameraCapture(result: MethodChannel.Result) {
        val capture = NetworkCameraCapture(this)
        cameraCapture = capture
        capture.capture { outcome ->
            if (cameraCapture === capture) cameraCapture = null
            result.success(outcome)
        }
    }

    private fun createScreenCaptureReceiver(): ResultReceiver =
        object : ResultReceiver(Handler(Looper.getMainLooper())) {
            override fun onReceiveResult(resultCode: Int, resultData: Bundle?) {
                val callback = screenCaptureResult
                screenCaptureResult = null
                if (callback == null) return
                if (resultCode == Activity.RESULT_OK) {
                    val path = resultData?.getString("path")
                    if (path.isNullOrBlank()) callback.error("CAPTURE_FAILED", "O serviço OCR não retornou a imagem.", null)
                    else callback.success(path)
                } else {
                    callback.error("CAPTURE_FAILED", resultData?.getString("error") ?: "Falha ao capturar a tela.", null)
                }
            }
        }

    private fun startMediaProjectionCapture(result: MethodChannel.Result) {
        if (screenCaptureResult != null) {
            result.error("CAPTURE_BUSY", "Já existe uma captura de tela em andamento.", null)
            return
        }
        screenCaptureResult = result
        // A autorização é uma decisão do usuário: não expirar enquanto o diálogo
        // do Android estiver aberto. O serviço informa falhas reais de captura.
        val receiver = createScreenCaptureReceiver()
        if (ScreenOcrCaptureService.requestCapture(receiver)) return
        val manager = getSystemService(MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        try {
            startActivityForResult(manager.createScreenCaptureIntent(), 4199)
        } catch (e: Exception) {
            screenCaptureResult = null
            result.error("CAPTURE_PERMISSION", "Não foi possível solicitar permissão de captura: ${e.message}", null)
        }
    }

    @Deprecated("Deprecated in Android API; retained for Android 10 compatibility")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 4201) {
            val callback = filePickerResult ?: return
            filePickerResult = null
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                callback.success(mapOf("success" to false, "cancelled" to true))
                return
            }
            val uri = data.data!!
            try {
                val flags = data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                var persisted = false
                if (flags != 0) {
                    contentResolver.takePersistableUriPermission(uri, flags)
                    persisted = true
                }
                var name: String? = null
                var size: Long? = null
                contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val ni = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        val si = cursor.getColumnIndex(OpenableColumns.SIZE)
                        if (ni >= 0) name = cursor.getString(ni)
                        if (si >= 0 && !cursor.isNull(si)) size = cursor.getLong(si)
                    }
                }
                callback.success(mapOf("success" to true, "uri" to uri.toString(), "name" to (name ?: uri.lastPathSegment ?: "arquivo"), "size" to size, "mimeType" to contentResolver.getType(uri), "persistedReadPermission" to persisted))
            } catch (e: Exception) { callback.error("FILE_PICKER_RESULT", e.message, null) }
            return
        }
        if (requestCode != 4199) return
        val callback = screenCaptureResult ?: return
        if (resultCode != Activity.RESULT_OK || data == null) {
            screenCaptureResult = null
            callback.error("CAPTURE_DENIED", "Permissão de captura de tela negada.", null)
            return
        }
        try {
            val receiver = createScreenCaptureReceiver()
            val service = Intent(this, ScreenOcrCaptureService::class.java)
                .putExtra(ScreenOcrCaptureService.EXTRA_RESULT_CODE, resultCode)
                .putExtra(ScreenOcrCaptureService.EXTRA_DATA, data)
                .putExtra(ScreenOcrCaptureService.EXTRA_RECEIVER, receiver)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(service) else startService(service)
        } catch (e: Exception) {
            screenCaptureResult = null
            callback.error("CAPTURE_FAILED", e.message ?: "Falha ao iniciar o serviço OCR.", null)
        }
    }

    private fun copyAssetTree(assetPath: String, destination: File) {
        destination.mkdirs()
        val children = assets.list(assetPath) ?: emptyArray()
        if (children.isEmpty()) {
            assets.open(assetPath).use { input ->
                destination.outputStream().use { output -> input.copyTo(output, 1024 * 1024) }
            }
            destination.setExecutable(true, false)
            return
        }
        for (child in children) {
            copyAssetTree("$assetPath/$child", File(destination, child))
        }
    }
}
