package com.polar176hz.polar_ppg_recorder

import android.content.Context
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Keep the Dart isolate alive when the activity is recreated or the
        // user leaves the app during a 24 h scheduled recording.
        val cache = FlutterEngineCache.getInstance()
        if (!cache.contains(ENGINE_ID)) {
            cache.put(ENGINE_ID, flutterEngine)
        }
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        FlutterEngineCache.getInstance().get(ENGINE_ID)

    companion object {
        private const val ENGINE_ID = "polar_ppg_engine"
    }
}
