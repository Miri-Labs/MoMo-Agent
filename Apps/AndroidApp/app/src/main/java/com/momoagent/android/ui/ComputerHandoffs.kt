package com.momoagent.android.ui

import com.momoagent.android.data.AgentRun
import com.momoagent.android.data.ConversationWork

private val AgentRun.waitingForComputer: Boolean
    get() = status == "waiting_for_computer" || waitReason == "computer" || waitReason == "computer_human"

internal data class ComputerHandoff(val detail: String?)

/** Mac can request a handoff without issuing a control prompt. Never invent a prompt ID. */
internal fun computerHandoffs(runs: Collection<AgentRun>, works: List<ConversationWork>): List<ComputerHandoff> {
    val represented = mutableSetOf<String>()
    return buildList {
        runs.sortedBy { it.createdAt ?: 0.0 }.forEach { run ->
            if (run.isTerminal) return@forEach
            val explicit = run.pendingControls.orEmpty().any { it.kind == "computer" }
            if (!run.waitingForComputer && !explicit) return@forEach
            run.workID?.takeIf { it.isNotBlank() }?.let(represented::add)
            if (!explicit) add(ComputerHandoff(run.title))
        }
        works.forEach { work ->
            if (work.reportState != "reported" && work.waitReason == "computer_human" &&
                represented.add(work.workID?.takeIf { it.isNotBlank() } ?: work.id)
            ) {
                add(ComputerHandoff(work.title?.takeIf { it.isNotBlank() } ?: work.summary))
            }
        }
    }
}
