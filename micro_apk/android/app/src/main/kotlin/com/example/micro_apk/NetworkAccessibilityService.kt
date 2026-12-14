package com.example.micro_apk

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Intent
import android.content.ClipData
import android.content.ClipboardManager
import android.app.ActivityOptions
import android.net.Uri
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import android.graphics.Path
import android.graphics.Bitmap
import android.view.Display
import java.io.File
import java.text.Normalizer
import android.graphics.Rect
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import io.flutter.plugin.common.EventChannel

class NetworkAccessibilityService : AccessibilityService() {
    // Um único executor possui o controle da interface; os outros papéis não tocam.
    private val agentCoordinator = NetworkAgentCoordinator()

    companion object {
        @Volatile private var active: NetworkAccessibilityService? = null
        fun isConnected(): Boolean = active != null

        @Volatile private var screenshotInProgress = false

        fun captureScreenshot(callback: (String?) -> Unit): Boolean {
            val service = active ?: return false
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
            synchronized(this) {
                if (screenshotInProgress) { callback(null); return true }
                screenshotInProgress = true
            }
            try {
                service.takeScreenshot(
                    Display.DEFAULT_DISPLAY,
                    service.mainExecutor,
                    object : AccessibilityService.TakeScreenshotCallback {
                        override fun onSuccess(screenshot: AccessibilityService.ScreenshotResult) {
                            Thread {
                                var hardwareBitmap: Bitmap? = null
                                var outputBitmap: Bitmap? = null
                                var path: String? = null
                                try {
                                    val buffer = screenshot.hardwareBuffer
                                    try {
                                        hardwareBitmap = Bitmap.wrapHardwareBuffer(buffer, screenshot.colorSpace)
                                        outputBitmap = hardwareBitmap?.copy(Bitmap.Config.ARGB_8888, false)
                                            ?: throw IllegalStateException("O Android não forneceu pixels utilizáveis.")
                                    } finally {
                                        buffer.close()
                                    }
                                    val file = File(service.cacheDir, "network_accessibility_screen_${System.currentTimeMillis()}.png")
                                    file.outputStream().use { stream ->
                                        if (!outputBitmap!!.compress(Bitmap.CompressFormat.PNG, 100, stream)) {
                                            throw IllegalStateException("Falha ao salvar a captura nativa.")
                                        }
                                    }
                                    path = file.absolutePath
                                } catch (_: Exception) {
                                    path = null
                                } finally {
                                    try { outputBitmap?.recycle() } catch (_: Exception) {}
                                    try { hardwareBitmap?.recycle() } catch (_: Exception) {}
                                }
                                service.mainHandler.post {
                                    screenshotInProgress = false
                                    callback(path)
                                }
                            }.start()
                        }

                        override fun onFailure(errorCode: Int) {
                            screenshotInProgress = false
                            callback(null)
                        }
                    }
                )
            } catch (_: Exception) {
                screenshotInProgress = false
                callback(null)
            }
            return true
        }
        @Volatile private var screenEventSink: EventChannel.EventSink? = null
        fun setScreenEventSink(sink: EventChannel.EventSink?) {
            screenEventSink = sink
            if (sink != null) active?.publishCurrentScreenState()
        }

        fun execute(action: String, args: Map<String, Any?>): Any {
            val service = active ?: throw IllegalStateException("Ative NETWORK - Controle do celular nas configurações de Acessibilidade.")
            return service.agentCoordinator.execute(action, args) { service.perform(action, args) }
        }

        fun openAppAndRead(packageName: String, callback: (String) -> Unit) {
            val service = active ?: run { callback("ERRO: Acessibilidade do NETWORK não está ativa."); return }
            service.agentCoordinator.execute("phone_open_app_and_read", mapOf("package" to packageName)) {
                service.openAppAndReadWindow(packageName, callback)
                true
            }
        }

        fun browserSearch(query: String, callback: (String) -> Unit) {
            val service = active ?: run { callback("ERRO: Acessibilidade do NETWORK não está ativa."); return }
            service.agentCoordinator.execute("phone_browser_search", mapOf("query" to query)) {
                service.openBrowserSearch(query, callback)
                true
            }
        }

        fun waitForText(query: String, callback: (Boolean) -> Unit, timeoutMs: Long = 3000L) {
            val service = active ?: throw IllegalStateException("Ative NETWORK - Controle do celular nas configurações de Acessibilidade.")
            service.waitForVisibleText(query, true, callback, timeoutMs)
        }

        fun waitForTextVisible(query: String, callback: (Boolean) -> Unit, timeoutMs: Long = 20000L) {
            val service = active ?: throw IllegalStateException("Ative NETWORK - Controle do celular nas configurações de Acessibilidade.")
            service.waitForVisibleText(query, false, callback, timeoutMs)
        }

        fun waitForInputFocus(callback: (Boolean) -> Unit, timeoutMs: Long = 3000L) {
            val service = active ?: throw IllegalStateException("Ative NETWORK - Controle do celular nas configurações de Acessibilidade.")
            service.waitForEditableFocus(callback, timeoutMs)
        }

        fun askGemini(prompt: String, callback: (String) -> Unit) {
            val service = active ?: run {
                callback("ERRO: Ative NETWORK - Controle do celular nas configurações de Acessibilidade.")
                return
            }
            service.beginGeminiRequest(prompt, callback)
        }

        fun cancelGeminiRequest(): Boolean = active?.cancelGeminiRequest() ?: false

        fun cancelPendingActions(): Boolean {
            return active?.cancelPendingActions() ?: false
        }
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        active = this
        if (screenEventSink != null) publishCurrentScreenState()
    }

    private data class PendingTextTap(
        val query: String,
        val callback: (Boolean) -> Unit,
        val timeout: Runnable,
        val tap: Boolean
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private var screenEventPending: Runnable? = null
    private var lastScreenSnapshot = ""
    private var screenEventSequence = 0L
    private data class PendingWindowRead(val packageName: String, val callback: (String) -> Unit, val timeout: Runnable, val requireContentChange: Boolean)
    @Volatile private var pendingWindowRead: PendingWindowRead? = null
    @Volatile private var pendingTextTap: PendingTextTap? = null
    private data class PendingInputFocus(val callback: (Boolean) -> Unit, val timeout: Runnable)
    @Volatile private var pendingInputFocus: PendingInputFocus? = null
    private data class PendingSamsungPopup(val packageName: String, val appLabel: String, var stage: Int, val timeout: Runnable)
    @Volatile private var pendingSamsungPopup: PendingSamsungPopup? = null
    private data class PendingGeminiRequest(
        val packageName: String, val prompt: String, val callback: (String) -> Unit,
        var stage: Int = 0, var sawGenerating: Boolean = false,
        var lastSnapshot: String = "", var stableEvents: Int = 0
    )
    @Volatile private var pendingGeminiRequest: PendingGeminiRequest? = null

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        if (event.eventType == AccessibilityEvent.TYPE_WINDOWS_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_SCROLLED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_TEXT_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_CLICKED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_SELECTED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUSED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUS_CLEARED ||
            event.eventType == AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_ANNOUNCEMENT) {
            scheduleScreenStateEvent(event.eventType, event.eventTime, event.packageName?.toString())
        }
        if (pendingWindowRead != null) resolvePendingWindowRead(event)
        if (pendingInputFocus != null) resolvePendingInputFocus()
        if (pendingSamsungPopup != null) advanceSamsungPopupAutomation()
        if (pendingGeminiRequest != null) processGeminiRequest(event)
        if (pendingTextTap == null) return
        if (event.eventType == AccessibilityEvent.TYPE_WINDOWS_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_SCROLLED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_FOCUSED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_TEXT_CHANGED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_CLICKED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_SELECTED ||
            event.eventType == AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED) {
            resolvePendingTextTap()
        }
    }

    private fun openAppAndReadWindow(packageName: String, callback: (String) -> Unit) {
        if (packageName.isBlank() || packageName.length > 200) { callback("ERRO: pacote inválido."); return }
        val currentPackage = rootInActiveWindow?.packageName?.toString()
        if (currentPackage == packageName) { callback("APP_JA_ATIVO\n${readScreen()}"); return }
        val launch = packageManager.getLaunchIntentForPackage(packageName)
        if (launch == null) { callback("ERRO: aplicativo não instalado ou sem atividade inicializável: $packageName"); return }
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        try {
            startActivity(launch)
            // Retorna assim que o Android aceita o despacho. A missão acompanha
            // os eventos da janela e não fica bloqueada pelo carregamento completo.
            callback("APP_LAUNCH_DISPATCHED: $packageName")
        } catch (error: Exception) {
            callback("ERRO AO ABRIR APLICATIVO: ${error.message}")
        }
    }
    private fun openBrowserSearch(query: String, callback: (String) -> Unit) {
        val value = query.trim()
        if (value.isEmpty() || value.length > 1000) { callback("ERRO: pesquisa vazia ou muito longa."); return }
        val uri = Uri.parse("https://www.google.com/search?q=${Uri.encode(value)}")
        val intent = Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val target = intent.resolveActivity(packageManager)?.packageName
        if (target.isNullOrBlank()) { callback("ERRO: nenhum navegador disponível para abrir a pesquisa."); return }
        try {
            startActivity(intent)
            callback("PESQUISA_DISPARADA: navegador acionado. Continue pela tela assim que os elementos necessários surgirem nos eventos de Acessibilidade.")
        } catch (error: Exception) {
            cancelPendingWindowRead("ERRO AO ABRIR PESQUISA NO NAVEGADOR: ${error.message}")
        }
    }

