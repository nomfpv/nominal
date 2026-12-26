package app.nominal.remote

import android.annotation.SuppressLint
import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** Holds the one engine of the app: it goes on when the window is swiped away, as long as [StayConnected] runs. */
class App : Application() {
    val engine: FlutterEngine by lazy {
        FlutterEngine(this).also {
            MethodChannel(it.dartExecutor.binaryMessenger, "nominal/background").setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> result.success(StayConnected.start(this, call.argument<String>("text").orEmpty()))
                    "stop" -> result.success(stopService(Intent(this, StayConnected::class.java)))
                    "unrestricted" -> result.success(getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName))
                    "askUnrestricted" -> result.success(askUnrestricted())
                    else -> result.notImplemented()
                }
            }
            it.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        }
    }

    @SuppressLint("BatteryLife")
    private fun askUnrestricted(): Boolean = runCatching {
        startActivity(
            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
    }.isSuccess
}
