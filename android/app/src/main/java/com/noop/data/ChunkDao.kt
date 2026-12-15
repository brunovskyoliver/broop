package com.noop.data

import androidx.room.withTransaction
import com.noop.data.RawStream.*
import com.noop.data.RawChunks.hour

/** A read sees a single snapshot even when the maintenance worker moves an hour between tiers. */
internal class ChunkDao(private val room: WhoopDatabase, private val hot: WhoopDao) : WhoopDao by hot {
    private val db get() = room.openHelper.writableDatabase

    private fun keys(stream: RawStream, id: String, from: Long, to: Long, reverse: Boolean = false): List<Long> {
        if (to < from) return emptyList()
        return db.query("SELECT hourStart FROM rawChunk WHERE stream=? AND deviceId=? AND hourStart BETWEEN ? AND ? " +
            "ORDER BY hourStart " + if (reverse) "DESC" else "ASC", arrayOf(stream.code, id, hour(from), hour(to))).use { c ->
            buildList { while (c.moveToNext()) add(c.getLong(0)) }
        }
    }

    private fun total(stream: RawStream) = db.query("SELECT SUM(n) FROM rawChunk WHERE stream=${stream.code}")
        .use { it.moveToFirst(); it.getInt(0) }

    private fun witness(stream: RawStream, id: String, from: Long, to: Long): GravityWitness {
        var count = 0
        var max = 0L
        db.query("SELECT hourStart,n,maxTs FROM rawChunk WHERE stream=? AND deviceId=? AND hourStart BETWEEN ? AND ?",
            arrayOf(stream.code, id, hour(from), hour(to))).use { c ->
            while (c.moveToNext()) {
                val start = c.getLong(0)
                if (start >= from && c.getLong(2) <= to) {
                    count += c.getInt(1)
                    max = maxOf(max, c.getLong(2))
                } else for (row in RawChunks.read(db, stream, id, start)) {
                    val ts = row[0] as Long
                    if (ts in from..to) {
                        count++
                        max = maxOf(max, ts)
                    }
                }
            }
        }
        return GravityWitness(count, max)
    }

    private fun RawRow.int(i: Int) = (this[i] as Long).toInt()
    private fun RawRow.optional(i: Int) = (this[i] as Long?)?.toInt()
    private fun RawRow.step(id: String) = StepSample(id, this[0] as Long, int(1), optional(2))
    private fun RawRow.hr(id: String) = HrSample(id, this[0] as Long, int(1), int(2))

    private fun <T> merge(
        stream: RawStream, id: String, from: Long, to: Long, limit: Int,
        hotRows: List<T>, ts: (T) -> Long, convert: RawRow.() -> T,
    ): List<T> {
        val hours = keys(stream, id, from, to)
        if (hours.isEmpty()) return hotRows
        val cap = if (limit < 0) Int.MAX_VALUE else limit
        val result = ArrayList<T>()
        var i = 0
        for (start in hours) {
            if (result.size >= cap) break
            for (row in RawChunks.read(db, stream, id, start)) {
                val t = row[0] as Long
                if (t !in from..to) continue
                while (i < hotRows.size && ts(hotRows[i]) < t && result.size < cap) result.add(hotRows[i++])
                if (result.size == cap) return result
                // The only overlap is optical HR fallback. A measured second wins.
                if (i < hotRows.size && ts(hotRows[i]) == t) i++
                result.add(row.convert())
            }
        }
        while (i < hotRows.size && result.size < cap) result.add(hotRows[i++])
        return result
    }

    private suspend fun <T, R> write(
        stream: RawStream, rows: List<T>, id: (T) -> String, ts: (T) -> Long, insert: suspend (List<T>) -> R,
    ): R = room.withTransaction {
        for ((device, batch) in rows.groupBy(id)) {
            val starts = batch.mapTo(mutableSetOf()) { hour(ts(it)) }
            for (start in keys(stream, device, starts.min(), starts.max())) {
                if (start in starts) RawChunks.open(db, stream, device, start)
            }
        }
        insert(rows)
    }

    override suspend fun insertHr(rows: List<HrSample>) =
        write(HR, rows, { it.deviceId }, { it.ts }, hot::insertHr)

    override suspend fun countHr() = room.withTransaction { hot.countHr() + total(HR) }

