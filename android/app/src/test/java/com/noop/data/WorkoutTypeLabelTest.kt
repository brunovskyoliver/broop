package com.noop.data

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test
import java.lang.reflect.Proxy

/**
 * The wearer's answers about their sessions (v45 -> v46). `WhoopDatabaseUpgradeTest` runs the migration
 * and `SchemaOracleTest` pins the shape; this covers the repository's rule about the first guess. Swift
 * twin: `WorkoutTypeLabelStoreTests`.
 */
class WorkoutTypeLabelTest {

    private val stored = LinkedHashMap<Pair<String, Long>, WorkoutTypeLabel>()
    private val repo = WhoopRepository(
        Proxy.newProxyInstance(WhoopDao::class.java.classLoader, arrayOf(WhoopDao::class.java)) { _, method, args ->
            when (method.name) {
                "workoutTypeLabels" -> stored.values.filter {
                    it.deviceId == args[0] && it.startTs >= args[1] as Long && it.startTs <= args[2] as Long
                }
                "upsertWorkoutTypeLabel" -> {
                    val row = args[0] as WorkoutTypeLabel
                    stored[row.deviceId to row.startTs] = row
                    Unit
                }
                "pairedDevices" -> emptyList<PairedDeviceRow>()
                "deleteWorkoutTypeLabel" -> { stored.remove((args[0] as String) to (args[1] as Long)); Unit }
                "upsertWorkouts", "deleteWorkoutByKey", "deleteWorkoutsBySport", "insertDismissed" -> Unit
                else -> throw UnsupportedOperationException(method.name)
            }
        } as WhoopDao,
    )

    private fun label(sport: String?, guess: String? = null, confidence: Double? = null, at: Long = 1) =
        WorkoutTypeLabel("a", 100, 700, sport, guess, confidence, at)

    @Test
    fun aLaterAnswerReplacesTheTypeAndKeepsTheFirstGuess() = runBlocking {
        repo.recordWorkoutTypeLabel(label("Walking", confidence = 0.2))   // the guess was "other"
        repo.recordWorkoutTypeLabel(label("Running", "run", 0.9, at = 2))
        assertEquals(listOf(label("Running", confidence = 0.2, at = 2)), stored.values.toList())
    }

    @Test
    fun anAnswerWithNoKnownGuessTakesALaterOne() = runBlocking {
        repo.recordWorkoutTypeLabel(label("Walking"))
        repo.recordWorkoutTypeLabel(label(null, "walk", 0.5, at = 2))
        assertEquals(listOf(label(null, "walk", 0.5, at = 2)), stored.values.toList())
    }

    private val guessed = WorkoutRow("a", 100, 700, "Strength Training", "manual",
                                     suggestedClass = "strength", suggestedClassConfidence = 0.3)

    /** Edits answer too, twice in a row, and the first guess survives both. */
    @Test
    fun changingTheSportInTheEditDialogIsAnAnswer() = runBlocking {
        val first = guessed.copy(sport = "Rowing", suggestedClass = null, suggestedClassConfidence = null)
        repo.saveManualWorkout(first, replacing = guessed)
        repo.saveManualWorkout(first.copy(sport = "Running"), replacing = first)
        val label = stored.values.single()
        assertEquals(listOf("Running", "strength", 0.3), listOf(label.sport, label.suggestedClass, label.suggestedClassConfidence))
    }

    @Test
    fun typedWorkoutsAndEditsThatNameNoTypeAreNotAnswers() = runBlocking {
        val typed = guessed.copy(sport = "Running", suggestedClass = null, suggestedClassConfidence = null)
        repo.saveManualWorkout(typed.copy(sport = "Walking"), replacing = typed)
        repo.saveManualWorkout(guessed.copy(sport = "Workout"), replacing = guessed)
        assertEquals(emptyList<WorkoutTypeLabel>(), stored.values.toList())
    }

    @Test
    fun relabellingALegacyDetectedRowIsAnAnswer() = runBlocking {
        repo.relabelDetected(guessed.copy(deviceId = "a-noop", sport = "detected", source = "a-noop", suggestedClass = "walk"),
                             "Running", strapDeviceId = "a")
        val label = stored.values.single()
        assertEquals(listOf("a", "Running", "walk"), listOf(label.deviceId, label.sport, label.suggestedClass))
    }

    /** A guess of "other" has no class, only a confidence. Imports and typed rows are never guesses. */
    @Test
    fun whatCountsAsAGuess() {
        assertEquals(true, WhoopRepository.isTypeGuess(guessed))
        assertEquals(true, WhoopRepository.isTypeGuess(guessed.copy(suggestedClass = null)))
        assertEquals(true, WhoopRepository.isTypeGuess(guessed.copy(source = "a-noop", suggestedClass = null, suggestedClassConfidence = null)))
        assertEquals(false, WhoopRepository.isTypeGuess(guessed.copy(suggestedClass = null, suggestedClassConfidence = null)))
        assertEquals(false, WhoopRepository.isTypeGuess(guessed.copy(source = "apple-health")))
    }

    /** The dialog files its row under "my-whoop" even when the original and its answer sit under a strap id. */
    @Test
    fun anEditedAnswerKeepsItsStrapAndMovesWithTheWorkout() = runBlocking {
        repo.recordWorkoutType(guessed, "Strength Training", "a")
        repo.saveManualWorkout(guessed.copy(deviceId = "my-whoop", startTs = 160, endTs = 640), replacing = guessed)
        repo.saveManualWorkout(guessed.copy(deviceId = "my-whoop", startTs = 160, endTs = 640, sport = "Running"),
                               replacing = guessed.copy(startTs = 160, endTs = 640))
        val label = stored.values.single()
        assertEquals(listOf("a", 160L, 640L, "Running", "strength"),
                     listOf(label.deviceId, label.startTs, label.endTs, label.sport, label.suggestedClass))
    }

    @Test
    fun editingOnlyTheTimesOfAnUnansweredWorkoutIsNoAnswer() = runBlocking {
        repo.saveManualWorkout(guessed.copy(endTs = 640), replacing = guessed)
        assertEquals(emptyList<WorkoutTypeLabel>(), stored.values.toList())
    }
}
