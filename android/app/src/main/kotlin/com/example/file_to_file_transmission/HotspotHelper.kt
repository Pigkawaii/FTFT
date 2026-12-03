package com.example.file_to_file_transmission

import android.content.Context
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class HotspotHelper(private val context: Context) {

    private var reservation: WifiManager.LocalOnlyHotspotReservation? = null

    fun register(engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, "ftft/hotspot")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> start(result)
                    "stop" -> {
                        stop()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun stop() {
        try {
            reservation?.close()
        } catch (_: Exception) {
        }
        reservation = null
    }

    private fun start(result: MethodChannel.Result) {
        stop()
        val wifi = context.applicationContext
            .getSystemService(Context.WIFI_SERVICE) as WifiManager
        var replied = false
        try {
            wifi.startLocalOnlyHotspot(object : WifiManager.LocalOnlyHotspotCallback() {
                override fun onStarted(res: WifiManager.LocalOnlyHotspotReservation) {
                    reservation = res
                    var ssid: String? = null
                    var pass: String? = null
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        val cfg = res.softApConfiguration
                        ssid = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            cfg.wifiSsid?.toString()
                        } else {
                            cfg.ssid
                        }
                        pass = cfg.passphrase
                    } else {
                        val cfg = res.wifiConfiguration
                        ssid = cfg?.SSID
                        pass = cfg?.preSharedKey
                    }
                    if (!replied) {
                        replied = true
                        result.success(
                            mapOf(
                                "ssid" to ssid?.trim('"'),
                                "password" to pass?.trim('"')
                            )
                        )
                    }
                }

                override fun onFailed(reason: Int) {
                    if (!replied) {
                        replied = true
                        result.error("HOTSPOT_FAILED", "Mã lỗi hệ thống: $reason", null)
                    }
                }

                override fun onStopped() {
                    reservation = null
                }
            }, Handler(Looper.getMainLooper()))
        } catch (e: Exception) {
            if (!replied) {
                replied = true
                result.error("HOTSPOT_EXCEPTION", e.message, null)
            }
        }
    }
}