    override suspend fun deleteHrFor(deviceId: String) = room.withTransaction {
        db.delete("rawChunk", "stream=? AND deviceId=?", arrayOf(HR.code, deviceId))
        hot.deleteHrFor(deviceId)
    }

    override suspend fun reKeyHr(from: String, to: String) = room.withTransaction {
        RawChunks.reopen(db, HR, "deviceId IN (?,?)", from, to)
        hot.reKeyHr(from, to)
    }

    override suspend fun pruneHrByTs(minTs: Long, maxTs: Long) = room.withTransaction {
        RawChunks.reopen(db, HR, "hourStart<? OR maxTs>?", minTs, maxTs)
        hot.pruneHrByTs(minTs, maxTs)
    }

    override suspend fun hrSamples(deviceId: String, from: Long, to: Long, limit: Int) =
        room.withTransaction {
            merge(HR, deviceId, from, to, limit, hot.hrSamples(deviceId, from, to, limit), { it.ts }) {
                hr(deviceId)
            }
        }

    override suspend fun rawHrSamples(deviceId: String, from: Long, to: Long, limit: Int) =
        room.withTransaction {
            merge(HR, deviceId, from, to, limit, hot.rawHrSamples(deviceId, from, to, limit), { it.ts }) {
                hr(deviceId)
            }
        }

    override suspend fun insertRr(rows: List<RrInterval>) =
        write(RR, rows, { it.deviceId }, { it.ts }, hot::insertRr)

    override suspend fun countRr() = room.withTransaction { hot.countRr() + total(RR) }

    override suspend fun deleteRrFor(deviceId: String) = room.withTransaction {
        db.delete("rawChunk", "stream=? AND deviceId=?", arrayOf(RR.code, deviceId))
        hot.deleteRrFor(deviceId)
    }

    override suspend fun reKeyRr(from: String, to: String) = room.withTransaction {
        RawChunks.reopen(db, RR, "deviceId IN (?,?)", from, to)
        hot.reKeyRr(from, to)
    }

    override suspend fun pruneRrByTs(minTs: Long, maxTs: Long) = room.withTransaction {
        RawChunks.reopen(db, RR, "hourStart<? OR maxTs>?", minTs, maxTs)
        hot.pruneRrByTs(minTs, maxTs)
    }

    override suspend fun insertSkinTemp(rows: List<SkinTempSample>) =
        write(TEMP, rows, { it.deviceId }, { it.ts }, hot::insertSkinTemp)

    override suspend fun countSkinTemp() = room.withTransaction { hot.countSkinTemp() + total(TEMP) }

    override suspend fun deleteSkinTempFor(deviceId: String) = room.withTransaction {
        db.delete("rawChunk", "stream=? AND deviceId=?", arrayOf(TEMP.code, deviceId))
        hot.deleteSkinTempFor(deviceId)
    }

    override suspend fun reKeySkinTemp(from: String, to: String) = room.withTransaction {
        RawChunks.reopen(db, TEMP, "deviceId IN (?,?)", from, to)
        hot.reKeySkinTemp(from, to)
    }

    override suspend fun pruneSkinTempByTs(minTs: Long, maxTs: Long) = room.withTransaction {
        RawChunks.reopen(db, TEMP, "hourStart<? OR maxTs>?", minTs, maxTs)
        hot.pruneSkinTempByTs(minTs, maxTs)
    }

    override suspend fun skinTempSamples(deviceId: String, from: Long, to: Long, limit: Int) =
        room.withTransaction {
            merge(TEMP, deviceId, from, to, limit, hot.skinTempSamples(deviceId, from, to, limit), { it.ts }) {
                SkinTempSample(deviceId, this[0] as Long, int(1), int(2), optional(3), optional(4))
            }
        }

    override suspend fun insertGravity(rows: List<GravitySample>) =
        write(GRAVITY, rows, { it.deviceId }, { it.ts }, hot::insertGravity)

    override suspend fun countGravity() = room.withTransaction { hot.countGravity() + total(GRAVITY) }

    override suspend fun deleteGravityFor(deviceId: String) = room.withTransaction {
        db.delete("rawChunk", "stream=? AND deviceId=?", arrayOf(GRAVITY.code, deviceId))
        hot.deleteGravityFor(deviceId)
    }

