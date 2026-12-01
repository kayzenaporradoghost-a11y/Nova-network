package com.example.micro_apk

import android.inputmethodservice.InputMethodService
import android.view.KeyEvent

/**
 * NETWORK keyboard bridge. The user must explicitly enable and select this IME.
 * It has no visible keyboard UI: commands are delivered to the focused editor's
 * InputConnection, which also works for editors that do not expose EditText nodes.
 */
class NetworkEnterImeService : InputMethodService() {
    companion object {
        @Volatile private var instance: NetworkEnterImeService? = null

        fun isReady(): Boolean = instance?.currentInputConnection != null

        fun commitText(value: String): Boolean {
            if (value.length > 5000) throw IllegalArgumentException("Texto excede 5000 caracteres.")
            val connection = instance?.currentInputConnection ?: return false
            return connection.commitText(value, 1)
        }

        fun sendKey(key: String, modifiers: List<String> = emptyList()): Boolean {
            val service = instance ?: return false
            val connection = service.currentInputConnection ?: return false
            val keyCode = keyCode(key) ?: throw IllegalArgumentException("Tecla não reconhecida: $key")
            val modifierCodes = modifiers.mapNotNull { modifierCode(it) }
            if (modifierCodes.size != modifiers.size) throw IllegalArgumentException("Modificador não reconhecido.")
            val meta = modifierCodes.fold(0) { value, code ->
                value or when (code) {
                    KeyEvent.KEYCODE_SHIFT_LEFT -> KeyEvent.META_SHIFT_ON
                    KeyEvent.KEYCODE_CTRL_LEFT -> KeyEvent.META_CTRL_ON
                    KeyEvent.KEYCODE_ALT_LEFT -> KeyEvent.META_ALT_ON
                    KeyEvent.KEYCODE_META_LEFT -> KeyEvent.META_META_ON
                    else -> 0
                }
            }
            modifierCodes.forEach { code ->
                connection.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code))
            }
            val down = connection.sendKeyEvent(KeyEvent(0, 0, KeyEvent.ACTION_DOWN, keyCode, 0, meta))
            val up = connection.sendKeyEvent(KeyEvent(0, 0, KeyEvent.ACTION_UP, keyCode, 0, meta))
            modifierCodes.asReversed().forEach { code ->
                connection.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code))
            }
            if (key.equals("enter", true) || key.equals("return", true)) connection.finishComposingText()
            return down && up
        }

        private fun modifierCode(value: String): Int? = when (value.lowercase()) {
            "shift" -> KeyEvent.KEYCODE_SHIFT_LEFT
            "ctrl", "control" -> KeyEvent.KEYCODE_CTRL_LEFT
            "alt" -> KeyEvent.KEYCODE_ALT_LEFT
            "meta", "cmd", "win" -> KeyEvent.KEYCODE_META_LEFT
            else -> null
        }

        private fun keyCode(value: String): Int? = when (value.lowercase().replace("-", "_")) {
            "enter", "return" -> KeyEvent.KEYCODE_ENTER
            "tab" -> KeyEvent.KEYCODE_TAB
            "esc", "escape" -> KeyEvent.KEYCODE_ESCAPE
            "backspace" -> KeyEvent.KEYCODE_DEL
            "delete", "forward_delete" -> KeyEvent.KEYCODE_FORWARD_DEL
            "space" -> KeyEvent.KEYCODE_SPACE
            "up", "arrow_up" -> KeyEvent.KEYCODE_DPAD_UP
            "down", "arrow_down" -> KeyEvent.KEYCODE_DPAD_DOWN
            "left", "arrow_left" -> KeyEvent.KEYCODE_DPAD_LEFT
            "right", "arrow_right" -> KeyEvent.KEYCODE_DPAD_RIGHT
            "home" -> KeyEvent.KEYCODE_MOVE_HOME
            "end" -> KeyEvent.KEYCODE_MOVE_END
            "page_up" -> KeyEvent.KEYCODE_PAGE_UP
            "page_down" -> KeyEvent.KEYCODE_PAGE_DOWN
            "insert" -> KeyEvent.KEYCODE_INSERT
            "back" -> KeyEvent.KEYCODE_BACK
            "menu" -> KeyEvent.KEYCODE_MENU
            "copy" -> KeyEvent.KEYCODE_C
            "cut" -> KeyEvent.KEYCODE_X
            "paste" -> KeyEvent.KEYCODE_V
            "select_all" -> KeyEvent.KEYCODE_A
            "a" -> KeyEvent.KEYCODE_A
            "b" -> KeyEvent.KEYCODE_B
            "c" -> KeyEvent.KEYCODE_C
            "d" -> KeyEvent.KEYCODE_D
            "e" -> KeyEvent.KEYCODE_E
            "f" -> KeyEvent.KEYCODE_F
            "g" -> KeyEvent.KEYCODE_G
            "h" -> KeyEvent.KEYCODE_H
            "i" -> KeyEvent.KEYCODE_I
            "j" -> KeyEvent.KEYCODE_J
            "k" -> KeyEvent.KEYCODE_K
            "l" -> KeyEvent.KEYCODE_L
            "m" -> KeyEvent.KEYCODE_M
            "n" -> KeyEvent.KEYCODE_N
            "o" -> KeyEvent.KEYCODE_O
            "p" -> KeyEvent.KEYCODE_P
            "q" -> KeyEvent.KEYCODE_Q
            "r" -> KeyEvent.KEYCODE_R
            "s" -> KeyEvent.KEYCODE_S
            "t" -> KeyEvent.KEYCODE_T
            "u" -> KeyEvent.KEYCODE_U
            "v" -> KeyEvent.KEYCODE_V
            "w" -> KeyEvent.KEYCODE_W
            "x" -> KeyEvent.KEYCODE_X
            "y" -> KeyEvent.KEYCODE_Y
            "z" -> KeyEvent.KEYCODE_Z
            "0" -> KeyEvent.KEYCODE_0
            "1" -> KeyEvent.KEYCODE_1
            "2" -> KeyEvent.KEYCODE_2
            "3" -> KeyEvent.KEYCODE_3
            "4" -> KeyEvent.KEYCODE_4
            "5" -> KeyEvent.KEYCODE_5
            "6" -> KeyEvent.KEYCODE_6
            "7" -> KeyEvent.KEYCODE_7
            "8" -> KeyEvent.KEYCODE_8
            "9" -> KeyEvent.KEYCODE_9
            "f1" -> KeyEvent.KEYCODE_F1
            "f2" -> KeyEvent.KEYCODE_F2
            "f3" -> KeyEvent.KEYCODE_F3
            "f4" -> KeyEvent.KEYCODE_F4
            "f5" -> KeyEvent.KEYCODE_F5
            "f6" -> KeyEvent.KEYCODE_F6
            "f7" -> KeyEvent.KEYCODE_F7
            "f8" -> KeyEvent.KEYCODE_F8
            "f9" -> KeyEvent.KEYCODE_F9
            "f10" -> KeyEvent.KEYCODE_F10
            "f11" -> KeyEvent.KEYCODE_F11
            "f12" -> KeyEvent.KEYCODE_F12
            "shift" -> KeyEvent.KEYCODE_SHIFT_LEFT
            "ctrl", "control" -> KeyEvent.KEYCODE_CTRL_LEFT
            "alt" -> KeyEvent.KEYCODE_ALT_LEFT
            "meta", "cmd", "win" -> KeyEvent.KEYCODE_META_LEFT
            "comma" -> KeyEvent.KEYCODE_COMMA
            "period", "dot" -> KeyEvent.KEYCODE_PERIOD
            "slash" -> KeyEvent.KEYCODE_SLASH
            "backslash" -> KeyEvent.KEYCODE_BACKSLASH
            "minus" -> KeyEvent.KEYCODE_MINUS
            "equals" -> KeyEvent.KEYCODE_EQUALS
            "left_bracket" -> KeyEvent.KEYCODE_LEFT_BRACKET
            "right_bracket" -> KeyEvent.KEYCODE_RIGHT_BRACKET
            "semicolon" -> KeyEvent.KEYCODE_SEMICOLON
            "apostrophe" -> KeyEvent.KEYCODE_APOSTROPHE
            "grave" -> KeyEvent.KEYCODE_GRAVE
            "plus" -> KeyEvent.KEYCODE_PLUS
            "volume_up" -> KeyEvent.KEYCODE_VOLUME_UP
            "volume_down" -> KeyEvent.KEYCODE_VOLUME_DOWN
            "mute" -> KeyEvent.KEYCODE_MUTE
            "media_play_pause" -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
            "media_next" -> KeyEvent.KEYCODE_MEDIA_NEXT
            "media_previous" -> KeyEvent.KEYCODE_MEDIA_PREVIOUS
            "search" -> KeyEvent.KEYCODE_SEARCH
            else -> null
        }
    }

    override fun onStartInputView(info: android.view.inputmethod.EditorInfo?, restarting: Boolean) {
        super.onStartInputView(info, restarting)
        instance = this
    }

    override fun onStartInput(info: android.view.inputmethod.EditorInfo?, restarting: Boolean) {
        super.onStartInput(info, restarting)
        instance = this
    }

    override fun onFinishInput() {
        if (instance === this) instance = null
        super.onFinishInput()
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }
}
