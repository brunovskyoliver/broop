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
}
