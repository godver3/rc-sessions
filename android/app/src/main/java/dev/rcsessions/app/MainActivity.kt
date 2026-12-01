package dev.rcsessions.app

import android.Manifest
import android.content.Intent
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import dev.rcsessions.app.ui.AppRoot

class MainActivity : ComponentActivity() {
    companion object {
        /** The chat on screen, so its own notifications aren't shown. */
        @Volatile var viewingSessionId: String? = null
    }

    private val store: SessionStore by viewModels()
    private val askNotifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) { store.registerPush() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        handle(intent)
        if (BuildConfig.HAS_FCM) {
            Push.ensureChannel(this)
            if (Build.VERSION.SDK_INT >= 33) askNotifications.launch(Manifest.permission.POST_NOTIFICATIONS) else store.registerPush()
        }
        setContent { AppRoot(store) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handle(intent)
    }

    private fun handle(intent: Intent?) {
        intent ?: return
        intent.data?.let { store.configure(it) }
        intent.getStringExtra("sessionId")?.let { store.openFromNotification = it }
        if (intent.hasExtra("noteId")) store.openNotesFromNotification = true
    }
}