    private fun waitForPackageWindow(packageName: String, callback: (String) -> Unit, requireContentChange: Boolean = false) {
        if (pendingWindowRead != null) { callback("ERRO: já existe uma abertura de aplicativo aguardando a tela."); return }
        lateinit var timeout: Runnable
        timeout = Runnable {
            val pending = pendingWindowRead
            if (pending != null && pending.callback === callback) {
                pendingWindowRead = null
                pending.callback("APP_NAO_DISPONIBILIZOU_JANELA: o Android não enviou uma janela acessível para o aplicativo dentro do prazo de segurança.\n${readScreen()}")
            }
        }
        pendingWindowRead = PendingWindowRead(packageName, callback, timeout, requireContentChange)
        // Sem timeout artificial: aguarda o evento real da janela, até o usuário cancelar.
    }

    private fun resolvePendingWindowRead(event: AccessibilityEvent? = null): Boolean {
        val pending = pendingWindowRead ?: return false
        if (pending.requireContentChange && event?.eventType != AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED) return false
        val root = rootInActiveWindow ?: return false
        if (root.packageName?.toString() != pending.packageName) return false
        pendingWindowRead = null
        mainHandler.removeCallbacks(pending.timeout)
        pending.callback("APP_ABERTO_TELA_DETECTADA\n${readScreen()}")
        return true
    }

    private fun cancelPendingWindowRead(message: String) {
        val pending = pendingWindowRead ?: return
        pendingWindowRead = null
        mainHandler.removeCallbacks(pending.timeout)
        pending.callback(message)
    }

    private fun waitForVisibleText(query: String, tap: Boolean, callback: (Boolean) -> Unit, timeoutMs: Long = 20000L) {
        val target = query.trim()
        if (target.isEmpty() || target.length > 300) {
            callback(false)
            return
        }
        // Esta ferramenta é uma consulta/ação imediata, não uma espera bloqueante.
        // Se o elemento ainda não existe, devolve false; o agente só tenta de novo
        // após receber um evento real de Acessibilidade ou executar outra etapa útil.
        val root = rootInActiveWindow
        if (root == null) {
            callback(false)
            return
        }
        val matched = agentCoordinator.execute("phone_wait_for_text", mapOf("text" to target)) {
            if (tap) tapTextInRoot(root, target) else hasVisibleTextInRoot(root, target)
        } as? Boolean ?: false
        callback(matched)
    }

    private fun beginGeminiRequest(prompt: String, callback: (String) -> Unit) {
        val value = prompt.trim()
        if (value.isEmpty() || value.length > 90000) {
            callback("ERRO: prompt vazio ou grande demais para enviar ao Gemini.")
            return
        }
        if (pendingGeminiRequest != null) {
            callback("ERRO: já existe uma solicitação ao Gemini em andamento.")
            return
        }
        // Use o Gemini Apps pelo site, com a sessão Google do navegador do usuário.
        // Não abre o aplicativo Gemini e não utiliza Gemini Developer API/chave.
        val chromePackage = "com.android.chrome"
        val page = Uri.parse("https://gemini.google.com/app")
        val launch = Intent(Intent.ACTION_VIEW, page).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
        val target = if (packageManager.getLaunchIntentForPackage(chromePackage) != null) {
            chromePackage
        } else {
            launch.resolveActivity(packageManager)?.packageName
        }
        if (target.isNullOrBlank()) {
            callback("ERRO: não foi encontrado um navegador compatível para abrir o Gemini Web.")
            return
        }
        launch.setPackage(target)
        val request = PendingGeminiRequest(target, value, callback)
        pendingGeminiRequest = request
        try {
            startActivity(launch)
        } catch (error: Exception) {
            pendingGeminiRequest = null
            callback("ERRO: não foi possível abrir o Gemini Web: ${error.message}")
        }
    }

    private fun cancelGeminiRequest(): Boolean {
        val request = pendingGeminiRequest ?: return false
        pendingGeminiRequest = null
        request.callback("ERRO: solicitação ao Gemini interrompida pelo usuário.")
        return true
    }

    private fun processGeminiRequest(event: AccessibilityEvent) {
        val request = pendingGeminiRequest ?: return
        if (event.packageName?.toString() != request.packageName) return
        val root = try { rootInActiveWindow } catch (_: Exception) { null } ?: return
        if (root.packageName?.toString() != request.packageName) return

        fun findEditable(node: AccessibilityNodeInfo, depth: Int = 0): AccessibilityNodeInfo? {
            if (depth > 24) return null
            if (node.isVisibleToUser && node.isEnabled && node.isEditable) return node
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                findEditable(child, depth + 1)?.let { return it }
            }
            return null
        }
        fun findAction(node: AccessibilityNodeInfo, pattern: Regex, depth: Int = 0): AccessibilityNodeInfo? {
            if (depth > 24) return null
            val label = listOf(node.text?.toString().orEmpty(), node.contentDescription?.toString().orEmpty())
                .joinToString(" ").lowercase()
            if (label.isNotBlank() && pattern.containsMatchIn(label)) {
                var current: AccessibilityNodeInfo? = node
                var hops = 0
                while (current != null && hops++ < 8) {
                    if (current.isVisibleToUser && current.isEnabled && current.isClickable) return current
                    current = current.parent
                }
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                findAction(child, pattern, depth + 1)?.let { return it }
            }
            return null
        }
        fun collectText(node: AccessibilityNodeInfo, out: MutableList<String>, depth: Int = 0) {
            if (depth > 28 || out.size >= 240) return
            if (!node.isEditable && node.isVisibleToUser) {
                val text = node.text?.toString()?.trim().orEmpty()
                val description = node.contentDescription?.toString()?.trim().orEmpty()
                if (text.length > 1) out.add(text)
                if (description.length > 2 && description != text) out.add(description)
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                collectText(child, out, depth + 1)
            }
        }

