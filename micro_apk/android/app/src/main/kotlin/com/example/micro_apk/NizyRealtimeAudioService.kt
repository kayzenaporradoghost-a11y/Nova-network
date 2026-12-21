package com.example.micro_apk

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.os.Build
import android.os.IBinder
import android.os.Process
import android.os.SystemClock
import android.util.Log
import io.flutter.plugin.common.EventChannel
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import kotlin.math.sqrt

/**
 * Full-duplex NIZY transport.
 *
 * Wire protocol:
 *  - client JSON: session_start, audio_config, barge_in, session_stop
 *  - client binary: raw signed PCM16 little-endian mono, 16 kHz, 20 ms/frame
 *  - server JSON: state, assistant_text, turn_start, turn_end, error, ping
 *  - server binary: 8-byte big-endian generation_id followed by PCM16LE mono
 *    16 kHz audio. Stale generation IDs are discarded before playback.
 *
 * The server owns VAD/ASR/model orchestration and must emit audio incrementally.
 */
class NizyRealtimeAudioService : Service() {
    companion object {
        const val ACTION_START = "com.example.micro_apk.NIZY_STREAM_START"
        const val ACTION_STOP = "com.example.micro_apk.NIZY_STREAM_STOP"
        const val EXTRA_URL = "url"
        const val EXTRA_TOKEN = "token"
        private const val TAG = "NizyRealtime"
        private const val CHANNEL_ID = "nizy_realtime_audio"
        private const val NOTIFICATION_ID = 4170
        private const val SAMPLE_RATE = 16000
        private const val FRAME_MS = 20
        private const val SAMPLES_PER_FRAME = SAMPLE_RATE * FRAME_MS / 1000
        private const val FRAME_BYTES = SAMPLES_PER_FRAME * 2
        private const val STATE_IDLE = "IDLE"
        private const val STATE_LISTENING = "LISTENING"
        private const val STATE_PROCESSING = "PROCESSING"
        private const val STATE_SPEAKING = "SPEAKING"
        private const val STATE_INTERRUPTED = "INTERRUPTED"

        @Volatile var eventSink: EventChannel.EventSink? = null
    }

    private val lock = Any()
    private val worker = Executors.newSingleThreadExecutor()\n    private val playbackWorker = Executors.newSingleThreadExecutor()
    private val scheduler: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor()
    private val client = OkHttpClient.Builder()
        .pingInterval(15, TimeUnit.SECONDS)
        .retryOnConnectionFailure(true)
        .build()

    @Volatile private var running = false
    @Volatile private var state = STATE_IDLE
    @Volatile private var socket: WebSocket? = null
    @Volatile private var recorder: AudioRecord? = null
    @Volatile private var player: AudioTrack? = null
    @Volatile private var echoCanceler: AcousticEchoCanceler? = null
    @Volatile private var generationId = 0L
    @Volatile private var reconnectAttempt = 0
    @Volatile private var connected = false
    private var audioManager: AudioManager? = null
    private var previousNoiseFloor = 350.0
    private var voiceFrames = 0
    private var lastBargeInAt = 0L

