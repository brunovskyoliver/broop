package com.noop.data

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.lang.reflect.Proxy

class WorkoutReplacementDataSafetyTest {

    private data class Call(val name: String, val args: List<Any?>)

    /** The calls that touch workout history. Keeping the wearer's type answer reads and writes beside them. */
    private fun List<Call>.history() = map { it.name }
        .filter { it !in setOf("pairedDevices", "workoutTypeLabels", "upsertWorkoutTypeLabel") }

    private fun row(
        deviceId: String,
        sport: String,
        source: String,
        startTs: Long = 1_000L,
    ) = WorkoutRow(
        deviceId = deviceId,
        startTs = startTs,
        endTs = startTs + 900L,
        sport = sport,
        source = source,
    )

    @Test fun detectedReplacementWriteFailureLeavesLegacyRowUntouched() = runBlocking {
        val calls = mutableListOf<Call>()
        var legacyRowPresent = true
        val repo = WhoopRepository(
            dao(calls, onDeleteBySport = { legacyRowPresent = false }, failUpsert = true),
        )
        val legacy = row("whoop-archived-noop", "detected", "whoop-archived-noop")
        val manual = row("whoop-active", "Running", "manual")

        var threw = false
        try {
            repo.saveManualWorkout(manual, replacing = legacy)
        } catch (_: IllegalStateException) {
            threw = true
        }

        assertTrue("the failed replacement write must be reported", threw)
        assertTrue("the legacy row must not be deleted before replacement succeeds", legacyRowPresent)
        assertEquals(listOf("upsertWorkouts"), calls.history())
    }

    @Test fun detectedReplacementWritesThenMarksAndDeletesTheOriginal() = runBlocking {
        val calls = mutableListOf<Call>()
        val repo = WhoopRepository(dao(calls))
        val legacy = row("whoop-archived-noop", "detected", "whoop-archived-noop")
        val manual = row("whoop-active", "Running", "manual")

        repo.saveManualWorkout(manual, replacing = legacy)

        assertEquals(
            listOf("upsertWorkouts", "insertDismissed", "deleteWorkoutsBySport"),
            calls.history(),
        )
        assertEquals("whoop-archived-noop", calls.last().args[0])
    }

    @Test fun relabelDeletesTheActualArchivedComputedNamespace() = runBlocking {
        val calls = mutableListOf<Call>()
        val repo = WhoopRepository(dao(calls))
        val legacy = row("whoop-archived-noop", "detected", "whoop-archived-noop")

        repo.relabelDetected(legacy, sport = "Running", strapDeviceId = "whoop-active")

        assertEquals(
            listOf("upsertWorkouts", "insertDismissed", "deleteWorkoutsBySport"),
            calls.history(),
        )
        assertEquals("whoop-archived-noop", calls.last().args[0])
        assertEquals("detected", calls.last().args[1])
        assertEquals(legacy.startTs, calls.last().args[2])
        @Suppress("UNCHECKED_CAST")
        val marker = (calls.single { it.name == "insertDismissed" }.args[0] as List<DismissedWorkout>).single()
        assertEquals("whoop-archived-noop", marker.deviceId)
        assertEquals(legacy.startTs, marker.startTs)
        assertEquals(legacy.endTs, marker.endTs)
        @Suppress("UNCHECKED_CAST")
        val inserted = (calls.single { it.name == "upsertWorkouts" }.args[0] as List<WorkoutRow>).single()
        assertEquals("whoop-active", inserted.deviceId)
        assertEquals("manual", inserted.source)
        assertEquals("Running", inserted.sport)
    }

    @Test fun movedManualEditWritesReplacementBeforeDeletingOriginal() = runBlocking {
        val calls = mutableListOf<Call>()
        val repo = WhoopRepository(dao(calls))
        val original = row("whoop-active", "Running", "manual")
        val moved = original.copy(startTs = original.startTs + 60L, endTs = original.endTs + 60L)

        repo.saveManualWorkout(moved, replacing = original)

        assertEquals(listOf("upsertWorkouts", "deleteWorkoutByKey"), calls.history())
    }

    @Test fun movedManualWriteFailureLeavesOriginalUntouched() = runBlocking {
        val calls = mutableListOf<Call>()
        var originalPresent = true
        val repo = WhoopRepository(
            dao(calls, onDeleteByKey = { originalPresent = false }, failUpsert = true),
        )
        val original = row("whoop-active", "Running", "manual")
        val moved = original.copy(startTs = original.startTs + 60L, endTs = original.endTs + 60L)

        var threw = false
        try {
            repo.saveManualWorkout(moved, replacing = original)
        } catch (_: IllegalStateException) {
            threw = true
        }

        assertTrue("the failed replacement write must be reported", threw)
        assertTrue("the original manual row must survive a failed replacement write", originalPresent)
        assertEquals(listOf("upsertWorkouts"), calls.history())
    }

    private fun dao(
        calls: MutableList<Call>,
        onDeleteBySport: () -> Unit = {},
        onDeleteByKey: () -> Unit = {},
        failUpsert: Boolean = false,
    ): WhoopDao = Proxy.newProxyInstance(
        WhoopDao::class.java.classLoader,
        arrayOf(WhoopDao::class.java),
    ) { _, method, args ->
        calls += Call(method.name, args?.toList().orEmpty())
        when (method.name) {
            "upsertWorkouts" -> if (failUpsert) throw IllegalStateException("write failed") else Unit
            "insertDismissed", "upsertWorkoutTypeLabel" -> Unit
            "workoutTypeLabels" -> emptyList<WorkoutTypeLabel>()
            "pairedDevices" -> emptyList<PairedDeviceRow>()
            "deleteWorkoutsBySport" -> {
                onDeleteBySport()
                Unit
            }
            "deleteWorkoutByKey" -> {
                onDeleteByKey()
                Unit
            }
            else -> throw AssertionError("unexpected DAO call ${method.name}")
        }
    } as WhoopDao
}