    override suspend fun reKeyGravity(from: String, to: String) = room.withTransaction {
        RawChunks.reopen(db, GRAVITY, "deviceId IN (?,?)", from, to)
        hot.reKeyGravity(from, to)
    }

    override suspend fun pruneGravityByTs(minTs: Long, maxTs: Long) = room.withTransaction {
        RawChunks.reopen(db, GRAVITY, "hourStart<? OR maxTs>?", minTs, maxTs)
        hot.pruneGravityByTs(minTs, maxTs)
    }

    override suspend fun gravitySamples(deviceId: String, from: Long, to: Long, limit: Int) =
        room.withTransaction {
            merge(GRAVITY, deviceId, from, to, limit, hot.gravitySamples(deviceId, from, to, limit), { it.ts }) {
                GravitySample(deviceId, this[0] as Long, this[1] as Double, this[2] as Double, this[3] as Double, int(4), this[5] as Double?)
            }
        }

    override suspend fun insertSteps(rows: List<StepSample>) =
        write(STEPS, rows, { it.deviceId }, { it.ts }, hot::insertSteps)

    override suspend fun countSteps() = room.withTransaction { hot.countSteps() + total(STEPS) }

    override suspend fun deleteStepsFor(deviceId: String) = room.withTransaction {
        db.delete("rawChunk", "stream=? AND deviceId=?", arrayOf(STEPS.code, deviceId))
        hot.deleteStepsFor(deviceId)
    }

    override suspend fun reKeySteps(from: String, to: String) = room.withTransaction {
        RawChunks.reopen(db, STEPS, "deviceId IN (?,?)", from, to)
        hot.reKeySteps(from, to)
    }

    override suspend fun pruneStepByTs(minTs: Long, maxTs: Long) = room.withTransaction {
        RawChunks.reopen(db, STEPS, "hourStart<? OR maxTs>?", minTs, maxTs)
        hot.pruneStepByTs(minTs, maxTs)
    }

    override suspend fun stepSamples(deviceId: String, from: Long, to: Long, limit: Int) =
        room.withTransaction {
            merge(STEPS, deviceId, from, to, limit, hot.stepSamples(deviceId, from, to, limit), { it.ts }) {
                step(deviceId)
            }
        }

    override suspend fun insertSleepState(rows: List<SleepStateSampleEntity>) =
        write(SLEEP, rows, { it.deviceId }, { it.ts }, hot::insertSleepState)

    override suspend fun countSleepState() = room.withTransaction { hot.countSleepState() + total(SLEEP) }

    override suspend fun deleteSleepStatesFor(deviceId: String) = room.withTransaction {
        db.delete("rawChunk", "stream=? AND deviceId=?", arrayOf(SLEEP.code, deviceId))
        hot.deleteSleepStatesFor(deviceId)
    }

    override suspend fun reKeySleepStates(from: String, to: String) = room.withTransaction {
        RawChunks.reopen(db, SLEEP, "deviceId IN (?,?)", from, to)
        hot.reKeySleepStates(from, to)
    }

    override suspend fun pruneSleepStateByTs(minTs: Long, maxTs: Long) = room.withTransaction {
        RawChunks.reopen(db, SLEEP, "hourStart<? OR maxTs>?", minTs, maxTs)
        hot.pruneSleepStateByTs(minTs, maxTs)
    }

    override suspend fun sleepStateSamples(deviceId: String, from: Long, to: Long, limit: Int) =
        room.withTransaction {
            merge(SLEEP, deviceId, from, to, limit, hot.sleepStateSamples(deviceId, from, to, limit), { it.ts }) {
                SleepStateSampleEntity(deviceId, this[0] as Long, int(1), optional(2))
            }
        }

    override suspend fun insertV18Aux(rows: List<V18AuxSampleEntity>) =
        write(AUX, rows, { it.deviceId }, { it.ts }, hot::insertV18Aux)

    override suspend fun countV18Aux() = room.withTransaction { hot.countV18Aux() + total(AUX) }

    override suspend fun deleteV18AuxFor(deviceId: String) = room.withTransaction {
        db.delete("rawChunk", "stream=? AND deviceId=?", arrayOf(AUX.code, deviceId))
        hot.deleteV18AuxFor(deviceId)
    }

