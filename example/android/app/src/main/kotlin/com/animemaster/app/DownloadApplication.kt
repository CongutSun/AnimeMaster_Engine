package com.animemaster.app

import android.app.Application
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import android.content.Intent
import android.os.Build
import android.provider.Settings
import android.net.Uri
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** One engine owns both the download database and the UI across Activity lifetimes. */
class DownloadApplication : Application() {
    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null

    @Synchronized
    fun getOrCreateEngine(): FlutterEngine {
        engine?.let { return it }
        val created = FlutterEngine(this)
        engine = created
        channel = MethodChannel(created.dartExecutor.binaryMessenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "start" -> {
                            val intent = Intent(this@DownloadApplication, BackgroundDownloadService::class.java).apply {
                                putExtra("seeding", call.argument<Boolean>("seeding") == true)
                                putExtra("title", requireNotNull(call.argument<String>("title")))
                                putExtra("text", requireNotNull(call.argument<String>("text")))
                            }
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                startForegroundService(intent)
                            } else {
                                startService(intent)
                            }
                            result.success(null)
                        }
                        "stop" -> {
                            stopService(Intent(this@DownloadApplication, BackgroundDownloadService::class.java))
                            result.success(null)
                        }
                        "openSettings" -> {
                            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                data = Uri.parse("package:$packageName")
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            })
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("background_service_failed", error.message, null)
                }
            }
        }
        EventChannel(created.dartExecutor.binaryMessenger, "com.animemaster.app/metered")
            .setStreamHandler(MeteredNetworkMonitor(getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager))
        created.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        return created
    }

    fun pauseDownloads() {
        channel?.invokeMethod("pauseAll", null)
    }

    companion object {
        const val CHANNEL = "com.animemaster.app/background_download"
    }
}

private class MeteredNetworkMonitor(private val connectivity: ConnectivityManager) : EventChannel.StreamHandler {
    private val main = Handler(Looper.getMainLooper())
    private var callback: ConnectivityManager.NetworkCallback? = null

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
        onCancel(null)
        val listener = object : ConnectivityManager.NetworkCallback() {
            fun report() {
                main.post {
                    if (callback === this) {
                        sink.success(runCatching {
                            connectivity.activeNetwork == null || connectivity.isActiveNetworkMetered
                        }.getOrDefault(true))
                    }
                }
            }

            override fun onAvailable(network: Network) = report()
            override fun onLost(network: Network) = report()
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = report()
        }
        callback = listener
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                connectivity.registerDefaultNetworkCallback(listener)
            } else {
                connectivity.registerNetworkCallback(NetworkRequest.Builder().build(), listener)
            }
            listener.report()
        } catch (_: Exception) {
            sink.success(true)
        }
    }

    override fun onCancel(arguments: Any?) {
        callback?.let { runCatching { connectivity.unregisterNetworkCallback(it) } }
        callback = null
    }
}
