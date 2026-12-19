package com.momoagent.android.remote

import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.DesktopFrameReceipt
import java.io.IOException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

/** Mac acknowledges cumulatively. Keep one request in flight and only the newest receipt, never the JPEG. */
internal class DesktopFrameAcks(
    scope: CoroutineScope,
    send: suspend (AgentConnection, DesktopFrameReceipt) -> Unit,
) {
    private val pending = Channel<Pair<AgentConnection, DesktopFrameReceipt>>(Channel.CONFLATED)

    init {
        scope.launch(Dispatchers.IO) {
            for ((route, receipt) in pending) {
                ensureActive()
                try {
                    send(route, receipt)
                } catch (_: IOException) {
                    // A replaced stream returns 409; subsequent cumulative receipts cover transient loss.
                    ensureActive()
                }
            }
        }
    }

    fun offer(route: AgentConnection, streamID: String, sequence: Int) {
        pending.trySend(route to DesktopFrameReceipt(streamID, sequence))
    }
}