    override suspend fun reKeyV18Aux(from: String, to: String) = room.withTransaction {
        RawChunks.reopen(db, AUX, "deviceId IN (?,?)", from, to)
        hot.reKeyV18Aux(from, to)
    }

    override suspend fun pruneV18AuxByTs(minTs: Long, maxTs: Long) = room.withTransaction {
        RawChunks.reopen(db, AUX, "hourStart<? OR maxTs>?", minTs, maxTs)
        hot.pruneV18AuxByTs(minTs, maxTs)
    }

    override suspend fun v18AuxSamples(deviceId: String, from: Long, to: Long, limit: Int) =
        room.withTransaction {
            merge(AUX, deviceId, from, to, limit, hot.v18AuxSamples(deviceId, from, to, limit), { it.ts }) {
                V18AuxSampleEntity(deviceId, this[0] as Long, this[1] as ByteArray)
            }
        }

    override suspend fun pruneV18Aux(deviceId: String, keep: Int) = room.withTransaction {
        // Preserve the existing diagnostics limit without expanding a week of rows on every prune.
        if (keep <= 0) return@withTransaction
        var remaining = keep.toLong()
        val byHour = """SELECT hourStart,n FROM rawChunk WHERE stream=7 AND deviceId=?
            UNION ALL SELECT (ts/3600)*3600 AS hourStart,COUNT(*) AS n FROM v18AuxSample
            WHERE deviceId=? GROUP BY ts/3600 ORDER BY hourStart DESC"""
        val boundary = db.query(byHour, arrayOf(deviceId, deviceId)).use { c ->
            while (c.moveToNext()) {
                remaining -= c.getLong(1)
                if (remaining <= 0) return@use c.getLong(0)
            }
            return@use null
        } ?: return@withTransaction
        db.delete("rawChunk", "stream=7 AND deviceId=? AND hourStart<?", arrayOf(deviceId, boundary))
        if (remaining < 0) RawChunks.reopen(db, AUX, "deviceId=? AND hourStart=?", deviceId, boundary)
        db.delete("v18AuxSample", "deviceId=? AND ts<?", arrayOf(deviceId, boundary))
        if (remaining < 0) {
            val packed = db.query("SELECT SUM(n) FROM rawChunk WHERE stream=7 AND deviceId=?", arrayOf(deviceId))
                .use { it.moveToFirst(); it.getInt(0) }
            hot.pruneV18Aux(deviceId, keep - packed)
        }
    }

    override suspend fun promoteWhoop5RrSource(deviceId: String, ts: Long, rrMs: Int, seq: Int, ord: Int, source: Int) =
        room.withTransaction {
            RawChunks.reopen(db, RR, "deviceId=? AND hourStart=?", deviceId, hour(ts))
            hot.promoteWhoop5RrSource(deviceId, ts, rrMs, seq, ord, source)
        }

    override suspend fun promoteWhoop4HistoricalRr(deviceId: String, ts: Long, rrMs: Int, seq: Int, ord: Int) =
        room.withTransaction {
            RawChunks.reopen(db, RR, "deviceId=? AND hourStart=?", deviceId, hour(ts))
            hot.promoteWhoop4HistoricalRr(deviceId, ts, rrMs, seq, ord)
        }

    override suspend fun flagWhoop5RrFill(deviceId: String, fromTs: Long, toTs: Long) = room.withTransaction {
        for (stream in listOf(HR, RR)) {
            RawChunks.reopen(db, stream, "deviceId=? AND hourStart BETWEEN ? AND ?", deviceId, hour(fromTs), hour(toTs))
        }
        hot.flagWhoop5RrFill(deviceId, fromTs, toTs)
    }

    private fun edge(stream: RawStream, id: String, from: Long, to: Long, last: Boolean, test: (RawRow) -> Boolean = { true }): RawRow? {
        for (start in keys(stream, id, from, to, last)) {
            val rows = RawChunks.read(db, stream, id, start)
            (if (last) rows.asReversed() else rows).firstOrNull { it[0] as Long in from..to && test(it) }?.let { return it }
        }
        return null
    }

    override suspend fun stepSampleBefore(deviceId: String, onset: Long) = room.withTransaction {
        val recent = hot.stepSampleBefore(deviceId, onset)
        edge(STEPS, deviceId, recent?.ts ?: 0L, onset - 1, true)?.step(deviceId) ?: recent
    }

