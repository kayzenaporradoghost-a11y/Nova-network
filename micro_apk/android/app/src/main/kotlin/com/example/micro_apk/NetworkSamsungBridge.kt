package com.example.micro_apk

import android.app.Activity
import android.app.admin.DevicePolicyManager
import android.content.Context
import android.os.Build

/**
 * Read-only Samsung Knox capability probe.
 *
 * The consumer app never silently activates device-admin privileges. Knox
 * enterprise operations require the vendor SDK, a compatible managed device,
 * administrator enrollment and (for many APIs) a valid Knox license.
 */
class NetworkSamsungBridge(private val activity: Activity) {
    fun status(): Map<String, Any?> {
        val samsung = Build.MANUFACTURER.equals("samsung", ignoreCase = true) ||
            Build.BRAND.equals("samsung", ignoreCase = true)
        val sdkClasses = listOf(
            "com.samsung.android.knox.EnterpriseDeviceManager",
            "com.samsung.android.knox.license.KnoxEnterpriseLicenseManager"
        )
        val availableClasses = sdkClasses.filter { className ->
            try {
                Class.forName(className, false, activity.classLoader)
                true
            } catch (_: Throwable) {
                false
            }
        }
        val policy = activity.getSystemService(Context.DEVICE_POLICY_SERVICE) as? DevicePolicyManager
        val isDeviceOwner = try { policy?.isDeviceOwnerApp(activity.packageName) == true } catch (_: Exception) { false }
        val isProfileOwner = try { policy?.isProfileOwnerApp(activity.packageName) == true } catch (_: Exception) { false }
        val knoxPackages = listOf(
            "com.samsung.android.knox.containercore",
            "com.samsung.android.knox.kpecore",
            "com.samsung.android.knox.attestation"
        ).filter { packageName ->
            try {
                activity.packageManager.getPackageInfo(packageName, 0)
                true
            } catch (_: Exception) { false }
        }
        val sdkPresent = availableClasses.isNotEmpty()
        val managed = isDeviceOwner || isProfileOwner
        return mapOf(
            "success" to true,
            "manufacturer" to Build.MANUFACTURER,
            "brand" to Build.BRAND,
            "model" to Build.MODEL,
            "androidVersion" to Build.VERSION.RELEASE,
            "apiLevel" to Build.VERSION.SDK_INT,
            "isSamsungDevice" to samsung,
            "knoxSdkPresent" to sdkPresent,
            "knoxSdkClasses" to availableClasses,
            "knoxSystemPackages" to knoxPackages,
            "networkIsDeviceOwner" to isDeviceOwner,
            "networkIsProfileOwner" to isProfileOwner,
            "managedEnrollmentDetected" to managed,
            "enterpriseActionsEnabled" to false,
            "enterpriseActionsReason" to when {
                !samsung -> "O aparelho não foi identificado como Samsung."
                !sdkPresent -> "As classes do Knox SDK não estão disponíveis para este aplicativo/aparelho."
                !managed -> "NETWORK não está registrado como Device Owner ou Profile Owner."
                else -> "A presença do SDK e do gerenciamento foi detectada, mas ações empresariais permanecem desativadas até validar licença Knox e políticas específicas."
            },
            "note" to "Diagnóstico somente leitura. Nenhuma política, administração do aparelho ou licença foi alterada."
        )
    }
}
