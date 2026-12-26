package app.nominal.remote

import android.content.Context
import android.os.Bundle
import android.view.View
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // With a keyboard Android draws a coloured frame around the view that has the focus: here that is the whole app
        findViewById<View>(FLUTTER_VIEW_ID)?.defaultFocusHighlightEnabled = false
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine = (application as App).engine

    override fun shouldDestroyEngineWithHost() = false
}