    override suspend fun hasStepActivityClasses(deviceId: String, onset: Long, endExclusive: Long) = room.withTransaction {
        hot.hasStepActivityClasses(deviceId, onset, endExclusive) ||
            edge(STEPS, deviceId, onset, endExclusive - 1, false) { it[2] != null } != null
    }

    override suspend fun firstStepTimestamp(deviceId: String, onset: Long, endExclusive: Long) = room.withTransaction {
        val first = hot.firstStepTimestamp(deviceId, onset, endExclusive)
        edge(STEPS, deviceId, onset, first ?: (endExclusive - 1), false)?.get(0) as Long? ?: first
    }

    override suspend fun lastStepTimestamp(deviceId: String, onset: Long, endExclusive: Long) = room.withTransaction {
        val last = hot.lastStepTimestamp(deviceId, onset, endExclusive)
        edge(STEPS, deviceId, last ?: onset, endExclusive - 1, true)?.get(0) as Long? ?: last
    }

    override suspend fun stepSamplesPage(deviceId: String, afterExclusive: Long, endExclusive: Long, limit: Int) =
        stepSamples(deviceId, afterExclusive + 1, endExclusive - 1, limit)

    override suspend fun latestHr(deviceId: String) = room.withTransaction {
        val recent = hot.latestHr(deviceId)
        edge(HR, deviceId, recent?.ts ?: 0L, Long.MAX_VALUE, true)?.hr(deviceId) ?: recent
    }

    override suspend fun latestHrSampleTs(deviceId: String) = room.withTransaction {
        val recent = hot.latestHrSampleTs(deviceId)
        db.query("SELECT MAX(maxTs) FROM rawChunk WHERE stream=1 AND deviceId=?", arrayOf(deviceId)).use {
            it.moveToFirst()
            if (it.isNull(0)) recent else maxOf(recent ?: 0, it.getLong(0))
        }
    }

    override suspend fun maxHrTs() = room.withTransaction {
        maxOf(hot.maxHrTs(), db.query("SELECT MAX(maxTs) FROM rawChunk WHERE stream=1").use { it.moveToFirst(); it.getLong(0) })
    }

    override suspend fun countHrInWindow(deviceId: String, from: Long, to: Long) = room.withTransaction {
        hot.countHrInWindow(deviceId, from, to) + witness(HR, deviceId, from, to).c
    }

    override suspend fun maxHrTsInWindow(deviceId: String, from: Long, to: Long) = room.withTransaction {
        maxOf(hot.maxHrTsInWindow(deviceId, from, to), witness(HR, deviceId, from, to).m)
    }

    override suspend fun hasHrInWindow(deviceId: String, from: Long, to: Long) = room.withTransaction {
        hot.hasHrInWindow(deviceId, from, to) || witness(HR, deviceId, from, to).c > 0
    }

    override suspend fun gravityWitnessInWindow(deviceId: String, from: Long, to: Long) = room.withTransaction {
        val a = hot.gravityWitnessInWindow(deviceId, from, to)
        val b = witness(GRAVITY, deviceId, from, to)
        GravityWitness(a.c + b.c, maxOf(a.m, b.m))
    }

    override suspend fun streamPresence(deviceId: String, from: Long, to: Long) = room.withTransaction {
        val recent = hot.streamPresence(deviceId, from, to)
        WhoopDao.StreamPresence(recent.hr || witness(HR, deviceId, from, to).c > 0,
            recent.rr || witness(RR, deviceId, from, to).c > 0,
            recent.gravity || witness(GRAVITY, deviceId, from, to).c > 0,
            recent.steps || witness(STEPS, deviceId, from, to).c > 0)
    }

    override suspend fun rawSampleCountsByDevice(from: Long, to: Long) = room.withTransaction {
        val totals = hot.rawSampleCountsByDevice(from, to).associate { it.deviceId to it.total }.toMutableMap()
        db.query("SELECT DISTINCT deviceId FROM rawChunk WHERE stream IN (1,3)").use { c ->
            while (c.moveToNext()) {
                val id = c.getString(0)
                val n = witness(HR, id, from, to).c + witness(GRAVITY, id, from, to).c
                if (n > 0) totals[id] = (totals[id] ?: 0) + n
            }
        }
        totals.toSortedMap().map { WhoopDao.DeviceSampleCount(it.key, it.value) }
    }

