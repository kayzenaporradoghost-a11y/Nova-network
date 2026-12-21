package com.example.micro_apk

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.os.Build
import android.os.IBinder
import android.os.Process
import android.os.Handler
import android.os.Looper
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.Executors

class NizyVoiceService : Service() {
    companion object {
        const val ACTION_START = "com.example.micro_apk.NIZY_VOICE_START"
        const val ACTION_STOP = "com.example.micro_apk.NIZY_VOICE_STOP"
        @Volatile var eventSink: io.flutter.plugin.common.EventChannel.EventSink? = null
        @Volatile var instance: NizyVoiceService? = null
            private set
        private const val CHANNEL_ID = "nizy_realtime_voice"
        private const val NOTIFICATION_ID = 4191
    }
    private val running = AtomicBoolean(false)
    private val playbackEpoch = AtomicInteger(0)
    private val playbackExecutor = Executors.newSingleThreadExecutor { r -> Thread(r, "NIZY-AudioPlayback").apply { priority = Thread.MAX_PRIORITY } }
    private val main = Handler(Looper.getMainLooper())
    private var captureThread: Thread? = null
    private var recorder: AudioRecord? = null
    private var track: AudioTrack? = null
    private var echoCanceler: AcousticEchoCanceler? = null
    private var audioManager: AudioManager? = null
    private var focusRequest: AudioFocusRequest? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) nm.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "NIZY · voz em tempo real", NotificationManager.IMPORTANCE_LOW)
        )
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> { stopAudio(); stopForeground(true); stopSelf(); return START_NOT_STICKY }
            ACTION_START, null -> {
                startForeground(NOTIFICATION_ID, notification())
                startAudio()
            }
        }
        return START_STICKY
    }

    private fun notification(): Notification {
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL_ID) else Notification.Builder(this)
        return b.setContentTitle("NIZY").setContentText("Microfone ativo · conversa em tempo real")
            .setSmallIcon(android.R.drawable.ic_btn_speak_now).setOngoing(true).build()
    }

    @Synchronized private fun startAudio() {
        if (!running.compareAndSet(false, true)) return
        try {
            audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (Build.VERSION.SDK_INT >= 26) {
                val attrs = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
                focusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                    .setAudioAttributes(attrs).setOnAudioFocusChangeListener { change ->
                        if (change <= AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) flushPlayback()
                    }.build()
                audioManager?.requestAudioFocus(focusRequest!!)
            } else {
                @Suppress("DEPRECATION")
                audioManager?.requestAudioFocus(null, AudioManager.STREAM_VOICE_CALL, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            }
            val inputMin = AudioRecord.getMinBufferSize(16000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            val outputMin = AudioTrack.getMinBufferSize(24000, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
            require(inputMin > 0 && outputMin > 0) { "Formato PCM não suportado pelo dispositivo." }
            val input = AudioRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION, 16000,
                AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(inputMin, 640 * 4))
            require(input.state == AudioRecord.STATE_INITIALIZED) { "AudioRecord não inicializou." }
            recorder = input
            if (AcousticEchoCanceler.isAvailable()) {
                try { echoCanceler = AcousticEchoCanceler.create(input.audioSessionId)?.apply { enabled = true } } catch (_: Exception) {}
            }
            track = AudioTrack.Builder().setAudioAttributes(
                AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
            ).setAudioFormat(AudioFormat.Builder().setSampleRate(24000).setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setBufferSizeInBytes(maxOf(outputMin, 2400 * 4)).setTransferMode(AudioTrack.MODE_STREAM).build()
            track?.play()
            input.startRecording()
            captureThread = Thread({
                Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
                val frame = ByteArray(640) // 20 ms @ 16 kHz, mono, PCM16
                while (running.get()) {
                    val count = try { input.read(frame, 0, frame.size, AudioRecord.READ_BLOCKING) } catch (_: Exception) { -1 }
                    if (count > 0) {
                        val packet = frame.copyOf(count)
                        main.post {
                            if (running.get()) eventSink?.success(mapOf("pcm" to packet, "timestampNanos" to System.nanoTime()))
                        }
                    } else if (count < 0) {
                        main.post { eventSink?.error("AUDIO_CAPTURE", "Falha na captura PCM: $count", null) }
                        break
                    }
                }
            }, "NIZY-AudioCapture").apply { start() }
        } catch (e: Exception) {
            running.set(false)
            releaseAudio()
            main.post { eventSink?.error("AUDIO_START", e.message ?: "Falha ao iniciar áudio.", null) }
        }
    }

    fun writePlayback(pcm: ByteArray) {
        val output = track ?: return
        if (!running.get() || pcm.isEmpty()) return
        val epoch = playbackEpoch.get()
        try {
            playbackExecutor.execute {
                Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
                var offset = 0
                while (offset < pcm.size && running.get() && playbackEpoch.get() == epoch) {
                    val n = output.write(pcm, offset, pcm.size - offset, AudioTrack.WRITE_BLOCKING)
                    if (n <= 0) break
                    offset += n
                }
            }
        } catch (_: Exception) {}
    }

    @Synchronized fun flushPlayback() {
        playbackEpoch.incrementAndGet()
        try { track?.pause(); track?.flush(); if (running.get()) track?.play() } catch (_: Exception) {}
    }

    @Synchronized private fun stopAudio() {
        if (!running.getAndSet(false)) return
        try { recorder?.stop() } catch (_: Exception) {}
        try { captureThread?.join(250) } catch (_: Exception) {}
        releaseAudio()
    }

    private fun releaseAudio() {
        try { echoCanceler?.release() } catch (_: Exception) {}
        echoCanceler = null
        try { recorder?.release() } catch (_: Exception) {}
        recorder = null
        try { track?.pause(); track?.flush(); track?.release() } catch (_: Exception) {}
        track = null
        if (Build.VERSION.SDK_INT >= 26) {
            try { focusRequest?.let { audioManager?.abandonAudioFocusRequest(it) } } catch (_: Exception) {}
        } else {
            @Suppress("DEPRECATION")
            try { audioManager?.abandonAudioFocus(null) } catch (_: Exception) {}
        }
        focusRequest = null
    }

    override fun onDestroy() {
        stopAudio()
        instance = null
        playbackExecutor.shutdownNow()
        super.onDestroy()
    }
    override fun onBind(intent: Intent?): IBinder? = null
}
