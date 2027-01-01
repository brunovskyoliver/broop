package com.noop.ui

import com.noop.R
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.DirectionsRun
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.noop.analytics.AutoWorkoutDetector
import com.noop.analytics.AutoWorkoutDetectorTrace
import com.noop.data.DailyMetric
import com.noop.data.WorkoutRow
import com.noop.notif.WorkoutDetectedPolicy
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

/**
 * AutoWorkoutNudge — the NON-DESTRUCTIVE "looks like a workout" Today card (MVP auto-detect, opt-in).
 *
 * Android twin of the iOS suggestion card. Gated on [NoopPrefs.autoDetectWorkouts] — when off, NOTHING runs
 * and nothing renders. When on, after Today appears (and whenever the data refreshes) it reads the open
 * suggestions from [WorkoutAutoDetect] (the last week of [com.noop.analytics.WorkoutDetector] sessions,
 * minus saved, dismissed and auto-saved spans; 2026-11-18) and surfaces ONE card — the most recent:
 *
 *   "Looks like a workout around <start>–<end> (avg HR <avg>, <dur> min). Save it?"
 *
 * SAVE → [WorkoutAutoDetect.buildRow]: a manual row over the window with the detector's figures, under the
 * suggested sport. DISMISS (× or "Not a workout") → records the window in [AutoWorkoutPrefs]; filtering
 * matches every dismissal store by overlap. The card itself never creates a workout without Save; confident
 * sessions are saved by the analysis pass ([WorkoutAutoDetect.runAutoSave]), not here.
 *
 * Design-Reset compliant: a flat accent-tinted [NoopCard], NoopMetrics tokens, no gold — matching the
 * other Today cards (matches the iOS source exactly).
 */

/** Days of HR history the Test Centre shadow diagnostics cover (the card itself covers
 *  [WorkoutAutoDetect.SUGGESTION_LIFETIME_DAYS]). */
private const val AUTO_DETECT_DAYS_BACK = 2L

/**
 * Compose the same saved-workout source set the Workouts screen/Swift `workoutRows()` expose, then apply
 * the shared cross-source duplicate collapse once. The WHOOP arguments are already natural-key-deduped by
 * [com.noop.data.WhoopRepository.workoutsUnion] / `detectedWorkoutsUnion`; this final pass collapses a
 * physical activity mirrored by another provider without hiding distinct sessions.
 */
internal fun mergeAutoDetectSavedRows(
    whoopRows: List<WorkoutRow>,
    computedRows: List<WorkoutRow>,
    appleRows: List<WorkoutRow>,
    healthConnectRows: List<WorkoutRow>,
    liftingRows: List<WorkoutRow>,
    activityFileRows: List<WorkoutRow>,
): List<WorkoutRow> = WorkoutEditing.dedupCrossSource(
    whoopRows + computedRows + appleRows + healthConnectRows + liftingRows + activityFileRows,
)

/** Shadow ground truth is the already-deduped saved set, excluding legacy detector output. */
internal fun autoDetectLabelledSpans(savedRows: List<WorkoutRow>): List<Pair<Long, Long>> =
    savedRows
        .filter { WorkoutEditing.classify(it.source) != WorkoutSource.DETECTED }
        .map { it.startTs to it.endTs }

/** Compare the published baseline with every proposed shadow alternative in stable order. */
internal fun autoDetectShadowPolicies(): List<Double> =
    (AutoWorkoutDetector.shadowSustainedMinutes + AutoWorkoutDetector.minSustainedMin)
        .distinct()
        .sorted()