    private fun fingerprint(where: String, vararg args: Any) = db.query(
        "SELECT stream,SUM(n),MAX(maxTs),SUM(length(data)) FROM rawChunk WHERE $where GROUP BY stream ORDER BY stream", args
    ).use { c -> buildString {
        while (c.moveToNext()) append("|cold${c.getInt(0)}:${c.getLong(1)}:${c.getLong(2)}:${c.getLong(3)}")
    } }

    override suspend fun analysisFingerprint() = room.withTransaction { hot.analysisFingerprint() + fingerprint("1") }

    override suspend fun dayStreamFingerprint(deviceId: String, from: Long, to: Long) = room.withTransaction {
        hot.dayStreamFingerprint(deviceId, from, to) +
            fingerprint("deviceId=? AND hourStart BETWEEN ? AND ?", deviceId, hour(from), hour(to))
    }

    private class Stats {
        var sum = 0L
        var n = 0L
        var lo = Int.MAX_VALUE
        var hi = Int.MIN_VALUE
        fun add(bpm: Int) {
            sum += bpm
            n++
            lo = minOf(lo, bpm)
            hi = maxOf(hi, bpm)
        }
    }

    private suspend fun visitHr(primary: String, secondary: String?, from: Long, to: Long, add: (HrSample) -> Unit) {
        var start = from
        while (start <= to) {
            val end = if (start > Long.MAX_VALUE - 86399) to else minOf(start + 86399, to)
            val rows = hrSamples(primary, start, end, -1)
            rows.forEach(add)
            if (secondary != null && primary != secondary) {
                val used = rows.mapTo(HashSet()) { it.ts }
                for (other in hrSamples(secondary, start, end, -1)) if (other.ts !in used) add(other)
            }
            if (end == to) break
            start = end + 1
        }
    }

    override suspend fun hrBuckets(deviceId: String, from: Long, to: Long, bucketSeconds: Long) = room.withTransaction {
        if (keys(HR, deviceId, from, to).isEmpty()) return@withTransaction hot.hrBuckets(deviceId, from, to, bucketSeconds)
        val buckets = linkedMapOf<Long, Stats>()
        visitHr(deviceId, null, from, to) { row ->
            buckets.getOrPut(row.ts / bucketSeconds * bucketSeconds) { Stats() }.add(row.bpm)
        }
        buckets.map { (ts, s) -> HrBucket(ts, s.sum.toDouble() / s.n, s.lo.toDouble(), s.hi.toDouble()) }
    }

    override suspend fun hrWindowStats(primaryId: String, secondaryId: String, from: Long, to: Long) = room.withTransaction {
        if (keys(HR, primaryId, from, to).isEmpty() && keys(HR, secondaryId, from, to).isEmpty()) {
            return@withTransaction hot.hrWindowStats(primaryId, secondaryId, from, to)
        }
        val stats = Stats()
        visitHr(primaryId, secondaryId, from, to) { stats.add(it.bpm) }
        if (stats.n == 0L) HrWindowStats(0, null, null) else HrWindowStats(stats.n, stats.sum.toDouble() / stats.n, stats.hi)
    }

    private enum class Source { RAW, OURA, WHOOP4, WHOOP5 }

