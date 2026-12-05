package com.example.micro_apk

import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.nfc.NfcAdapter
import android.nfc.Tag
import android.nfc.tech.Ndef
import android.os.Build
import android.util.Base64
import java.util.concurrent.ConcurrentHashMap

/**
 * Native BLE/NFC bridge. Scanning is event-driven and remains active until
 * the caller explicitly stops it or the activity is destroyed.
 */
class NetworkRadioBridge(
    private val activity: Activity,
    private val emit: (Map<String, Any?>) -> Unit
) : NfcAdapter.ReaderCallback {
    private val seenDevices = ConcurrentHashMap.newKeySet<String>()
    private var scanner: BluetoothLeScanner? = null
    private var scanCallback: ScanCallback? = null
    private var nfcAdapter: NfcAdapter? = null
    @Volatile private var nfcRequested = false

    fun startBluetoothScan(): Map<String, Any?> {
        val manager = activity.getSystemService(BluetoothManager::class.java)
        val adapter: BluetoothAdapter? = manager?.adapter ?: BluetoothAdapter.getDefaultAdapter()
        if (adapter == null) return mapOf("success" to false, "error" to "Bluetooth não disponível neste aparelho.")
        if (!adapter.isEnabled) return mapOf("success" to false, "error" to "Bluetooth está desligado.")
        return try {
            val activeScanner = adapter.bluetoothLeScanner
                ?: return mapOf("success" to false, "error" to "Scanner BLE indisponível.")
            stopBluetoothScan()
            seenDevices.clear()
            val callback = object : ScanCallback() {
                override fun onScanResult(callbackType: Int, result: ScanResult) {
                    val device = result.device
                    val address = try { device.address ?: "" } catch (_: SecurityException) { "" }
                    if (address.isBlank()) return
                    if (!seenDevices.add(address)) return
                    val name = try { device.name } catch (_: SecurityException) { null }
                    emit(mapOf(
                        "type" to "bluetooth_device",
                        "name" to (name ?: result.scanRecord?.deviceName ?: "Dispositivo BLE"),
                        "address" to address,
                        "rssi" to result.rssi,
                        "connectable" to if (Build.VERSION.SDK_INT >= 26) result.isConnectable else null
                    ))
                }
                override fun onScanFailed(errorCode: Int) {
                    emit(mapOf("type" to "bluetooth_error", "code" to errorCode, "message" to "Falha na busca BLE."))
                }
            }
            scanner = activeScanner
            scanCallback = callback
            activeScanner.startScan(callback)
            mapOf("success" to true, "scanning" to true, "mode" to "BLE", "message" to "Busca BLE iniciada; os dispositivos chegam por eventos.")
        } catch (error: SecurityException) {
            mapOf("success" to false, "error" to "Permissão Bluetooth/localização ausente: ${error.message}")
        } catch (error: Exception) {
            mapOf("success" to false, "error" to (error.message ?: "Não foi possível iniciar a busca BLE."))
        }
    }

    fun stopBluetoothScan(): Map<String, Any?> {
        return try {
            val activeScanner = scanner
            val callback = scanCallback
            if (activeScanner != null && callback != null) activeScanner.stopScan(callback)
            scanner = null
            scanCallback = null
            mapOf("success" to true, "scanning" to false)
        } catch (error: Exception) {
            scanner = null
            scanCallback = null
            mapOf("success" to false, "scanning" to false, "error" to (error.message ?: "Falha ao parar busca BLE."))
        }
    }

    fun startNfcReading(): Map<String, Any?> {
        val adapter = NfcAdapter.getDefaultAdapter(activity)
            ?: return mapOf("success" to false, "available" to false, "error" to "Este aparelho não possui NFC.")
        if (!adapter.isEnabled) return mapOf("success" to false, "available" to true, "enabled" to false, "error" to "NFC está desligado nas configurações.")
        nfcAdapter = adapter
        nfcRequested = true
        enableNfcReader()
        return mapOf("success" to true, "available" to true, "enabled" to true, "reading" to true, "message" to "Aproxime uma etiqueta NFC do aparelho.")
    }

    fun stopNfcReading(): Map<String, Any?> {
        nfcRequested = false
        disableNfcReader()
        return mapOf("success" to true, "reading" to false)
    }

    fun onResume() { if (nfcRequested) enableNfcReader() }
    fun onPause() { disableNfcReader() }

    private fun enableNfcReader() {
        val adapter = nfcAdapter ?: return
        if (!nfcRequested || !activity.hasWindowFocus()) return
        try {
            adapter.enableReaderMode(
                activity, this,
                NfcAdapter.FLAG_READER_NFC_A or NfcAdapter.FLAG_READER_NFC_B or
                    NfcAdapter.FLAG_READER_NFC_F or NfcAdapter.FLAG_READER_NFC_V or
                    NfcAdapter.FLAG_READER_NFC_BARCODE,
                null
            )
        } catch (error: Exception) {
            emit(mapOf("type" to "nfc_error", "message" to (error.message ?: "Não foi possível ativar o leitor NFC.")))
        }
    }

    private fun disableNfcReader() {
        try { nfcAdapter?.disableReaderMode(activity) } catch (_: Exception) {}
    }

    override fun onTagDiscovered(tag: Tag) {
        val records = mutableListOf<Map<String, Any?>>()
        var ndefAvailable = false
        try {
            val ndef = Ndef.get(tag)
            if (ndef != null) {
                ndefAvailable = true
                try {
                    ndef.connect()
                    ndef.cachedNdefMessage?.records?.forEach { record ->
                        records.add(mapOf(
                            "tnf" to record.tnf,
                            "type" to String(record.type, Charsets.UTF_8),
                            "payloadBase64" to Base64.encodeToString(record.payload, Base64.NO_WRAP),
                            "uri" to record.toUri()?.toString()
                        ))
                    }
                } finally {
                    try { ndef.close() } catch (_: Exception) {}
                }
            }
        } catch (error: Exception) {
            records.add(mapOf("readError" to (error.message ?: "Não foi possível ler os dados NDEF.")))
        }
        emit(mapOf(
            "type" to "nfc_tag",
            "id" to tag.id.joinToString("") { "%02X".format(it) },
            "technologies" to tag.techList.toList(),
            "ndefAvailable" to ndefAvailable,
            "records" to records
        ))
    }

    fun close() {
        stopBluetoothScan()
        nfcRequested = false
        disableNfcReader()
    }
}