    override fun onCreate() {
        super.onCreate()
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(NotificationChannel(
                CHANNEL_ID, "NIZY · conversa ao vivo", NotificationManager.IMPORTANCE_LOW
            ))
        }
        audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopSession()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_START -> {
                val url = intent.getStringExtra(EXTRA_URL).orEmpty()
                val token = intent.getStringExtra(EXTRA_TOKEN).orEmpty()
                if (url.isBlank() || !(url.startsWith("wss://") || url.startsWith("ws://"))) {
                    emit("error", "URL WebSocket inválida.")
                    stopSelf()
                    return START_NOT_STICKY
                }
                startForegroundCompat()
                startSession(url, token)
            }
        }
        return START_STICKY
    }

    private fun startForegroundCompat() {
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("NIZY · conversa ao vivo")
            .setContentText("Microfone e áudio em tempo real ativos")
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION_ID, notification,
                android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun startSession(url: String, token: String) {
        if (running) stopSession()
        running = true
        state = STATE_LISTENING
        generationId++
        configureAudio()
        emitState()
        connect(url, token)
        worker.execute { captureLoop() }
    }

    private fun configureAudio() {
        try {
            audioManager?.mode = AudioManager.MODE_IN_COMMUNICATION
            val minIn = AudioRecord.getMinBufferSize(
                SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT
            )
            val minOut = AudioTrack.getMinBufferSize(
                SAMPLE_RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT
            )
            val inputBuffer = maxOf(FRAME_BYTES * 4, minIn)
            val outputBuffer = maxOf(FRAME_BYTES * 8, minOut)
            val input = AudioRecord(
                MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT, inputBuffer
            )
            if (input.state != AudioRecord.STATE_INITIALIZED) {
                input.release()
                throw IllegalStateException("AudioRecord não inicializou.")
            }
            recorder = input
            if (AcousticEchoCanceler.isAvailable()) {
                echoCanceler = AcousticEchoCanceler.create(input.audioSessionId)?.apply { enabled = true }
            }
            player = AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                .setAudioFormat(AudioFormat.Builder()
                    .setSampleRate(SAMPLE_RATE)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setBufferSizeInBytes(outputBuffer)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
            player?.play()
            input.startRecording()
        } catch (e: Exception) {
            emit("error", "Falha ao abrir áudio: ${e.message}")
            stopSession()
        }
    }

    private fun connect(url: String, token: String) {
        if (!running) return
        val request = Request.Builder().url(url).apply {
            if (token.isNotBlank()) addHeader("Authorization", "Bearer $token")
            addHeader("X-NIZY-Protocol", "1")
        }.build()
        socket = client.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                socket = webSocket
                connected = true
                reconnectAttempt = 0
                webSocket.send(JSONObject()
                    .put("type", "session_start")
                    .put("protocol", 1)
                    .put("sample_rate", SAMPLE_RATE)
                    .put("channels", 1)
                    .put("sample_format", "s16le")
                    .put("frame_ms", FRAME_MS)
                    .put("generation_id", generationId).toString())
                emit("connected", "Conexão de voz estabelecida.")
                emitState()
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                handleServerEvent(text)
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                handleAudioFrame(bytes.toByteArray())
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(code, reason)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                connected = false
                scheduleReconnect(url, token, "Conexão encerrada: $code")
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                connected = false
                emit("network_error", t.message ?: "Falha na conexão.")
                scheduleReconnect(url, token, "Falha de rede.")
            }
        })
    }

    private fun scheduleReconnect(url: String, token: String, reason: String) {
        if (!running) return
        val attempt = (++reconnectAttempt).coerceAtMost(8)
        val delaySeconds = (1L shl (attempt - 1)).coerceAtMost(30L)
        emit("reconnecting", "$reason Nova tentativa em ${delaySeconds}s.")
        scheduler.schedule({
            if (running && !connected) connect(url, token)
        }, delaySeconds, TimeUnit.SECONDS)
    }

    private fun captureLoop() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
        val input = recorder ?: return
        val frame = ByteArray(FRAME_BYTES)
        while (running) {
            val count = try { input.read(frame, 0, frame.size, AudioRecord.READ_BLOCKING) }
                catch (_: Exception) { -1 }
            if (count <= 0) {
                if (running) SystemClock.sleep(5)
                continue
            }
            if (count != frame.size) continue
            detectBargeIn(frame)
            if (connected) {
                socket?.send(ByteString.of(*frame))
            }
        }
    }

    private fun detectBargeIn(frame: ByteArray) {
        var sum = 0.0
        var i = 0
        while (i + 1 < frame.size) {
            val sample = ((frame[i + 1].toInt() shl 8) or (frame[i].toInt() and 0xff)).toShort().toInt()
            sum += sample.toDouble() * sample.toDouble()
            i += 2
        }
        val rms = sqrt(sum / SAMPLES_PER_FRAME)
        if (rms < previousNoiseFloor * 2.2) {
            previousNoiseFloor = previousNoiseFloor * 0.96 + rms * 0.04
            voiceFrames = 0
            return
        }
        if (rms > maxOf(1250.0, previousNoiseFloor * 3.2)) voiceFrames++ else voiceFrames = 0
        if (voiceFrames < 3) return
        val current = state
        if (current != STATE_SPEAKING && current != STATE_PROCESSING) return
        val now = SystemClock.elapsedRealtime()
        if (now - lastBargeInAt < 700) return
        lastBargeInAt = now
        voiceFrames = 0
        interruptCurrentTurn()
    }

    private fun interruptCurrentTurn() {
        val oldTurn: Long
        synchronized(lock) {
            oldTurn = generationId
            generationId++
            state = STATE_INTERRUPTED
        }
        socket?.send(JSONObject().put("type", "barge_in")
            .put("cancel_generation_id", oldTurn)
            .put("generation_id", generationId).toString())
        player?.pause()
        player?.flush()
        player?.play()
        emit("turn_cancelled", "Resposta interrompida pela sua voz.", oldTurn)
        setState(STATE_LISTENING)
    }

    private fun handleServerEvent(raw: String) {
        try {
            val event = JSONObject(raw)
            val type = event.optString("type")
            val incomingGeneration = event.optLong("generation_id", generationId)
            if (incomingGeneration != generationId && type !in setOf("session_ready", "pong", "error")) return
            when (type) {
                "session_ready" -> setState(STATE_LISTENING)
                "turn_start" -> setState(STATE_PROCESSING)
                "assistant_text" -> emit("assistant_text", event.optString("text"), incomingGeneration)
                "speaking" -> setState(STATE_SPEAKING)
                "turn_end" -> setState(STATE_LISTENING)
                "state" -> {
                    val next = event.optString("state")
                    if (next in setOf(STATE_IDLE, STATE_LISTENING, STATE_PROCESSING, STATE_SPEAKING, STATE_INTERRUPTED)) setState(next)
                }
                "error" -> emit("error", event.optString("message", "Erro no servidor de voz."))
                "ping" -> socket?.send(JSONObject().put("type", "pong").toString())
            }
        } catch (e: Exception) {
            Log.w(TAG, "Evento inválido: ${e.message}")
        }
    }

    private fun handleAudioFrame(frame: ByteArray) {
        if (frame.size <= 8) return
        val incoming = ByteBuffer.wrap(frame, 0, 8).order(ByteOrder.BIG_ENDIAN).long
        if (incoming != generationId || !running) return
        val audio = frame.copyOfRange(8, frame.size)
        if (audio.size % 2 != 0) return
        setState(STATE_SPEAKING)
        val output = player ?: return
        worker.execute {
            if (incoming != generationId || !running) return@execute
            var offset = 0
            while (offset < audio.size && incoming == generationId && running) {
                val written = output.write(audio, offset, audio.size - offset, AudioTrack.WRITE_BLOCKING)
                if (written <= 0) break
                offset += written
            }
        }
    }

    private fun setState(next: String) {
        synchronized(lock) {
            if (!running && next != STATE_IDLE) return
            state = next
        }
        emitState()
    }

    private fun emitState() = emit("state", state)

    private fun emit(type: String, message: String, turn: Long = generationId) {
        val payload = mapOf("type" to type, "message" to message, "state" to state, "generation_id" to turn)
        android.os.Handler(mainLooper).post { eventSink?.success(payload) }
    }

    private fun stopSession() {
        if (!running) return
        running = false
        connected = false
        synchronized(lock) { state = STATE_IDLE; generationId++ }
        socket?.send(JSONObject().put("type", "session_stop").toString())
        socket?.close(1000, "user_stop")
        socket = null
        try { recorder?.stop() } catch (_: Exception) {}
        recorder?.release()
        recorder = null
        try { player?.pause(); player?.flush(); player?.release() } catch (_: Exception) {}
        player = null
        echoCanceler?.release()
        echoCanceler = null
        audioManager?.mode = AudioManager.MODE_NORMAL
        emitState()
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    override fun onDestroy() {
        stopSession()
        scheduler.shutdownNow()
        worker.shutdownNow()\n        playbackWorker.shutdownNow()
        client.dispatcher.executorService.shutdown()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
