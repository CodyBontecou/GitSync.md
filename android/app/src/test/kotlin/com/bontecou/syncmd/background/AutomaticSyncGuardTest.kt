package com.bontecou.syncmd.background

import android.app.ApplicationExitInfo
import com.google.common.truth.Truth.assertThat
import com.google.common.truth.Truth.assertWithMessage
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.Test
import java.util.concurrent.CountDownLatch

class AutomaticSyncGuardTest {
    private val saved = java.util.concurrent.ConcurrentHashMap<String, String>()
    private val store = object : AutomaticSyncGuardStore {
        override fun read() = saved.toMap()
        override fun write(values: Map<String, String?>): Boolean {
            values.forEach { (key, value) -> if (value == null) saved.remove(key) else saved[key] = value }
            return true
        }
    }
    /** A process: same saved values, its own pid. */
    private fun process(version: Int = 20, boot: Int = 7, pid: Int = 100) = AutomaticSyncGuard(store, version, pid, { boot }, { 1_000L })
    private fun AutomaticSyncGuard.start(exit: PreviousExit, on: Boolean = true) = processStarted({ exit }, { on })
    private val crash = PreviousExit.Reason(ApplicationExitInfo.REASON_CRASH)

    @Test fun onlyCrashNativeCrashAnrAndLowMemoryExitsPause() {
        val pausing = setOf(ApplicationExitInfo.REASON_CRASH, ApplicationExitInfo.REASON_CRASH_NATIVE, ApplicationExitInfo.REASON_ANR, ApplicationExitInfo.REASON_LOW_MEMORY)
        val others = listOf(ApplicationExitInfo.REASON_UNKNOWN, ApplicationExitInfo.REASON_EXIT_SELF, ApplicationExitInfo.REASON_SIGNALED,
            ApplicationExitInfo.REASON_INITIALIZATION_FAILURE, ApplicationExitInfo.REASON_PERMISSION_CHANGE, ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE,
            ApplicationExitInfo.REASON_USER_REQUESTED, ApplicationExitInfo.REASON_USER_STOPPED, ApplicationExitInfo.REASON_DEPENDENCY_DIED, ApplicationExitInfo.REASON_OTHER,
            ApplicationExitInfo.REASON_FREEZER, ApplicationExitInfo.REASON_PACKAGE_STATE_CHANGE, ApplicationExitInfo.REASON_PACKAGE_UPDATED)
        for (reason in pausing + others) {
            saved.clear(); process().begin("/vault")
            val next = process(pid = 101); next.start(PreviousExit.Reason(reason))
            assertWithMessage("reason $reason").that(next.pause() != null).isEqualTo(reason in pausing)
            assertWithMessage("the marker is used once").that(saved.keys.none { it.startsWith("run:") }).isTrue()
        }
    }

    @Test fun aRebootLeavesNoExitRecordAndDoesNotPause() {
        process().begin("/vault")
        assertThat(process(boot = 8).start(PreviousExit.Unrecorded)).isNull()
        assertThat(process().pause()).isNull()
    }

    @Test fun beforeExitReasonsOnlyAnUnexplainedDeathInTheSameBootPauses() {
        process().begin("/vault")
        assertThat(process(boot = 8).start(PreviousExit.Unsupported)).isNull()
        process().begin("/vault")
        assertThat(process().start(PreviousExit.Unsupported)?.vault).isEqualTo("/vault")
    }

    @Test fun theCrashIsAnnouncedUntilSeenAndStaysPausedUntilResumed() {
        process(pid = 41).begin("/vault\nwith a line break")
        var asked: AutomaticRunMarker? = null
        process(pid = 42).processStarted({ asked = it; crash }, { true })
        assertThat(asked).isEqualTo(AutomaticRunMarker("/vault\nwith a line break", 1_000, 41, 20, 7))
        assertThat(process().pause()).isEqualTo(AutomaticSyncPause("/vault\nwith a line break", 1_000, announce = true))
        process().noticeSeen()
        assertThat(process().start(crash)).isNull()
        assertThat(process().pause()?.announce).isFalse()
        process().resume()
        assertThat(saved).isEmpty()
        assertThat(process().start(crash)).isNull()
        assertThat(process().pause()).isNull()
    }

    @Test fun anAppUpdateLiftsThePauseAndIsNotACrash() {
        process().begin("/vault")
        assertThat(process(version = 21).start(crash)).isNull()
        process(version = 21).begin("/vault"); process(version = 21).start(crash)
        assertThat(process().pause()).isNotNull()
        process(version = 22).start(crash)
        assertThat(process().pause()).isNull()
    }

    @Test fun nothingIsPausedWhenNothingSyncsAutomatically() {
        process().begin("/vault")
        assertThat(process().start(crash, on = false)).isNull()
        assertThat(saved).isEmpty()
    }

    @Test fun successAndFailureClearTheMarker() = runBlocking<Unit> {
        process().during("/vault") { assertThat(saved).hasSize(1) }
        assertThat(saved).isEmpty()
        assertThat(runCatching { process().during("/vault") { error("Pull failed") } }.exceptionOrNull()).hasMessageThat().isEqualTo("Pull failed")
        assertThat(saved).isEmpty()
    }

    /** WorkManager stops the worker, the Git call doesn't return, and the system kills the process later. */
    @Test fun aNormalWorkerCancellationClearsTheMarkerWhileGitWorkIsStillBlocked() = runBlocking<Unit> {
        val started = CompletableDeferred<Unit>(); val blocked = CountDownLatch(1)
        val worker = launch(Dispatchers.Default) {
            process().during("/vault") { withContext(Dispatchers.IO) { started.complete(Unit); blocked.await() } }
        }
        try {
            started.await(); assertThat(saved).hasSize(1)
            worker.cancel()
            withTimeout(5_000) { while (saved.isNotEmpty()) delay(5) }
            assertThat(worker.isCompleted).isFalse()
            assertThat(process().start(PreviousExit.Reason(ApplicationExitInfo.REASON_LOW_MEMORY))).isNull()
        } finally { blocked.countDown(); worker.cancelAndJoin() }
    }
}
