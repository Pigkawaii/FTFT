package com.example.file_to_file_transmission // Đổi đúng theo package của dự án bạn

import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream

class MainActivity : FlutterActivity() {
    private val CHANNEL = "ftft/file_utils"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        HotspotHelper(applicationContext).register(flutterEngine)
        
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "copyFileAndDeleteOriginal" -> {
                        val uriString = call.argument<String>("uri")
                        val destPath = call.argument<String>("destPath")
                        if (uriString == null || destPath == null) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        try {
                            val uri = Uri.parse(uriString)
                            contentResolver.openInputStream(uri)?.use { input ->
                                FileOutputStream(File(destPath)).use { output ->
                                    input.copyTo(output)
                                }
                            } ?: run {
                                result.success(false)
                                return@setMethodCallHandler
                            }
                            try {
                                contentResolver.delete(uri, null, null)
                            } catch (_: Exception) {}
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("COPY_ERROR", e.message, null)
                        }
                    }

                    "enableLocation" -> {
                        try {
                            startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("LOCATION_ERROR", e.message, null)
                        }
                    }

                    "enableBluetooth" -> {
                        try {
                            val btManager = getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
                            val btAdapter = btManager.adapter
                            if (btAdapter != null && !btAdapter.isEnabled) {
                                startActivity(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE))
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("BT_ERROR", e.message, null)
                        }
                    }

                    else -> result.notImplemented()
                }
            }
    }
}