        when (request.stage) {
            0 -> {
                val input = findEditable(root) ?: return
                val args = Bundle().apply {
                    putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, request.prompt)
                }
                if (!input.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) {
                    pendingGeminiRequest = null
                    request.callback("ERRO: o campo de mensagem do Gemini não aceitou o texto pela Acessibilidade.")
                    return
                }
                request.stage = 1
            }
            1 -> {
                val send = findAction(root, Regex("\\b(send|enviar|submit|mandar)\\b", RegexOption.IGNORE_CASE))
                if (send != null && send.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                    request.stage = 2
                }
            }
            2 -> {
                val texts = mutableListOf<String>()
                collectText(root, texts)
                val snapshot = texts.joinToString("\n")
                val generating = findAction(root, Regex("\\b(stop|parar|interromper|cancelar resposta|stop generating)\\b", RegexOption.IGNORE_CASE)) != null
                if (generating) request.sawGenerating = true
                if (snapshot == request.lastSnapshot) request.stableEvents++ else {
                    request.lastSnapshot = snapshot
                    request.stableEvents = 0
                }
                val promptNeedle = request.prompt.take(72)
                val promptIndex = texts.indexOfLast { it.contains(promptNeedle) }
                val answerParts = if (promptIndex >= 0) texts.drop(promptIndex + 1) else texts.filter { it.length > 24 }
                val answer = answerParts
                    .filterNot { it.equals("copiar", true) || it.equals("compartilhar", true) || it.equals("editar", true) }
                    .takeLast(12).joinToString("\n").trim()
                val finished = !generating && answer.length >= 12 &&
                    ((request.sawGenerating && request.stableEvents >= 1) ||
                     (!request.sawGenerating && request.stableEvents >= 3))
                if (finished) {
                    pendingGeminiRequest = null
                    request.callback(answer)
                    mainHandler.post {
                        val networkApp = packageManager.getLaunchIntentForPackage(this@NetworkAccessibilityService.packageName)
                        if (networkApp != null) {
                            networkApp.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                            try { startActivity(networkApp) } catch (_: Exception) {}
                        }
                    }
                }
            }
        }
    }

    private fun cancelPendingActions(): Boolean {
        var cancelled = cancelGeminiRequest()
        if (pendingWindowRead != null) {
            cancelPendingWindowRead("EXECUÇÃO INTERROMPIDA PELO USUÁRIO")
            cancelled = true
        }
        val pending = pendingTextTap
        if (pending != null) {
            pendingTextTap = null
            mainHandler.removeCallbacks(pending.timeout)
            pending.callback(false)
            cancelled = true
        }
        val focus = pendingInputFocus
        if (focus != null) {
            pendingInputFocus = null
            mainHandler.removeCallbacks(focus.timeout)
            focus.callback(false)
            cancelled = true
        }
        return cancelled
    }


    private fun waitForEditableFocus(callback: (Boolean) -> Unit, timeoutMs: Long = 3000L) {
        // Tenta focar imediatamente. Não prende a missão esperando o campo aparecer.
        if (hasFocusedEditable()) { callback(true); return }
        focusInput()
        callback(hasFocusedEditable())
    }

    private fun resolvePendingInputFocus(): Boolean {
        val pending = pendingInputFocus ?: return false
        val focused = agentCoordinator.execute("phone_focus_input", emptyMap()) {
            if (!hasFocusedEditable()) focusInput()
            hasFocusedEditable()
        } as? Boolean ?: false
        if (!focused) return false
        pendingInputFocus = null
        mainHandler.removeCallbacks(pending.timeout)
        pending.callback(true)
        return true
    }

    private fun hasFocusedEditable(): Boolean {
        val root = rootInActiveWindow ?: return false
        return root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.isEditable == true
    }

    private fun normalizedUiText(value: String): String =
        Normalizer.normalize(value, Normalizer.Form.NFD)
            .replace("\\p{Mn}+".toRegex(), "")
            .lowercase()
            .replace(Regex("[^a-z0-9@]+"), " ")
            .trim()

    private fun matchesWaitTarget(node: AccessibilityNodeInfo, targets: List<String>): Boolean {
        val text = node.text?.toString().orEmpty()
        val description = node.contentDescription?.toString().orEmpty()
        val hint = if (Build.VERSION.SDK_INT >= 26) node.hintText?.toString().orEmpty() else ""
        val placeholderText = if (node.isEditable &&
            Regex("\\b(nome|telefone|numero|pesquisar|buscar|search|digite|escreva|mensagem|message)\\b", RegexOption.IGNORE_CASE).containsMatchIn(text)) text else ""
        // Never match text the user already typed into an editable control.
        val label = normalizedUiText(listOf(
            if (node.isEditable) placeholderText else text, description, hint
        ).filter { it.isNotBlank() }.joinToString(" "))
        if (label.isBlank()) return false
        if (targets.any { target ->
                val normalized = normalizedUiText(target)
                normalized.isNotBlank() && label.contains(normalized)
            }) return true

        // Apps often change placeholder wording between versions/languages.
        // Match the *kind of control* for generic search/message waits instead
        // of timing out because the exact placeholder changed.
        val query = normalizedUiText(targets.joinToString(" "))
        if (node.isEditable && (hint.isNotBlank() || text.isBlank() ||
                Regex("\\b(nome|telefone|numero|pesquisar|buscar|search|digite|escreva|mensagem|message)\\b").containsMatchIn(label))) {
            val searchIntent = Regex("\\b(pesquisar|buscar|search|nome|telefone|numero)\\b").containsMatchIn(query)
            val messageIntent = Regex("\\b(mensagem|message|escreva)\\b").containsMatchIn(query)
            if (searchIntent && Regex("\\b(pesquisar|buscar|search|nome|telefone|numero|email)\\b|@").containsMatchIn(label)) return true
            if (messageIntent && Regex("\\b(mensagem|message|digite|escreva)\\b").containsMatchIn(label)) return true
        }
        return false
    }

    private fun hasVisibleTextInRoot(root: AccessibilityNodeInfo, query: String): Boolean {
        val targets = query.split('|').map { it.trim() }.filter { it.isNotEmpty() }
        if (targets.isEmpty()) return false
        fun find(node: AccessibilityNodeInfo, depth: Int): Boolean {
            if (depth > 24) return false
            if (node.isVisibleToUser && matchesWaitTarget(node, targets)) return true
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                if (find(child, depth + 1)) return true
            }
            return false
        }
        return find(root, 0)
    }

    private fun resolvePendingTextTap(): Boolean {
        val pending = pendingTextTap ?: return false
        val root = rootInActiveWindow ?: return false
        // O clique que nasce de um evento assíncrono também passa pelo único Executor.
        val matched = agentCoordinator.execute("phone_wait_for_text", mapOf("text" to pending.query)) {
            if (pending.tap) tapTextInRoot(root, pending.query)
            else hasVisibleTextInRoot(root, pending.query)
        } as? Boolean ?: false
        if (matched) {
            pendingTextTap = null
            mainHandler.removeCallbacks(pending.timeout)
            pending.callback(true)
        }
        return matched
    }

    override fun onInterrupt() {
        cancelPendingWindowRead("ERRO: serviço de Acessibilidade foi interrompido.")
        val pending = pendingTextTap
        pendingTextTap = null
        if (pending != null) {
            mainHandler.removeCallbacks(pending.timeout)
            pending.callback(false)
        }
        val focus = pendingInputFocus
        pendingInputFocus = null
        if (focus != null) {
            mainHandler.removeCallbacks(focus.timeout)
            focus.callback(false)
        }
    }

    override fun onDestroy() {
        cancelPendingWindowRead("ERRO: serviço de Acessibilidade foi encerrado.")
        val pending = pendingTextTap
        pendingTextTap = null
        if (pending != null) {
            mainHandler.removeCallbacks(pending.timeout)
            pending.callback(false)
        }
        val focus = pendingInputFocus
        pendingInputFocus = null
        if (focus != null) {
            mainHandler.removeCallbacks(focus.timeout)
            focus.callback(false)
        }
        if (active === this) active = null
        super.onDestroy()
    }

    private fun number(args: Map<String, Any?>, key: String, fallback: Float = 0f): Float =
        (args[key] as? Number)?.toFloat() ?: fallback

    private fun gesture(x1: Float, y1: Float, x2: Float, y2: Float, duration: Long): Boolean {
        return gesturePath(listOf(x1 to y1, x2 to y2), duration)
    }

    private fun gesturePath(points: List<Pair<Float, Float>>, duration: Long): Boolean {
        require(points.size >= 2) { "Um gesto precisa de pelo menos dois pontos." }
        require(points.size <= 100) { "O caminho do gesto excede 100 pontos." }
        val metrics = resources.displayMetrics
        require(points.all { (x, y) -> x >= 0f && y >= 0f && x < metrics.widthPixels && y < metrics.heightPixels }) {
            "O gesto contém coordenadas fora da tela."
        }
        val path = Path().apply {
            moveTo(points.first().first, points.first().second)
            points.drop(1).forEach { (x, y) -> lineTo(x, y) }
            if (points.distinct().size == 1) lineTo(points.first().first + 0.1f, points.first().second + 0.1f)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, duration.coerceIn(50, 10000))
        return dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), object : AccessibilityService.GestureResultCallback() {
            override fun onCompleted(gestureDescription: GestureDescription?) { super.onCompleted(gestureDescription) }
            override fun onCancelled(gestureDescription: GestureDescription?) { super.onCancelled(gestureDescription) }
        }, mainHandler)
    }

    private fun doubleTap(x: Float, y: Float): Boolean {
        val metrics = resources.displayMetrics
        require(x >= 0f && y >= 0f && x < metrics.widthPixels && y < metrics.heightPixels) { "Toque fora da tela." }
        fun tapPath() = Path().apply { moveTo(x, y); lineTo(x + 0.1f, y + 0.1f) }
        val builder = GestureDescription.Builder()
        builder.addStroke(GestureDescription.StrokeDescription(tapPath(), 0, 70))
        builder.addStroke(GestureDescription.StrokeDescription(tapPath(), 180, 70))
        return dispatchGesture(builder.build(), null, mainHandler)
    }

    private fun perform(action: String, args: Map<String, Any?>): Any {
        return when (action) {
            "phone_agent_status" -> agentCoordinator.snapshot()
            "phone_screen_read" -> readScreen()
            "phone_ui_index" -> UiIndex(rootInActiveWindow).summary()
            "phone_execute_batch" -> { if (!featureFlag("FF_BATCH")) throw IllegalStateException("FF_BATCH está desligada."); executeBatch(args) }
            "phone_set_perf_flags" -> setPerformanceFlags(args)
            "phone_list_apps" -> listApps()
            "phone_tap" -> gesture(number(args, "x"), number(args, "y"), number(args, "x"), number(args, "y"), 90)
            "phone_double_tap" -> doubleTap(number(args, "x"), number(args, "y"))
            "phone_tap_text" -> tapText(args["text"]?.toString() ?: "")
            "phone_scroll" -> scroll(args["direction"]?.toString() ?: "down")
            "phone_long_press" -> {
                val x = number(args, "x")
                val y = number(args, "y")
                gesture(x, y, x, y, (args["duration"] as? Number)?.toLong() ?: 900L)
            }
            "phone_swipe", "phone_drag" -> {
                val duration = (args["duration"] as? Number)?.toLong() ?: if (action == "phone_drag") 700L else 350L
                val rawPoints = args["points"] as? List<*>
                if (rawPoints != null) {
                    val points = rawPoints.map { point ->
                        val pair = point as? List<*> ?: throw IllegalArgumentException("Cada ponto deve conter x e y.")
                        require(pair.size >= 2 && pair[0] is Number && pair[1] is Number) { "Ponto inválido no caminho do gesto." }
                        (pair[0] as Number).toFloat() to (pair[1] as Number).toFloat()
                    }
                    gesturePath(points, duration)
                } else gesture(
                    number(args, "x1"), number(args, "y1"),
                    number(args, "x2"), number(args, "y2"), duration
                )
            }
            "phone_edit_action" -> editFocusedText(args["operation"]?.toString() ?: "")
            "phone_key" -> pressKey(args["key"]?.toString() ?: "")
            "phone_focus_input" -> focusInput()
            "phone_type_text" -> typeText(args["text"]?.toString() ?: "")
            "phone_press_back" -> performGlobalAction(GLOBAL_ACTION_BACK)
            "phone_home" -> performGlobalAction(GLOBAL_ACTION_HOME)
            "phone_recents" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
            "phone_notifications" -> performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)
            "phone_quick_settings" -> performGlobalAction(GLOBAL_ACTION_QUICK_SETTINGS)
            "phone_power_dialog" -> performGlobalAction(GLOBAL_ACTION_POWER_DIALOG)
            "phone_lock_screen" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN) else false
            "phone_take_screenshot" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) performGlobalAction(GLOBAL_ACTION_TAKE_SCREENSHOT) else false
            "phone_split_screen" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) performGlobalAction(GLOBAL_ACTION_TOGGLE_SPLIT_SCREEN) else false
            "phone_open_app" -> openApp(args["package"]?.toString() ?: "")
            "phone_open_app_window" -> openAppWindow(args["package"]?.toString() ?: "")
            "phone_window_capabilities" -> windowCapabilities()
            "phone_window_list" -> listAppWindows()
            "phone_window_read" -> readAppWindow(args["package"]?.toString() ?: "", (args["window_id"] as? Number)?.toInt())
            "phone_window_tap_text" -> tapAppWindowText(args["package"]?.toString() ?: "", args["text"]?.toString() ?: "", (args["window_id"] as? Number)?.toInt())
            "phone_window_type_text" -> typeAppWindowText(args["package"]?.toString() ?: "", args["text"]?.toString() ?: "", (args["window_id"] as? Number)?.toInt())
            "phone_window_scroll" -> scrollAppWindow(args["package"]?.toString() ?: "", args["direction"]?.toString() ?: "down", (args["window_id"] as? Number)?.toInt())
            else -> throw IllegalArgumentException("Ação de celular desconhecida: $action")
        }
    }

    private fun listApps(): String {
        val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val apps = packageManager.queryIntentActivities(intent, 0)
            .map { it.activityInfo.applicationInfo to it.activityInfo.packageName }
            .distinctBy { it.second }
            .sortedBy { it.first.loadLabel(packageManager).toString().lowercase() }
        return apps.take(250).joinToString("\n") { (info, packageName) ->
            "${info.loadLabel(packageManager)} | $packageName"
        }.ifEmpty { "Nenhum aplicativo inicializável foi encontrado." }
    }

    private fun publishCurrentScreenState() {
        mainHandler.post {
            // A new Flutter listener needs the current screen even if it has not changed.
            lastScreenSnapshot = ""
            scheduleScreenStateEvent(AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED)
        }
    }

    private fun scheduleScreenStateEvent(eventType: Int, sourceEventTime: Long = 0L, sourcePackage: String? = null) {
        if (screenEventSink == null) return
        screenEventPending?.let { mainHandler.removeCallbacks(it) }
        val task = Runnable {
            screenEventPending = null
            val snapshotStartedAt = SystemClock.elapsedRealtimeNanos()
            val root = rootInActiveWindow ?: return@Runnable
            val snapshot = readScreen()
            val windowSnapshot = appWindowSummaries()
            val combinedSnapshot = "EVENT_TYPE:$eventType SOURCE:$sourcePackage\n" + snapshot + "\nWINDOWS:" + windowSnapshot.toString()
            if (combinedSnapshot == lastScreenSnapshot) return@Runnable
            lastScreenSnapshot = combinedSnapshot
            screenEventSequence += 1
            screenEventSink?.success(mapOf(
                "sequence" to screenEventSequence,
                "event_type" to eventType,
                "event_source_package" to (sourcePackage ?: ""),
                "eventAgeMs" to if (sourceEventTime > 0L) (SystemClock.uptimeMillis() - sourceEventTime).coerceAtLeast(0L) else 0L,
                "snapshotBuildMs" to ((SystemClock.elapsedRealtimeNanos() - snapshotStartedAt).coerceAtLeast(0L) / 1_000_000.0),
                "package" to (root.packageName?.toString() ?: ""),
                "screen" to snapshot,
                "windows" to windowSnapshot
            ))
        }
        screenEventPending = task
        // Coalesce events already queued on the main thread, but do not add a fixed 16ms wait.
        // The first useful accessibility snapshot is forwarded on the next main-loop turn.
        mainHandler.post(task)
    }

    private fun featureFlag(name: String): Boolean =
        getSharedPreferences("network_perf_flags", MODE_PRIVATE).getBoolean(name, false)

    private fun readScreen(): String {
        if (!featureFlag("FF_INDEX")) return readScreenLegacy()
        val root = rootInActiveWindow ?: return "A janela atual não disponibilizou elementos para acessibilidade.\nNODE_COUNT_RAW: 0\nNODE_COUNT_FILTERED: 0"
        return UiIndex(root).summary()
    }

    private fun readScreenLegacy(): String {
        val root = rootInActiveWindow ?: return "A janela atual não disponibilizou elementos para acessibilidade."
        val output = StringBuilder()
        output.append("APP: ").append(root.packageName ?: "desconhecido").append('\n')
        var count = 0
        fun walk(node: AccessibilityNodeInfo, depth: Int) {
            if (count >= 120 || depth > 18) return
            val text = node.text?.toString()?.trim().orEmpty()
            val description = node.contentDescription?.toString()?.trim().orEmpty()
            val bounds = Rect()
            node.getBoundsInScreen(bounds)
            if ((text.isNotEmpty() || description.isNotEmpty() || node.isClickable || node.isEditable || node.isScrollable) && !bounds.isEmpty) {
                output.append("ELEMENTO ").append(count + 1)
                    .append(" texto=").append(text.take(240))
                    .append(" descrição=").append(description.take(160))
                    .append(" classe=").append(node.className ?: "")
                    .append(" hint=").append(if (Build.VERSION.SDK_INT >= 26) node.hintText?.toString()?.take(120).orEmpty() else "")
                    .append(" id=").append(node.viewIdResourceName?.take(120).orEmpty())
                    .append(" bounds=").append(bounds.left).append(',').append(bounds.top)
                    .append(',').append(bounds.right).append(',').append(bounds.bottom)
                     .append(" clicável=").append(node.isClickable)
                    .append(" rolável=").append(node.isScrollable)
                    .append(" editável=").append(node.isEditable)
                    .append('\n')
                count++
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                walk(child, depth + 1)
            }
        }
        walk(root, 0)
        if (count == 0) output.append("Nenhum texto/elemento acessível exposto pelo app atual.")
        return output.toString().take(16000)
    }


    private fun setPerformanceFlags(args: Map<String, Any?>): Map<String, Any?> {
        val prefs = getSharedPreferences("network_perf_flags", MODE_PRIVATE)
        val editor = prefs.edit()
        listOf("FF_INDEX", "FF_BATCH").forEach { key ->
            (args[key] as? Boolean)?.let { editor.putBoolean(key, it) }
        }
        editor.apply()
        return mapOf("FF_INDEX" to prefs.getBoolean("FF_INDEX", false), "FF_BATCH" to prefs.getBoolean("FF_BATCH", false))
    }

    // Lotes pequenos executados na thread do AccessibilityService.
    // Cada passo reconstrói o índice e resolve o seletor contra a árvore viva.
    private fun executeBatch(args: Map<String, Any?>): Map<String, Any?> {
        val steps = args["steps"] as? List<*> ?: throw IllegalArgumentException("steps precisa ser uma lista.")
        require(steps.isNotEmpty() && steps.size <= 6) { "O lote deve conter de 1 a 6 passos." }
        val completed = mutableListOf<String>()
        for ((position, raw) in steps.withIndex()) {
            val step = raw as? Map<*, *> ?: return mapOf("ok" to false, "step" to position, "reason" to "invalid_step", "completed" to completed)
            val current = UiIndex(rootInActiveWindow)
            if (!UiAssert.all(current, parseAssertions(step["before"]))) return mapOf("ok" to false, "step" to position, "reason" to "before_assertion", "completed" to completed, "package" to current.packageName)
            val action = step["action"] as? Map<*, *> ?: return mapOf("ok" to false, "step" to position, "reason" to "invalid_action", "completed" to completed)
            if (!performIndexedAction(action)) return mapOf("ok" to false, "step" to position, "reason" to "perform_failed_or_ambiguous", "completed" to completed)
            val after = parseAssertions(step["after"])
            if (after.isNotEmpty() && !UiAssert.all(UiIndex(rootInActiveWindow), after)) return mapOf("ok" to false, "step" to position, "reason" to "after_assertion", "completed" to completed)
            completed += (step["label"] as? String)?.take(100) ?: "step_$position"
        }
        return mapOf("ok" to true, "completed" to completed, "package" to rootInActiveWindow?.packageName?.toString())
    }

    private fun parseSelector(raw: Any?): UiSelector {
        val m = raw as? Map<*, *> ?: throw IllegalArgumentException("selector inválido.")
        return UiSelector(
            cls = m["cls"] as? String ?: "",
            rid = m["rid"] as? String,
            label = m["label"] as? String,
            bounds = Rect((m["left"] as? Number)?.toInt() ?: 0, (m["top"] as? Number)?.toInt() ?: 0, (m["right"] as? Number)?.toInt() ?: 0, (m["bottom"] as? Number)?.toInt() ?: 0)
        )
    }

    private fun parseAssertions(raw: Any?): List<UiAssertion> {
        val list = raw as? List<*> ?: return emptyList()
        return list.map { item ->
            val m = item as? Map<*, *> ?: throw IllegalArgumentException("assertion inválida.")
            when (m["kind"] as? String) {
                "pkg" -> UiAssertion.PackageIs(m["value"]?.toString().orEmpty())
                "text" -> UiAssertion.TextContains(m["value"]?.toString().orEmpty())
                "editable" -> UiAssertion.EditableExists(m["value"] as? Boolean ?: false)
                "exists" -> UiAssertion.ElementExists(parseSelector(m["selector"]))
                "absent" -> UiAssertion.ElementAbsent(parseSelector(m["selector"]))
                else -> throw IllegalArgumentException("Tipo de asserção desconhecido.")
            }
        }
    }

    private fun performIndexedAction(action: Map<*, *>): Boolean {
        return when (action["type"] as? String) {
            "back" -> performGlobalAction(GLOBAL_ACTION_BACK)
            "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
            "open" -> {
                val pkg = action["package"] as? String ?: return false
                val launch = packageManager.getLaunchIntentForPackage(pkg) ?: return false
                launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                startActivity(launch)
                true
            }
            "tap", "type", "scroll" -> {
                val selector = parseSelector(action["selector"])
                val root = rootInActiveWindow ?: return false
                val (element, ambiguity) = UiIndex(root).resolve(selector)
                if (element == null || ambiguity != 1) return false
                val node = findIndexedNode(root, element) ?: return false
                when (action["type"] as String) {
                    "tap" -> {
                        var target: AccessibilityNodeInfo? = node
                        var depth = 0
                        while (target != null && depth++ < 12 && !target.isClickable) target = target.parent
                        target?.takeIf { it.isEnabled && it.isVisibleToUser }?.performAction(AccessibilityNodeInfo.ACTION_CLICK) ?: false
                    }
                    "type" -> {
                        if (!node.isEditable || !node.isEnabled || !node.isVisibleToUser) return false
                        val value = action["value"]?.toString() ?: ""
                        require(value.length <= 5000) { "Texto excede 5000 caracteres." }
                        node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
                        node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value) })
                    }
                    else -> {
                        if (!node.isScrollable) return false
                        val forward = (action["direction"] as? String ?: "down").lowercase() in listOf("down", "forward")
                        node.performAction(if (forward) AccessibilityNodeInfo.ACTION_SCROLL_FORWARD else AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD)
                    }
                }
            }
            else -> false
        }
    }

    private fun findIndexedNode(root: AccessibilityNodeInfo, element: UiElement, depth: Int = 0): AccessibilityNodeInfo? {
        if (depth > 6) return null
        val bounds = Rect().also { root.getBoundsInScreen(it) }
        val rid = root.viewIdResourceName?.substringAfterLast('/')
        val label = root.text?.toString()?.trim()?.takeIf { it.isNotEmpty() } ?: root.contentDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() }
        if (bounds == element.bounds && root.className?.toString().orEmpty() == element.cls && (element.rid == null || rid == element.rid) && (element.label == null || label == element.label)) return root
        for (i in 0 until root.childCount) {
            val child = root.getChild(i) ?: continue
            findIndexedNode(child, element, depth + 1)?.let { return it }
        }
        return null
    }
    private fun scroll(direction: String): Boolean {
        val forward = when (direction.lowercase()) {
            "down", "forward" -> true
            "up", "backward" -> false
            else -> throw IllegalArgumentException("Direção de rolagem deve ser up ou down.")
        }
        val root = rootInActiveWindow ?: return false
        val candidates = mutableListOf<Pair<AccessibilityNodeInfo, Rect>>()
        fun collect(node: AccessibilityNodeInfo, depth: Int) {
            if (depth > 24) return
            if (node.isScrollable) {
                val bounds = Rect()
                node.getBoundsInScreen(bounds)
                if (!bounds.isEmpty) candidates += node to bounds
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                collect(child, depth + 1)
            }
        }
        collect(root, 0)
        // Para comandos cima/baixo, não selecione carrosséis/faixas horizontais
        // (ex.: filtros do WhatsApp). Prefira a lista vertical principal.
        val verticalCandidates = candidates.filter { (_, bounds) ->
            bounds.height() > bounds.width() * 0.35f
        }.sortedByDescending { it.second.height().toLong() * it.second.width().toLong() }
        for ((node, _) in verticalCandidates) {
            val action = if (forward) AccessibilityNodeInfo.ACTION_SCROLL_FORWARD
                else AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD
            if (node.refresh() && node.isVisibleToUser && node.isEnabled &&
                node.performAction(action)) return true
        }
        val bounds = verticalCandidates.firstOrNull()?.second
            ?: Rect().also { root.getBoundsInScreen(it) }
        if (bounds.isEmpty) return false
        val x = bounds.exactCenterX()
        val startY = if (forward) bounds.bottom - bounds.height() * 0.2f else bounds.top + bounds.height() * 0.2f
        val endY = if (forward) bounds.top + bounds.height() * 0.2f else bounds.bottom - bounds.height() * 0.2f
        return gesture(x, startY, x, endY, 420)
    }

    private fun tapText(query: String): Boolean {
        val target = query.trim()
        if (target.isEmpty() || target.length > 300) {
            throw IllegalArgumentException("Texto-alvo vazio ou acima de 300 caracteres.")
        }
        val root = rootInActiveWindow ?: return false
        return tapTextInRoot(root, target)
    }

    private fun tapTextInRoot(root: AccessibilityNodeInfo, target: String, allowScreenGesture: Boolean = true): Boolean {
        val targets = target.split('|').map { it.trim() }.filter { it.isNotEmpty() }
        if (targets.isEmpty()) return false

        data class TapCandidate(
            val matchNode: AccessibilityNodeInfo,
            val actionNode: AccessibilityNodeInfo?,
            val exact: Boolean,
            val confidence: Int
        )

        fun nearestClickable(node: AccessibilityNodeInfo): AccessibilityNodeInfo? {
            var current: AccessibilityNodeInfo? = node
            var depth = 0
            while (current != null && depth++ <= 24) {
                if (current.isVisibleToUser && current.isEnabled && current.isClickable) return current
                current = current.parent
            }
            return null
        }

        fun identity(node: AccessibilityNodeInfo): String {
            val bounds = Rect()
            node.getBoundsInScreen(bounds)
            return listOf(
                node.windowId.toString(),
                node.viewIdResourceName.orEmpty(),
                node.className?.toString().orEmpty(),
                bounds.flattenToString()
            ).joinToString("|")
        }

        // Several accessibility nodes can expose the same label for one button.
        // Collapse them by their actual clickable ancestor before deciding ambiguity.
        val candidatesByAction = linkedMapOf<String, TapCandidate>()
        fun collect(node: AccessibilityNodeInfo, depth: Int) {
            if (depth > 24) return
            val rawText = node.text?.toString().orEmpty()
            val description = node.contentDescription?.toString().orEmpty()
            val hint = if (Build.VERSION.SDK_INT >= 26) node.hintText?.toString().orEmpty() else ""
            val placeholderText = if (node.isEditable &&
                Regex("\\b(nome|telefone|numero|pesquisar|buscar|search|digite|escreva|mensagem|message)\\b", RegexOption.IGNORE_CASE).containsMatchIn(rawText)) rawText else ""
            val label = listOf(
                if (node.isEditable) placeholderText else rawText, description, hint
            ).filter { it.isNotBlank() }.joinToString(" ").trim()
            val resourceId = node.viewIdResourceName.orEmpty().lowercase()
            val wantsSend = targets.any { normalizedUiText(it) in setOf("enviar", "send") }
            val wantsSearch = targets.any { normalizedUiText(it) in setOf("pesquisar", "buscar", "search") }
            val iconSemanticMatch = node.isClickable && (
                (wantsSend && Regex("(^|[/_])send([/_]|$)|message_send|send_button").containsMatchIn(resourceId)) ||
                (wantsSearch && Regex("(^|[/_])search([/_]|$)|search_button").containsMatchIn(resourceId))
            )
            if (node.isVisibleToUser && node.isEnabled && (label.isNotEmpty() || iconSemanticMatch)) {
                val normalizedLabel = normalizedUiText(label)
                val exact = targets.any { normalizedLabel == normalizedUiText(it) } || iconSemanticMatch
                val partial = !exact && targets.any {
                    val normalizedTarget = normalizedUiText(it)
                    normalizedTarget.isNotBlank() && normalizedLabel.contains(normalizedTarget)
                }
                // Fallback para nomes abreviados/ditados: "JL pu jl" deve localizar
                // "JL DIVULGAS", mesmo quando a frase inteira não aparece na tela.
                // Ignora palavras de ligação curtas e compara tokens úteis com o rótulo.
                val labelTokens = normalizedLabel.split(' ').filter { it.length >= 2 }.toSet()
                val tokenMatch = !exact && !partial && targets.any { rawTarget ->
                    val queryTokens = normalizedUiText(rawTarget).split(' ')
                        .filter { it.length >= 2 }.distinct()
                    queryTokens.any { queryToken ->
                        labelTokens.any { labelToken ->
                            labelToken == queryToken ||
                                labelToken.startsWith(queryToken) ||
                                (queryToken.length >= 3 && queryToken.startsWith(labelToken))
                        }
                    }
                }
                if (exact || partial || tokenMatch) {
                    val actionNode = nearestClickable(node)
                    val resolvedAction = actionNode ?: node.takeIf { iconSemanticMatch }
                    val identityNode = resolvedAction ?: node
                    val confidence = (if (exact) 100 else if (partial) 90 else 82) +
                        (if (resolvedAction != null) 15 else 0) +
                        (if (!node.viewIdResourceName.isNullOrBlank()) 5 else 0) + 5
                    val key = identity(identityNode)
                    val candidate = TapCandidate(node, resolvedAction, exact, confidence)
                    val previous = candidatesByAction[key]
                    if (previous == null || candidate.confidence > previous.confidence) {
                        candidatesByAction[key] = candidate
                    }
                }
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                collect(child, depth + 1)
            }
        }

        collect(root, 0)
        val exactMatches = candidatesByAction.values.filter { it.exact }
        val matches = if (exactMatches.isNotEmpty()) exactMatches else candidatesByAction.values.toList()
        if (matches.isEmpty()) return false

        // When labels repeat, rank the actionable row and use the strongest
        // visible match immediately; the agent can inspect the returned screen
        // if the selected item did not produce the expected navigation.
        val ranked = matches.sortedByDescending { candidate ->
            candidate.confidence +
                (if (candidate.actionNode != null) 30 else 0) +
                (if (candidate.actionNode?.viewIdResourceName?.contains("row", true) == true) 20 else 0) +
                (if (candidate.matchNode.isEditable) -40 else 0)
        }
        val selected = ranked.first()
        if (selected.confidence < 85) return false
        if (selected.actionNode != null) {
            val actionNode = selected.actionNode
            if (actionNode.windowId != root.windowId ||
                !actionNode.refresh() ||
                !actionNode.isVisibleToUser ||
                !actionNode.isEnabled ||
                !actionNode.isClickable) return false
            if (actionNode.performAction(AccessibilityNodeInfo.ACTION_CLICK)) return true
            // A failed semantic click must not fall through to a coordinate guess
            // when the label was only a partial match.
            if ((!selected.exact && selected.confidence < 90) || !allowScreenGesture) return false
        } else if (!allowScreenGesture || selected.confidence < 90) {
            return false
        }

        val matchNode = selected.matchNode
        if (matchNode.windowId != root.windowId ||
            !matchNode.refresh() ||
            !matchNode.isVisibleToUser ||
            !matchNode.isEnabled) return false
        val bounds = Rect()
        matchNode.getBoundsInScreen(bounds)
        if (bounds.isEmpty) return false
        return gesture(bounds.exactCenterX(), bounds.exactCenterY(),
            bounds.exactCenterX(), bounds.exactCenterY(), 90)
    }

    private fun focusInput(): Boolean {
        val root = rootInActiveWindow ?: return false
        fun currentFocusedEditable(): AccessibilityNodeInfo? {
            val currentRoot = rootInActiveWindow ?: return null
            if (currentRoot.packageName != root.packageName) return null
            return currentRoot.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                ?.takeIf { it.isEditable && it.isVisibleToUser && it.isEnabled }
        }
        if (currentFocusedEditable() != null) return true

        val candidates = mutableListOf<Pair<AccessibilityNodeInfo, Rect>>()
        fun collect(node: AccessibilityNodeInfo, depth: Int) {
            if (depth > 24) return
            if (node.isVisibleToUser && node.isEnabled && node.isEditable) {
                val bounds = Rect()
                node.getBoundsInScreen(bounds)
                if (!bounds.isEmpty) candidates += node to bounds
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                collect(child, depth + 1)
            }
        }
        collect(root, 0)
        for ((node, _) in candidates.sortedByDescending { it.second.bottom }) {
            node.performAction(AccessibilityNodeInfo.ACTION_CLICK)
            node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
            if (currentFocusedEditable() != null) return true
        }
        // A ação de clique pode abrir o teclado e gerar um evento depois.
        // Nunca declare foco só porque ACTION_CLICK/ACTION_FOCUS retornou true.
        return currentFocusedEditable() != null
    }

    private fun typeText(text: String): Boolean {
        if (text.length > 5000) throw IllegalArgumentException("Texto excede 5000 caracteres.")
        val root = rootInActiveWindow ?: throw IllegalStateException("Nenhuma janela Android está ativa.")
        val focused = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        val clipboard = getSystemService(CLIPBOARD_SERVICE) as ClipboardManager
        clipboard.setPrimaryClip(ClipData.newPlainText("NETWORK", text))

        if (focused != null && focused.isEditable && focused.isVisibleToUser && focused.isEnabled) {
            val focusedPackage = focused.packageName?.toString()
            val rootPackage = root.packageName?.toString()
            if (focusedPackage != null && rootPackage != null && focusedPackage != rootPackage) {
                throw IllegalStateException("O campo focado pertence a outro aplicativo. O texto não foi digitado.")
            }
            val bundle = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
            }
            if (focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, bundle)) return true
            if (focused.performAction(AccessibilityNodeInfo.ACTION_PASTE)) return true
        }

        // Terminais como Termux nem sempre expõem um EditText. Tente a ação
        // de colar no nó focado e na janela; o teclado padrão Samsung continua
        // sendo aberto pelo toque normal do usuário/agente no terminal.
        if (focused != null && focused.performAction(AccessibilityNodeInfo.ACTION_PASTE)) return true
        if (root.performAction(AccessibilityNodeInfo.ACTION_PASTE)) return true
        throw IllegalStateException(
            "O aplicativo não expõe campo editável nem aceita colagem por Acessibilidade. " +
            "Toque no campo/terminal para abrir o teclado Samsung e use a entrada própria do aplicativo."
        )
    }

    private fun editFocusedText(operation: String): Boolean {
        val focused = rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            ?: throw IllegalStateException("Nenhum campo está focado.")
        if (!focused.isEditable || !focused.isEnabled || !focused.isVisibleToUser) throw IllegalStateException("O elemento focado não é editável.")
        return when (operation.lowercase()) {
            "copy", "copiar" -> focused.performAction(AccessibilityNodeInfo.ACTION_COPY)
            "cut", "recortar" -> focused.performAction(AccessibilityNodeInfo.ACTION_CUT)
            "paste", "colar" -> focused.performAction(AccessibilityNodeInfo.ACTION_PASTE)
            "select_all", "selecionar_tudo" -> focused.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, 0)
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, focused.text?.length ?: 0)
            })
            "clear", "limpar" -> focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, "")
            })
            else -> throw IllegalArgumentException("Operação de edição não suportada: " + operation)
        }
    }

    private fun pressKey(key: String): Boolean {
        val normalized = key.trim().lowercase().replace("-", "_")
        when (normalized) {
            "back" -> return performGlobalAction(GLOBAL_ACTION_BACK)
            "home" -> return performGlobalAction(GLOBAL_ACTION_HOME)
            "recents" -> return performGlobalAction(GLOBAL_ACTION_RECENTS)
            "notifications" -> return performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)
            "quick_settings" -> return performGlobalAction(GLOBAL_ACTION_QUICK_SETTINGS)
            "power" -> return performGlobalAction(GLOBAL_ACTION_POWER_DIALOG)
            "copy", "cut", "paste", "select_all" -> {
                val result = try { editFocusedText(normalized) } catch (_: Exception) { false }
                if (result) return true
                val shortcut = when (normalized) { "copy" -> "c"; "cut" -> "x"; "paste" -> "v"; else -> "a" }
                throw IllegalStateException("Atalho de teclado não disponível sem teclado auxiliar.")
            }
        }
        val parts = normalized.split("+").filter { it.isNotBlank() }
        val keyName = parts.lastOrNull() ?: throw IllegalArgumentException("Tecla vazia.")
        val modifiers = parts.dropLast(1)
        if (keyName == "enter" || keyName == "return") throw IllegalStateException("Use o botão visível de enviar/pesquisar do aplicativo.")
        if (keyName == "escape" || keyName == "esc") return performGlobalAction(GLOBAL_ACTION_BACK)
        if (keyName == "delete" || keyName == "backspace") {
            val node = rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            if (node?.isEditable == true) {
                val value = node.text?.toString().orEmpty()
                val start = node.textSelectionStart.coerceAtLeast(0)
                val end = node.textSelectionEnd.coerceAtLeast(0)
                val from = if (start != end) minOf(start, end) else if (keyName == "backspace") (end - 1).coerceAtLeast(0) else end
                val to = if (start != end) maxOf(start, end) else if (keyName == "backspace") end else (end + 1).coerceAtMost(value.length)
                if (node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                    putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value.removeRange(from.coerceAtMost(value.length), to.coerceAtMost(value.length)))
                })) return true
            }
        }
        throw IllegalStateException("A tecla '$keyName' não pode ser enviada sem teclado auxiliar. Use ações de Acessibilidade ou o botão correspondente na tela.")
    }

    // Operações por janela usam nós da AccessibilityWindowInfo, sem gestos globais.
    private fun appWindowRoot(packageName: String, windowId: Int? = null): AccessibilityNodeInfo? {
        if (packageName.isBlank()) return null
        val candidates = try { windows } catch (_: Exception) { emptyList() }
        val display = resources.displayMetrics
        val matches = candidates.mapNotNull { window ->
            if (window.type != AccessibilityWindowInfo.TYPE_APPLICATION) return@mapNotNull null
            if (windowId != null && window.id != windowId) return@mapNotNull null
            val root = try { window.root } catch (_: Exception) { null } ?: return@mapNotNull null
            if (root.packageName?.toString() != packageName) return@mapNotNull null
            val bounds = Rect()
            try { window.getBoundsInScreen(bounds) } catch (_: Exception) {}
            if (bounds.isEmpty) return@mapNotNull null
            val coversScreen = bounds.width() >= display.widthPixels * 0.96f &&
                bounds.height() >= display.heightPixels * 0.96f
            if (coversScreen) return@mapNotNull null
            root
        }
        // Sem ID, só aceita uma janela correspondente. Nunca adivinha entre instâncias.
        return matches.singleOrNull()
    }

    private fun appWindowSummaries(): List<Map<String, Any?>> {
        val result = mutableListOf<Map<String, Any?>>()
        val seen = mutableSetOf<String>()
        val candidates = try { windows } catch (_: Exception) { emptyList() }
        for (window in candidates) {
            if (window.type != AccessibilityWindowInfo.TYPE_APPLICATION) continue
            val root = try { window.root } catch (_: Exception) { null } ?: continue
            val packageName = root.packageName?.toString() ?: continue
            val bounds = Rect()
            try { window.getBoundsInScreen(bounds) } catch (_: Exception) {}
            val key = packageName + ":" + window.id
            if (!seen.add(key)) continue
            result += mapOf(
                "package" to packageName,
                "window_id" to window.id,
                "title" to (try { window.title?.toString() } catch (_: Exception) { null }),
                "focused" to window.isFocused,
                "active" to window.isActive,
                "bounds" to mapOf("left" to bounds.left, "top" to bounds.top, "right" to bounds.right, "bottom" to bounds.bottom)
            )
        }
        return result
    }

    private fun listAppWindows(): String {
        val found = appWindowSummaries()
        if (found.isEmpty()) return "Nenhuma janela de aplicativo está acessível no momento."
        return found.joinToString("\n") { item ->
            "APP=" + item["package"] + " janela=" + item["window_id"] + " focada=" + item["focused"] + " ativa=" + item["active"] + " limites=" + item["bounds"]
        }
    }

    private fun readAppWindow(packageName: String, windowId: Int? = null): String {
        val root = appWindowRoot(packageName, windowId)
            ?: return "JANELA_NAO_ENCONTRADA: " + packageName + " não está disponível como janela de aplicativo acessível."
        val output = StringBuilder("APP: " + packageName + "\nJANELA: independente\n")
        var count = 0
        fun walk(node: AccessibilityNodeInfo, depth: Int) {
            if (count >= 160 || depth > 22) return
            val text = node.text?.toString()?.trim().orEmpty()
            val description = node.contentDescription?.toString()?.trim().orEmpty()
            val bounds = Rect()
            node.getBoundsInScreen(bounds)
            if ((text.isNotEmpty() || description.isNotEmpty() || node.isClickable || node.isEditable || node.isScrollable) && !bounds.isEmpty) {
                output.append("ELEMENTO ").append(count + 1)
                    .append(" texto=").append(text.take(240))
                    .append(" descrição=").append(description.take(160))
                    .append(" classe=").append(node.className ?: "")
                    .append(" bounds=").append(bounds.left).append(',').append(bounds.top)
                    .append(',').append(bounds.right).append(',').append(bounds.bottom)
                    .append(" clicável=").append(node.isClickable)
                    .append(" rolável=").append(node.isScrollable)
                    .append(" editável=").append(node.isEditable).append('\n')
                count++
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                walk(child, depth + 1)
            }
        }
        walk(root, 0)
        if (count == 0) output.append("O aplicativo não expôs elementos acessíveis nesta janela.")
        return output.toString().take(20000)
    }

    private fun tapAppWindowText(packageName: String, text: String, windowId: Int? = null): Boolean {
        val root = appWindowRoot(packageName, windowId)
            ?: throw IllegalStateException("Janela independente não encontrada para " + packageName + ".")
        val target = text.trim()
        if (target.isEmpty() || target.length > 300) throw IllegalArgumentException("Texto-alvo inválido.")
        return tapTextInRoot(root, target, allowScreenGesture = false)
    }

    private fun typeAppWindowText(packageName: String, text: String, windowId: Int? = null): Boolean {
        if (text.length > 5000) throw IllegalArgumentException("Texto excede 5000 caracteres.")
        val root = appWindowRoot(packageName, windowId)
            ?: throw IllegalStateException("Janela independente não encontrada para " + packageName + ".")
        val targets = mutableListOf<AccessibilityNodeInfo>()
        fun collect(node: AccessibilityNodeInfo, depth: Int) {
            if (depth > 24) return
            if (node.isVisibleToUser && node.isEnabled && node.isEditable) targets += node
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                collect(child, depth + 1)
            }
        }
        collect(root, 0)
        val focused = try { root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) } catch (_: Exception) { null }
        val target = focused?.takeIf { it.isEditable } ?: targets.singleOrNull()
            ?: throw IllegalStateException("A janela " + packageName + " não tem um único campo editável identificável.")
        val bundle = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        }
        if (!target.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, bundle)) {
            throw IllegalStateException("O aplicativo recusou ACTION_SET_TEXT na janela " + packageName + ".")
        }
        return true
    }

    private fun scrollAppWindow(packageName: String, direction: String, windowId: Int? = null): Boolean {
        val forward = when (direction.lowercase()) {
            "down", "forward" -> true
            "up", "backward" -> false
            else -> throw IllegalArgumentException("Direção deve ser up ou down.")
        }
        val root = appWindowRoot(packageName, windowId)
            ?: throw IllegalStateException("Janela independente não encontrada para " + packageName + ".")
        val candidates = mutableListOf<Pair<AccessibilityNodeInfo, Rect>>()
        fun collect(node: AccessibilityNodeInfo, depth: Int) {
            if (depth > 24) return
            if (node.isVisibleToUser && node.isScrollable) {
                val bounds = Rect()
                node.getBoundsInScreen(bounds)
                if (!bounds.isEmpty) candidates += node to bounds
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                collect(child, depth + 1)
            }
        }
        collect(root, 0)
        val action = if (forward) AccessibilityNodeInfo.ACTION_SCROLL_FORWARD else AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD
        for ((node, _) in candidates.sortedBy { it.second.width() * it.second.height() }) {
            if (node.performAction(action)) return true
        }
        return false
    }

    private fun windowCapabilities(): String {
        val freeform = packageManager.hasSystemFeature("android.software.freeform_window_management")
        val freeformEnabled = Settings.Global.getInt(contentResolver, "enable_freeform_support", 0) == 1
        val lowRam = getSystemService(android.app.ActivityManager::class.java)?.isLowRamDevice == true
        val overlay = Build.VERSION.SDK_INT < 23 || Settings.canDrawOverlays(this)
        val display = resources.displayMetrics
        val openWindows = appWindowSummaries()
        val api = Build.VERSION.SDK_INT
        val samsung = Build.MANUFACTURER.equals("samsung", ignoreCase = true)
        val activeWindowAutomation = true // AccessibilityService + window tree/gestures are available on API 29.
        val backgroundVirtualDisplay = api >= Build.VERSION_CODES.S
        val strategy = when {
            samsung && api == Build.VERSION_CODES.Q -> "ANDROID_10_SAMSUNG: AccessibilityService controls the active app; independent popup must be requested through One UI Recent Apps and verified in windows. If popup controls are not accessible, continue in the active app window."
            api == Build.VERSION_CODES.Q -> "ANDROID_10: control the active app with AccessibilityService; independent windows depend on OEM freeform/multi-window support."
            else -> "Use AccessibilityService and verified OEM multi-window/freeform support."
        }
        return "Android API=$api; samsung=$samsung; active_window_accessibility=$activeWindowAutomation; background_virtual_display=$backgroundVirtualDisplay; strategy=$strategy; freeform=$freeform; freeform_enabled=$freeformEnabled; low_ram=$lowRam; overlay_permission=$overlay; split_screen_candidate=${api >= Build.VERSION_CODES.N && !lowRam}; display=${display.widthPixels}x${display.heightPixels}; accessible_app_windows=${openWindows.size}; packages=${openWindows.mapNotNull { it["package"] }.distinct().joinToString(",")}. O fabricante e o sistema definem quantas janelas independentes são aceitas."
    }

    private fun isAlreadyInMultiWindowLayout(): Boolean {
        val display = resources.displayMetrics
        val appWindows = try { windows.filter { it.type == AccessibilityWindowInfo.TYPE_APPLICATION } } catch (_: Exception) { emptyList() }
        if (appWindows.size >= 2) return true
        return appWindows.any { window ->
            val bounds = Rect()
            try { window.getBoundsInScreen(bounds) } catch (_: Exception) {}
            !bounds.isEmpty && (bounds.width() < display.widthPixels * 0.96f ||
                bounds.height() < display.heightPixels * 0.96f)
        }
    }

    private fun independentAppWindows(): List<Pair<String, Int>> {
        val display = resources.displayMetrics
        val found = mutableListOf<Pair<String, Int>>()
        val candidates = try { windows } catch (_: Exception) { emptyList() }
        for (window in candidates) {
            if (window.type != AccessibilityWindowInfo.TYPE_APPLICATION) continue
            val root = try { window.root } catch (_: Exception) { null } ?: continue
            val pkg = root.packageName?.toString() ?: continue
            if (pkg == packageName) continue
            val bounds = Rect()
            try { window.getBoundsInScreen(bounds) } catch (_: Exception) {}
            if (bounds.isEmpty) continue
            val fullScreen = bounds.width() >= display.widthPixels * 0.96f &&
                bounds.height() >= display.heightPixels * 0.96f
            if (!fullScreen) found += pkg to window.id
        }
        return found.distinct()
    }

    private fun advanceSamsungPopupAutomation() {
        val pending = pendingSamsungPopup ?: return
        agentCoordinator.execute("phone_popup_automation", mapOf("package" to pending.packageName, "stage" to pending.stage)) {
            advanceSamsungPopupAutomationLocked(pending)
            true
        }
    }

    private fun advanceSamsungPopupAutomationLocked(pending: PendingSamsungPopup) {
        if (pendingSamsungPopup !== pending) return
        val opened = independentAppWindows().any { it.first == pending.packageName }
        if (opened) {
            pendingSamsungPopup = null
            mainHandler.removeCallbacks(pending.timeout)
            return
        }
        val root = try { rootInActiveWindow } catch (_: Exception) { null } ?: return
        val currentPackage = root.packageName?.toString().orEmpty()
        when (pending.stage) {
            0 -> {
                // Recent Apps must be visible before tapping the app icon; never tap the
                // foreground app itself as a fallback if One UI did not open Recents.
                if (currentPackage == pending.packageName || currentPackage.isBlank()) return
                if (tapTextInRoot(root, pending.appLabel, allowScreenGesture = false)) {
                    pending.stage = 1
                }
            }
            1 -> {
                val popupLabels = "Abrir na exibição pop-up|Abrir em exibição pop-up|Abrir em pop-up|Abrir na exibição pop-up|Open in pop-up view|Open in pop-up"
                if (tapTextInRoot(root, popupLabels, allowScreenGesture = false)) {
                    pending.stage = 2
                }
            }
            2 -> {
                // Aguarda o evento real de criação da janela independente.
            }
        }
    }

    private fun openAppWindow(packageName: String): String {
        if (packageName.isBlank() || packageName.length > 200) {
            throw IllegalArgumentException("Pacote inválido.")
        }
        val openWindows = independentAppWindows()
        if (openWindows.any { it.first == packageName }) {
            return "JANELA_JA_ABERTA: $packageName já possui uma janela independente acessível. Reutilize phone_window_list e phone_window_read."
        }
        if (openWindows.size >= 5) {
            return "LIMITE_JANELAS_ATINGIDO: já existem 5 janelas independentes abertas. Não abri $packageName; feche uma janela antes de abrir outra."
        }
        val launch = packageManager.getLaunchIntentForPackage(packageName)
            ?: return "ERRO: aplicativo não instalado ou sem atividade inicializável: $packageName"
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            // One UI exposes pop-up view through the app card's Recentes menu.
            // launchBounds/freeform flags do not reliably invoke Samsung's native pop-up UI.
            if (Build.MANUFACTURER.equals("samsung", ignoreCase = true)) {
                val appLabel = packageManager.getApplicationLabel(packageManager.getApplicationInfo(packageName, 0)).toString()
                pendingSamsungPopup?.let { mainHandler.removeCallbacks(it.timeout) }
                lateinit var timeout: Runnable
                timeout = Runnable {
                    if (pendingSamsungPopup?.packageName == packageName) pendingSamsungPopup = null
                }
                pendingSamsungPopup = PendingSamsungPopup(packageName, appLabel, 0, timeout)
                // Sem expiração artificial do fluxo pop-up; o estado é resolvido pelos eventos da interface.
                startActivity(launch)
                if (active === this && pendingSamsungPopup?.packageName == packageName) {
                    performGlobalAction(GLOBAL_ACTION_RECENTS)
                }
                return "SAMSUNG_POPUP_AUTOMATION_STARTED: iniciei a abertura automática da janela pop-up de $appLabel pelo menu do One UI. Confirme com phone_window_list; se a janela não aparecer, informe que a opção do menu não ficou acessível."
            }
            launch.addFlags(Intent.FLAG_ACTIVITY_MULTIPLE_TASK)
            val options = ActivityOptions.makeBasic()
            val metrics = resources.displayMetrics
            val width = metrics.widthPixels
            val height = metrics.heightPixels
            val freeform = packageManager.hasSystemFeature("android.software.freeform_window_management")
            val freeformEnabled = Settings.Global.getInt(contentResolver, "enable_freeform_support", 0) == 1
            val existingMultiWindow = Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && isAlreadyInMultiWindowLayout()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && freeform && (freeformEnabled || existingMultiWindow)) {
                val windowWidth = (width * 0.78f).toInt().coerceAtLeast(320)
                val windowHeight = (height * 0.62f).toInt().coerceAtLeast(420)
                val left = ((width - windowWidth) / 2).coerceAtLeast(0)
                val top = (height * 0.12f).toInt().coerceAtLeast(0)
                options.launchBounds = Rect(left, top, left + windowWidth, top + windowHeight)
                startActivity(launch, options.toBundle())
                "PEDIDO_JANELA_LIVRE_ENVIADO: $packageName. Confirme a criação real com phone_window_list."
            } else if (existingMultiWindow) {
                launch.addFlags(Intent.FLAG_ACTIVITY_LAUNCH_ADJACENT)
                startActivity(launch, options.toBundle())
                "PEDIDO_JANELA_ADJACENTE_ENVIADO: $packageName. Confirme a janela independente com phone_window_list."
            } else {
                "JANELA_FLUTUANTE_NAO_CONFIRMADA: este Android não expôs um mecanismo de janela independente. Nenhuma falsa confirmação foi emitida."
            }
        } catch (error: Exception) {
            throw IllegalStateException("Não foi possível solicitar uma janela para " + packageName + ": " + error.message)
        }
    }

    private fun normalizeAppLabel(value: String): String {
        return java.text.Normalizer.normalize(value.trim(), java.text.Normalizer.Form.NFD)
            .replace(Regex("\\p{Mn}+"), "").lowercase(java.util.Locale.ROOT)
            .replace(Regex("[^a-z0-9]+"), "")
    }

    private fun openApp(packageNameOrLabel: String): String {
        if (packageNameOrLabel.isBlank() || packageNameOrLabel.length > 200) throw IllegalArgumentException("Nome/pacote inválido.")
        val launchers = packageManager.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
            .map { it.activityInfo.applicationInfo to it.activityInfo.packageName }.distinctBy { it.second }
        val byPackage = launchers.firstOrNull { it.second.equals(packageNameOrLabel.trim(), true) }
        val query = normalizeAppLabel(packageNameOrLabel)
        val exact = launchers.filter { normalizeAppLabel(it.first.loadLabel(packageManager).toString()) == query }
        val fuzzy = if (exact.isEmpty()) launchers.filter {
            val label = normalizeAppLabel(it.first.loadLabel(packageManager).toString())
            label.contains(query) || query.contains(label)
        } else emptyList()
        val chosen = when {
            byPackage != null -> byPackage
            exact.size == 1 -> exact.single()
            exact.size > 1 -> throw IllegalStateException("Nome de aplicativo ambíguo; candidatos: " + exact.joinToString { it.first.loadLabel(packageManager).toString() + " (" + it.second + ")" })
            fuzzy.size == 1 -> fuzzy.single()
            fuzzy.isNotEmpty() -> throw IllegalStateException("Nome de aplicativo ambíguo; candidatos: " + fuzzy.joinToString { it.first.loadLabel(packageManager).toString() + " (" + it.second + ")" })
            else -> throw IllegalStateException("Não encontrei aplicativo instalado/inicializável com nome ou pacote: $packageNameOrLabel")
        }
        val label = chosen.first.loadLabel(packageManager).toString()
        val packageId = chosen.second
        val launch = packageManager.getLaunchIntentForPackage(packageId)
            ?: throw IllegalStateException("O app $label ($packageId) não tem intent de lançamento.")
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(launch)
        return "APP_OPEN_DISPATCHED: nome=$label pacote=$packageId; confirme pela leitura da tela."
    }
}