    private fun rr(id: String, from: Long, to: Long, limit: Int, recent: List<RrInterval>, source: Source): List<RrInterval> {
        val hours = keys(RR, id, from, to)
        if (hours.isEmpty() || limit == 0) return recent
        val cap = if (limit < 0) Int.MAX_VALUE else limit
        val cold = ArrayList<RrInterval>()
        var preferFive = source == Source.WHOOP5 && recent.firstOrNull()?.srcChannel == 5
        for (start in hours) {
            val rows = RawChunks.read(db, RR, id, start).filter { it.optional(6) != 1 && it.optional(5) != 2 }
            // WHOOP 4 ranks a full UTC hour. Oura votes only over seconds inside the requested window.
            val choice = if (source == Source.WHOOP4) rows.mapNotNull { it.optional(5)?.takeIf { ch -> ch in 8..10 } }.minOrNull() else null
            val window = rows.filter { it[0] as Long in from..to }
            val green = source == Source.OURA && window.count { it.optional(5) == 1 } >
                window.count { it.optional(5) == 3 || it.optional(5) == 4 }
            if (source == Source.WHOOP5 && !preferFive && window.any { it.optional(5) == 5 }) {
                preferFive = true
                cold.clear()
            }
            if (cold.size >= cap) continue
            cold += window.mapNotNull { row ->
                val channel = row.optional(5)
                val accept = when (source) {
                    Source.RAW -> true
                    Source.OURA -> when (channel) { 1 -> green; 3, 4 -> !green; else -> true }
                    Source.WHOOP4 -> channel == choice
                    Source.WHOOP5 -> channel == if (preferFive) 5 else 7
                }
                if (!accept) null else RrInterval(id, row[0] as Long, row.int(1), row.int(2), row.int(3),
                    row.optional(4), channel, row.optional(6))
            }.sortedWith(compareBy({ it.ts }, { it.ord }, { it.rrMs }, { it.seq })).take(cap - cold.size)
            if (cold.size == cap && (source != Source.WHOOP5 || preferFive)) break
        }
        val hotRows = if (preferFive && recent.firstOrNull()?.srcChannel == 7) emptyList() else recent
        return (hotRows + cold).sortedBy { it.ts }.take(cap)
    }

    override suspend fun rrIntervals(deviceId: String, from: Long, to: Long, limit: Int) = room.withTransaction {
        rr(deviceId, from, to, limit, hot.rrIntervals(deviceId, from, to, limit), Source.OURA)
    }

    override suspend fun rawRrIntervals(deviceId: String, from: Long, to: Long, limit: Int) = room.withTransaction {
        rr(deviceId, from, to, limit, hot.rawRrIntervals(deviceId, from, to, limit), Source.RAW)
    }

    override suspend fun whoop4RrIntervals(deviceId: String, from: Long, to: Long, limit: Int) = room.withTransaction {
        rr(deviceId, from, to, limit, hot.whoop4RrIntervals(deviceId, from, to, limit), Source.WHOOP4)
    }

    override suspend fun whoop5RrIntervals(deviceId: String, from: Long, to: Long, limit: Int) = room.withTransaction {
        rr(deviceId, from, to, limit, hot.whoop5RrIntervals(deviceId, from, to, limit), Source.WHOOP5)
    }

    override suspend fun hasWhoop5RrSource(deviceId: String) = room.withTransaction {
        hot.hasWhoop5RrSource(deviceId) || edge(RR, deviceId, 0, Long.MAX_VALUE, true) { it.optional(5) in 5..7 } != null
    }

    override suspend fun hasWhoop4HistoricalRrSource(deviceId: String) = room.withTransaction {
        hot.hasWhoop4HistoricalRrSource(deviceId) || edge(RR, deviceId, 0, Long.MAX_VALUE, true) { it.optional(5) == 8 } != null
    }

    override suspend fun firstRecordedRrTs(deviceId: String) = room.withTransaction {
        val recent = hot.firstRecordedRrTs(deviceId)
        edge(RR, deviceId, 0, recent ?: Long.MAX_VALUE, false) { it.optional(6) != 1 }?.get(0) as Long? ?: recent
    }

    override suspend fun firstScorableWhoop5RrTs(deviceId: String) = room.withTransaction {
        val recent = hot.firstScorableWhoop5RrTs(deviceId)
        edge(RR, deviceId, 0, recent ?: Long.MAX_VALUE, false) {
            it.optional(6) != 1 && (it.optional(5) == 5 || it.optional(5) == 7)
        }?.get(0) as Long? ?: recent
    }

    override suspend fun legacyWhoop5RrWithheld(deviceId: String, from: Long, to: Long) = room.withTransaction {
        if (keys(RR, deviceId, from, to).isEmpty()) return@withTransaction hot.legacyWhoop5RrWithheld(deviceId, from, to)
        whoop5RrIntervals(deviceId, from, to, 1).isEmpty() && (hot.legacyWhoop5RrWithheld(deviceId, from, to) ||
            edge(RR, deviceId, from, to, false) { it[5] == null && it.optional(6) != 1 } != null)
    }
}
