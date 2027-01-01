package com.noop.ui

import com.noop.data.WorkoutRow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The answers store the same sports as the Swift `WorkoutTypeAnswer`. */
class WorkoutTypeAnswerTest {
    @Test
    fun storedSports() {
        assertEquals(
            listOf("Strength Training", "Walking", "Running", "Cycling", "Workout", null),
            WorkoutTypeAnswer.entries.map { it.sport },
        )
    }

    private val guess = WorkoutRow("a", 100, 700, "Strength Training", "manual", durationS = 600.0,
                                   suggestedClass = "strength", suggestedClassConfidence = 0.3)
    private val typed = guess.copy(startTs = 800, endTs = 900, suggestedClass = null, suggestedClassConfidence = null)

    /** An edit that leaves the sport alone confirms nothing. */
    @Test
    fun editingTheTimesKeepsTheGuess() {
        val sheet = typed.copy(startTs = 100, endTs = 640)
        assertEquals("strength", WorkoutEditing.preservingCaptured(sheet, guess).suggestedClass)
        assertNull(WorkoutEditing.preservingCaptured(sheet.copy(sport = "Rowing"), guess).suggestedClass)
    }

    @Test
    fun mergingGuessesIsStillAGuess() {
        val other = guess.copy(startTs = 800, endTs = 900)
        assertEquals("strength", WorkoutMerge.merge(listOf(guess, other))?.suggestedClass)
        assertNull(WorkoutMerge.merge(listOf(guess, typed))?.suggestedClass)
        assertNull(WorkoutMerge.merge(listOf(guess, other), sport = "Rowing")?.suggestedClass)
    }
}
