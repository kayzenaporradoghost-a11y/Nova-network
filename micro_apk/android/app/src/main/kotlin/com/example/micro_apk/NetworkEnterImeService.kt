package com.example.micro_apk

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.inputmethodservice.InputMethodService
import android.view.KeyEvent

/**
 * Minimal keyboard bridge used only to send literal Enter events on Android 10,
 * where AccessibilityService cannot inject arbitrary key events into another app.
 * It deliberately has no visible keyboard UI.
 */
class NetworkEnterImeService : InputMethodService() {
    companion object {
        const val ACTION_SEND_ENTER = "com.example.micro_apk.NETWORK_SEND_ENTER"
    }

    private val enterReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != ACTION_SEND_ENTER) return
            val connection = currentInputConnection ?: return
            val sentDown = connection.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER))
            val sentUp = connection.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_ENTER))
            if (sentDown && sentUp) connection.finishComposingText()
        }
    }

    override fun onCreate() {
        super.onCreate()
        val filter = IntentFilter(ACTION_SEND_ENTER)
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            registerReceiver(enterReceiver, filter, RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            registerReceiver(enterReceiver, filter)
        }
    }

    override fun onDestroy() {
        try { unregisterReceiver(enterReceiver) } catch (_: Exception) {}
        super.onDestroy()
    }
}