@Composable
fun AutoWorkoutNudgeCard(
    viewModel: AppViewModel,
    days: List<DailyMetric>,
) {
    val context = LocalContext.current
    val locale = LocalConfiguration.current.locales[0]
    // Read once — SharedPreferences isn't reactive; when off, the whole feature is invisible + inert.
    val enabled = remember { NoopPrefs.autoDetectWorkouts(context) }
    if (!enabled) return

    // One session at a time: the newest open suggestion, else the newest saved one still on a guess. Both
    // lists are held, so an answer moves to the next session without reading a week of raw streams again.
    var suggestions by remember { mutableStateOf(emptyList<WorkoutAutoDetect.Suggestion>()) }
    var unanswered by remember { mutableStateOf(emptyList<WorkoutRow>()) }
    // Starts answered here. The write runs on the ViewModel's scope and may land after the next load.
    var answered by remember { mutableStateOf(emptySet<Long>()) }
    val workouts by viewModel.workouts.collectAsStateWithLifecycle()
    val typeAnswers by viewModel.typeAnswers.collectAsStateWithLifecycle()

    LaunchedEffect(days, enabled) {
        suggestions = runCatching { openSuggestions(viewModel, context, days) }.getOrDefault(emptyList())
    }
    LaunchedEffect(days, workouts, typeAnswers) {
        unanswered = runCatching {
            WorkoutAutoDetect.awaitingType(viewModel.repo, viewModel.deviceId)
        }.getOrDefault(emptyList())
    }

    val w = suggestions.firstOrNull { it.startSec !in answered }
    val row = if (w != null) null else unanswered.firstOrNull { it.startTs !in answered }
    val start = w?.startSec ?: row?.startTs ?: return
    val end = w?.endSec ?: row?.endTs ?: return
    val guess = if (w != null) w.suggestedClass else row?.suggestedClass
    val timeFormatter = remember(locale) {
        DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withLocale(locale).withZone(ZoneId.systemDefault())
    }
    val dateFormatter = remember(locale) {
        DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale).withZone(ZoneId.systemDefault())
    }
    val from = Instant.ofEpochSecond(start)
    val metrics = WorkoutDetectedPolicy.metricsText(
        WorkoutDetectedPolicy.Candidate(startTs = start, endTs = end, avgHr = w?.avgBpm ?: row?.avgHr, maxHr = null))
    val times = timeFormatter.format(from) + "–" + timeFormatter.format(Instant.ofEpochSecond(end))
    val whenLine = listOf(dateFormatter.format(from), times, metrics).joinToString(" · ")

    NoopCard(tint = Palette.accent) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(
                    Icons.AutoMirrored.Filled.DirectionsRun,
                    contentDescription = null,
                    tint = Palette.accent,
                    modifier = Modifier.size(18.dp),
                )
                Spacer(Modifier.width(8.dp))
                Text(
                    if (w != null) uiString(R.string.l10n_auto_workout_nudge_looks_like_a_workout_e745e403)
                    else uiString(R.string.workout_type_saved),
                    style = NoopType.headline, color = Palette.textPrimary,
                )
            }
            Text(whenLine, style = NoopType.footnote, color = Palette.textSecondary)
            WorkoutTypeQuestion(guess = guess) { answer ->
                // #214: the write belongs to the ViewModel's scope. This card leaves composition at once,
                // which cancels its own scope before a suspend write could commit.
                if (w != null) viewModel.answerSuggestion(w, answer)
                else if (row != null) viewModel.answerWorkoutType(row, answer)
                answered = answered + start
            }
        }
    }
}

/**
 * The card's suggestions, newest first: the open ones from [WorkoutAutoDetect.openSuggestions] (the last
 * [WorkoutAutoDetect.SUGGESTION_LIFETIME_DAYS] days, saved and dismissed spans excluded; sessions that
 * clear the auto-save bar are saved by the analysis pass and leave). Never writes anything. With Workouts
 * Test Centre active, the old detector's trace and shadow comparison are logged too, as before.
 */
private suspend fun openSuggestions(
    viewModel: AppViewModel,
    context: android.content.Context,
    days: List<DailyMetric>,
): List<WorkoutAutoDetect.Suggestion> {
    if (com.noop.testcentre.TestCentre.from(context).active(com.noop.testcentre.TestDomain.WORKOUTS)) {
        runCatching { logAutoDetectShadow(viewModel, context, days) }
    }
    return WorkoutAutoDetect.openSuggestions(context, viewModel.repo, viewModel.deviceId, days)
}

/** Workouts & GPS test mode: the old detector's trace and shadow comparison, as diagnostics only. */
private suspend fun logAutoDetectShadow(
    viewModel: AppViewModel,
    context: android.content.Context,
    days: List<DailyMetric>,
) {
    val nowSec = System.currentTimeMillis() / 1000
    val fromSec = nowSec - AUTO_DETECT_DAYS_BACK * 86_400L
    val repo = viewModel.repo
    val hr = repo.hrSamplesUnion(viewModel.deviceId, fromSec, nowSec, limit = 200_000)
    if (hr.size < 2) return
    val restingHr = days.lastOrNull { it.restingHr != null }?.restingHr
    val savedRows = WorkoutAutoDetect.savedRows(repo, viewModel.deviceId, fromSec, nowSec)
    val saved = savedRows.map { it.startTs to it.endTs }
    val gravity = repo.gravitySamplesUnion(viewModel.deviceId, fromSec, nowSec)
    val maxHR = ProfileStore.from(context).hrMax.takeIf { it > 0 }
    val (_, trace) = AutoWorkoutDetectorTrace.detectTrace(
        hr = hr,
        restingHR = restingHr,
        gravity = gravity,
        savedWorkouts = saved,
        maxHR = maxHR,
        path = "autoDetect",
    )
    for (line in trace) viewModel.ble.externalLog(line, com.noop.testcentre.TestDomain.WORKOUTS)

    // #2187 PR 1: evaluate the published 12-minute baseline plus proposed 10/15 alternatives in SHADOW.
    // Use the exact same detector and inputs as the published 12-minute path, but do not feed either
    // result into the card, persistence, or downstream scoring. Compare against real saved sessions
    // (manual/imported); legacy computed rows are deliberately not labels. Aggregate local log lines
    // are the only output and are emitted only while Workouts Test Centre is explicitly active.
    val labelledSpans = autoDetectLabelledSpans(savedRows)
    for (policy in autoDetectShadowPolicies()) {
        val shadow = AutoWorkoutDetector.detect(
            hr = hr,
            restingHR = restingHr,
            gravity = emptyList(), // preserve the published HR-only input contract in shadow
            savedWorkouts = emptyList(), // labels must remain visible to the comparison
            minimumSustainedMinutes = policy,
        )
        viewModel.ble.externalLog(
            AutoWorkoutDetectorTrace.shadowComparisonLine(
                policy,
                shadow,
                labelledSpans,
                hrForObservability = hr,
            ),
            com.noop.testcentre.TestDomain.WORKOUTS,
        )
    }
}
