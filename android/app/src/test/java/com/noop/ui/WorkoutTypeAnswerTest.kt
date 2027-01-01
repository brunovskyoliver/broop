package com.noop.ui

import org.junit.Assert.assertEquals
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
}
