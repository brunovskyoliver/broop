package com.noop.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.noop.R

/**
 * What the wearer can say a detected session was, in the order the question offers it. Deliberately the
 * classifier's own types plus "not a workout": a finer sport goes through Edit or Re-label. Twin of Swift
 * `WorkoutTypeAnswer`.
 */
enum class WorkoutTypeAnswer(val token: String) {
    STRENGTH("strength"), WALK("walk"), RUN("run"), CYCLE("cycle"), OTHER("other"), NOT_WORKOUT("notWorkout");

    /** The stored sport for the answer, null for "not a workout". "Other" stores the generic "Workout". */
    val sport: String?
        get() = when (this) {
            STRENGTH, WALK, RUN, CYCLE -> WorkoutAutoDetect.sportFor(token)
            OTHER -> "Workout"
            NOT_WORKOUT -> null
        }
}

/** Sport names are stored English and shown as stored, like everywhere else in this app. */
@Composable
private fun title(answer: WorkoutTypeAnswer): String = when (answer) {
    WorkoutTypeAnswer.OTHER -> uiString(R.string.onboarding_other)
    WorkoutTypeAnswer.NOT_WORKOUT -> uiString(R.string.l10n_auto_workout_nudge_not_a_workout_15c5f784)
    else -> answer.sport.orEmpty()
}

/** "What was this?" with one button per answer. One tap answers; the detector's guess is the filled one. */
@Composable
internal fun WorkoutTypeQuestion(guess: String?, onAnswer: (WorkoutTypeAnswer) -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(uiString(R.string.workout_type_question), style = NoopType.headline, color = Palette.textPrimary)
        WorkoutTypeAnswer.entries.chunked(2).forEach { pair ->
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                pair.forEach { answer ->
                    val label = title(answer)
                    if (answer.token == guess) {
                        Button(
                            onClick = { onAnswer(answer) }, modifier = Modifier.weight(1f),
                            colors = ButtonDefaults.buttonColors(
                                containerColor = Palette.accent, contentColor = Palette.surfaceBase),
                        ) { Text(label, maxLines = 1) }
                    } else {
                        OutlinedButton(onClick = { onAnswer(answer) }, modifier = Modifier.weight(1f)) {
                            Text(label, maxLines = 1, color = Palette.textSecondary)
                        }
                    }
                }
            }
        }
    }
}
