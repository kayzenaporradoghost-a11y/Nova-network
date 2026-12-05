package com.example.micro_apk

import android.app.Activity
import android.content.Context
import android.graphics.ImageFormat
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureFailure
import android.hardware.camera2.CaptureRequest
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.view.Surface
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.atomic.AtomicBoolean

/** One-shot Camera2 still capture. No background recording or silent capture. */
class NetworkCameraCapture(private val activity: Activity) {
    private var thread: HandlerThread? = null
    private var camera: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var reader: ImageReader? = null
    private val completed = AtomicBoolean(false)
    @Volatile private var callback: ((Map<String, Any?>) -> Unit)? = null

    fun capture(onComplete: (Map<String, Any?>) -> Unit) {
        if (callback != null) {
            onComplete(mapOf("success" to false, "error" to "Já existe uma captura de câmera em andamento."))
            return
        }
        callback = onComplete
        try {
            val manager = activity.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val cameraId = manager.cameraIdList.firstOrNull { id ->
                manager.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK
            } ?: manager.cameraIdList.firstOrNull()
                ?: throw IllegalStateException("Nenhuma câmera disponível.")
            val characteristics = manager.getCameraCharacteristics(cameraId)
            val map = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
                ?: throw IllegalStateException("A câmera não informa formatos de captura.")
            val size = map.getOutputSizes(ImageFormat.JPEG)?.maxByOrNull { it.width.toLong() * it.height.toLong() }
                ?: throw IllegalStateException("A câmera não oferece saída JPEG.")
            val sensorOrientation = characteristics.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 0
            thread = HandlerThread("NETWORK-Camera2").also { it.start() }
            val handler = Handler(thread!!.looper)
            reader = ImageReader.newInstance(size.width, size.height, ImageFormat.JPEG, 2).also { imageReader ->
                imageReader.setOnImageAvailableListener({ source ->
                    val image = source.acquireNextImage() ?: return@setOnImageAvailableListener
                    try {
                        val buffer = image.planes[0].buffer
                        val bytes = ByteArray(buffer.remaining())
                        buffer.get(bytes)
                        val output = File(activity.cacheDir, "network-camera-${System.currentTimeMillis()}.jpg")
                        FileOutputStream(output).use { it.write(bytes) }
                        finish(mapOf(
                            "success" to true,
                            "path" to output.absolutePath,
                            "mimeType" to "image/jpeg",
                            "width" to image.width,
                            "height" to image.height,
                            "sizeBytes" to output.length()
                        ))
                    } catch (error: Exception) {
                        finish(mapOf("success" to false, "error" to (error.message ?: "Falha ao salvar a foto.")))
                    } finally { image.close() }
                }, handler)
            }
            manager.openCamera(cameraId, object : CameraDevice.StateCallback() {
                override fun onOpened(device: CameraDevice) {
                    camera = device
                    val outputReader = reader ?: return fail("Leitor de imagem indisponível.")
                    device.createCaptureSession(listOf(outputReader.surface), object : CameraCaptureSession.StateCallback() {
                        override fun onConfigured(configured: CameraCaptureSession) {
                            session = configured
                            try {
                                val request = device.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE).apply {
                                    addTarget(outputReader.surface)
                                    set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_AUTO)
                                    set(CaptureRequest.JPEG_ORIENTATION, sensorOrientation)
                                }.build()
                                configured.capture(request, object : CameraCaptureSession.CaptureCallback() {
                                    override fun onCaptureFailed(s: CameraCaptureSession, r: CaptureRequest, failure: CaptureFailure) {
                                        fail("A câmera recusou a captura (motivo ${failure.reason}).")
                                    }
                                }, handler)
                            } catch (error: Exception) {
                                fail(error.message ?: "Falha ao disparar a captura.")
                            }
                        }
                        override fun onConfigureFailed(s: CameraCaptureSession) = fail("Não foi possível configurar a sessão Camera2.")
                    }, handler)
                }
                override fun onDisconnected(device: CameraDevice) { device.close(); fail("Câmera desconectada.") }
                override fun onError(device: CameraDevice, error: Int) { device.close(); fail("Erro Camera2: $error") }
            }, handler)
        } catch (error: SecurityException) {
            fail("Permissão de câmera não concedida: ${error.message}")
        } catch (error: Exception) {
            fail(error.message ?: "Não foi possível iniciar Camera2.")
        }
    }

    private fun fail(message: String) = finish(mapOf("success" to false, "error" to message))

    private fun finish(result: Map<String, Any?>) {
        if (!completed.compareAndSet(false, true)) return
        val target = callback
        callback = null
        try { session?.close() } catch (_: Exception) {}
        try { camera?.close() } catch (_: Exception) {}
        try { reader?.close() } catch (_: Exception) {}
        session = null; camera = null; reader = null
        thread?.quitSafely(); thread = null
        activity.runOnUiThread { target?.invoke(result) }
    }

    fun close() {
        if (callback != null) fail("Captura cancelada porque o NETWORK foi encerrado.")
        else {
            try { session?.close() } catch (_: Exception) {}
            try { camera?.close() } catch (_: Exception) {}
            try { reader?.close() } catch (_: Exception) {}
            thread?.quitSafely()
            session = null; camera = null; reader = null; thread = null
        }
    }
}
