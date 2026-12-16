package com.momoagent.android.ui

import com.momoagent.android.data.AgentControl
import com.momoagent.android.data.AgentRun
import com.momoagent.android.data.ConversationSnapshot
import com.momoagent.android.data.ConversationWork
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Test

class ComputerHandoffsTest {
    @Test
    fun macSnapshotDoesNotNeedPendingControls() {
        val snapshot = Json.decodeFromString<ConversationSnapshot>("""
            {"conversation_id":"c","runs":[
              {"run_id":"1","status":"waiting_for_computer","pending_controls":[],"title":"status"},
              {"run_id":"2","wait_reason":"computer","title":"reason"},
              {"run_id":"3","wait_reason":"computer_human","title":"human","work_id":"w"},
              {"run_id":"4","status":"completed","wait_reason":"computer"}
            ],"background_work":[
              {"id":"a","work_id":"w","wait_reason":"computer_human"},
              {"id":"b","wait_reason":"computer_human","summary":"background"},
              {"id":"c","wait_reason":"computer_human","report_state":"reported"},
              {"id":"d","wait_reason":"computer_task"}
            ]}
        """.trimIndent())
        assertEquals(listOf("status", "reason", "human", "background"),
            computerHandoffs(snapshot.runs, snapshot.backgroundWork).map { it.detail })
    }

    @Test
    fun explicitComputerCardDoesNotDuplicateButUnrelatedApprovalDoesNotHideHandoff() {
        val run = AgentRun("r", workID = "w", waitReason = "computer", title = "desktop",
            pendingControls = listOf(AgentControl("p", kind = "computer")))
        val works = listOf(ConversationWork("w", waitReason = "computer_human"))
        assertEquals(emptyList<ComputerHandoff>(), computerHandoffs(listOf(run), works))
        val approval = run.copy(pendingControls = listOf(AgentControl("p", kind = "approval")))
        assertEquals(listOf(ComputerHandoff("desktop")), computerHandoffs(listOf(approval), works))
    }
}
