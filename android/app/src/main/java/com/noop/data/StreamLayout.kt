package com.noop.data

import android.content.Context
import android.util.Log
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.work.*
import com.noop.BuildConfig
import com.noop.push.PushAppendTable
import com.noop.push.SharedPrefsPushProgressStore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File

/** Physical layout only. Keep the indexed R-R table and its insertion frontier unchanged. */
internal object StreamLayout {
    val streams = listOf(
        "hrSample", "gravitySample", "skinTempSample", "stepSample", "sleepStateSample",
        "respSample", "spo2Sample", "ppgHrSample", "v18AuxSample",
    )
    val pushTables = PushAppendTable.entries.map { it.wireName }.toSet()
    val exported = streams.intersect(pushTables)

    fun compactEmpty(db: SupportSQLiteDatabase) {
        for (table in streams) {
            if (db.scalar("SELECT EXISTS(SELECT 1 FROM $table)") == 0L) rebuild(db, table, true)
        }
    }

    /** Caller holds a writer transaction. Any copy, validation or DDL failure rolls back the swap. */
    fun rebuild(db: SupportSQLiteDatabase, table: String, compact: Boolean) {
        require(table in streams && db.inTransaction())
        val ddl = db.query("SELECT sql FROM sqlite_master WHERE type='table' AND name='$table'").use {
            check(it.moveToFirst())
            it.getString(0)
        }
        if (ddl.endsWith(" WITHOUT ROWID", ignoreCase = true) == compact) return
        val dependent = mutableListOf<String>()
        for (schema in listOf("sqlite_master", "sqlite_temp_master")) {
            db.query("SELECT sql FROM $schema WHERE tbl_name='$table' AND type IN ('trigger','index') AND sql IS NOT NULL").use {
                while (it.moveToNext()) {
                    val sql = it.getString(0)
                    // Room tracks observed tables with connection-local invalidation triggers.
                    dependent += if (schema == "sqlite_temp_master") sql.replaceFirst("CREATE TRIGGER", "CREATE TEMP TRIGGER") else sql
                }
            }
        }
        val copy = table + "_layout44"
        val definition = ddl.substring(ddl.indexOf('('), ddl.lastIndexOf(')') + 1)
        db.execSQL("CREATE TABLE $copy $definition" + if (compact) " WITHOUT ROWID" else "")
        db.execSQL("INSERT INTO $copy SELECT * FROM $table ORDER BY deviceId, ts")
        check(db.scalar("SELECT COUNT(*) FROM $copy") == db.scalar("SELECT COUNT(*) FROM $table"))
        db.execSQL("DROP TABLE $table")
        db.execSQL("ALTER TABLE $copy RENAME TO $table")
        dependent.forEach { db.execSQL(it) }
    }
}

private fun SupportSQLiteDatabase.scalar(sql: String): Long = query(sql).use {
    check(it.moveToFirst())
    it.getLong(0)
}

/** A killed pass resumes from sqlite_master. No age cutoff or downsampling of recorded history. */
class StreamLayoutWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        try {
            gate.withLock {
                val context = applicationContext
                val room = WhoopDatabase.get(context)
                val db = room.openHelper.writableDatabase
                val page = db.scalar("PRAGMA page_size")
                val before = page * db.scalar("PRAGMA page_count")
                val file = context.getDatabasePath(WhoopDatabase.DB_NAME)
                if (file.usableSpace < before * 3 + 64 * 1024 * 1024) return@withContext Result.retry()
                val progress = File(context.applicationInfo.dataDir, "shared_prefs/${SharedPrefsPushProgressStore.PREFS}.xml")
                val preserveIds = prefs(context).getBoolean(EXPORT, false) || progress.exists()
                for (table in StreamLayout.streams) {
                    ensureActive()
                    if (preserveIds && table in StreamLayout.exported) continue
                    room.runInTransaction { StreamLayout.rebuild(db, table, true) }
                }
                val cutoff = RawChunks.hour(System.currentTimeMillis() / 1000 - 6 * 3600)
                for (stream in RawStream.entries) {
                    if (preserveIds && stream.table in StreamLayout.pushTables) continue
                    var id = ""
                    var start = 0L
                    var sealed = 0
                    while (true) {
                        ensureActive()
                        val key = RawChunks.next(db, stream, cutoff, id, start) ?: break
                        id = key.first
                        start = key.second + 3600
                        room.runInTransaction { sealed += RawChunks.seal(db, stream, id, key.second) }
                    }
                    if (BuildConfig.APPLICATION_ID.endsWith(".staging")) {
                        Log.i(TAG, "checked stream=${stream.code} sealed=${sealed > 0}")
                    }
                }
                ensureActive()
                if (db.scalar("PRAGMA freelist_count") * page >= 1024 * 1024) {
                    db.execSQL("VACUUM")
                    db.query("PRAGMA wal_checkpoint(TRUNCATE)").use { check(it.moveToFirst() && it.getInt(0) == 0) }
                }
                db.query("PRAGMA quick_check(1)").use { check(it.moveToFirst() && it.getString(0) == "ok") }
                val after = page * db.scalar("PRAGMA page_count")
                if (BuildConfig.APPLICATION_ID.endsWith(".staging")) {
                    Log.i(TAG, "checked v45 beforeBytes=$before afterBytes=$after fileBytes=${file.length()}")
                }
                Result.success()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            Log.w(TAG, "Maintenance incomplete: ${failure.javaClass.simpleName}")
            if (runAttemptCount < 3) Result.retry() else Result.failure()
        }
    }

    companion object {
        private const val TAG = "BroopStorage"
        private const val PERIODIC = "hourlyStorage45"
        private const val EXPORT = "exportRowIds"
        private val gate = Mutex()
        private fun prefs(context: Context) = context.getSharedPreferences(TAG, Context.MODE_PRIVATE)

        fun schedule(context: Context) {
            val request = PeriodicWorkRequestBuilder<StreamLayoutWorker>(24, java.util.concurrent.TimeUnit.HOURS)
                .setConstraints(Constraints.Builder().setRequiresCharging(true).setRequiresStorageNotLow(true).build())
                .build()
            try {
                WorkManager.getInstance(context).enqueueUniquePeriodicWork(PERIODIC, ExistingPeriodicWorkPolicy.KEEP, request)
            } catch (_: IllegalStateException) {
                Log.w(TAG, "WorkManager unavailable, retrying on next launch")
            }
        }

        /** Export cursors require insertion order even for late backfills. Restore that layout once,
         * before the first snapshot, and never compact these tables while cursors can exist. */
        suspend fun prepareExport(context: Context, room: WhoopDatabase) = withContext(Dispatchers.IO) {
            gate.withLock {
                val db = room.openHelper.writableDatabase
                for (table in StreamLayout.exported) {
                    room.runInTransaction { StreamLayout.rebuild(db, table, false) }
                }
                for (stream in RawStream.entries) {
                    if (stream.table in StreamLayout.pushTables) {
                        room.runInTransaction { RawChunks.reopen(db, stream, "1") }
                    }
                }
                check(prefs(context).edit().putBoolean(EXPORT, true).commit())
            }
        }
    }
}
