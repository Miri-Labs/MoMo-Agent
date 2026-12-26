package com.momoagent.android

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.momoagent.android.data.AgentLink
import com.momoagent.android.data.parseAgentLink
import com.momoagent.android.ui.MoMoApp
import com.momoagent.android.ui.MoMoTheme

internal fun internalLink(action: String?, data: String?): String? {
    if (action != Intent.ACTION_VIEW || data == null) return null
    return when (parseAgentLink(data)) {
        is AgentLink.Memory, is AgentLink.Recording -> data
        else -> null
    }
}

class MainActivity : ComponentActivity() {
    private var pendingLink by mutableStateOf<String?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        pendingLink = if (savedInstanceState == null) internalLink(intent?.action, intent?.dataString)
        else savedInstanceState.getString(PENDING_LINK)
        enableEdgeToEdge()
        setContent {
            MoMoTheme {
                MoMoApp(pendingLink = pendingLink, onLinkConsumed = { if (pendingLink == it) pendingLink = null })
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        internalLink(intent.action, intent.dataString)?.let { pendingLink = it }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString(PENDING_LINK, pendingLink)
        super.onSaveInstanceState(outState)
    }

    private companion object {
        const val PENDING_LINK = "pendingAgentLink"
    }
}
