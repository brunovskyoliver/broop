package com.noop.data

import androidx.room.Entity
import androidx.sqlite.db.SupportSQLiteDatabase

@Entity(tableName = "rawChunk", primaryKeys = ["stream", "deviceId", "hourStart"])
internal class RawChunk(
    val stream: Int, val deviceId: String, val hourStart: Long, val n: Int, val maxTs: Long, val data: ByteArray,
)

/** The writer owns one whole UTC hour at a time. Never split a key across tiers. */
internal object RawChunks {
    fun create(db: SupportSQLiteDatabase) {
        db.execSQL("""CREATE TABLE rawChunk (stream INTEGER NOT NULL, deviceId TEXT NOT NULL,
            hourStart INTEGER NOT NULL, n INTEGER NOT NULL, maxTs INTEGER NOT NULL, data BLOB NOT NULL,
            PRIMARY KEY(stream,deviceId,hourStart)) WITHOUT ROWID""")
    }

    fun hour(ts: Long) = (ts / 3600) * 3600

    fun next(db: SupportSQLiteDatabase, stream: RawStream, cutoff: Long, id: String, start: Long) =
        db.query("SELECT deviceId,ts FROM ${stream.table} WHERE deviceId>=? AND (deviceId>? OR ts>=?) " +
            "AND ts>=0 AND ts<? ORDER BY deviceId,ts LIMIT 1", arrayOf(id, id, start, cutoff)).use {
            if (it.moveToFirst()) it.getString(0) to hour(it.getLong(1)) else null
        }

    fun seal(db: SupportSQLiteDatabase, stream: RawStream, id: String, start: Long): Int {
        check(db.inTransaction() && start == hour(start))
        val where = "deviceId=? AND ts>=? AND ts<?"
        val args = arrayOf<Any>(id, start, start + 3600)
        val steps = stream == RawStream.STEPS
        val order = if (stream == RawStream.RR) "ts,rrMs,seq" else "ts"
        val rows = ArrayList<RawRow>()
        db.query("SELECT ts,${stream.columns}${if (steps) ",synced" else ""} FROM ${stream.table} " +
            "WHERE $where ORDER BY $order", args).use { c ->
            while (c.moveToNext()) {
                if (steps && c.getLong(c.columnCount - 1) != 0L) return 0
                if (rows.size >= RawChunkCodec.MAX_ROWS) return 0
                rows.add(Array<Any?>(stream.kinds.length + 1) { i ->
                    when {
                        c.isNull(i) -> null
                        i == 0 -> c.getLong(i)
                        else -> when (stream.kinds[i - 1].uppercaseChar()) {
                            'R' -> c.getDouble(i)
                            'B' -> c.getBlob(i)
                            else -> c.getLong(i)
                        }
                    }
                })
            }
        }
        if (rows.isEmpty()) return 0
        val bytes = RawChunkCodec.encode(stream, rows)
        if (bytes.size > 512 * 1024) return 0
        db.execSQL("INSERT INTO rawChunk VALUES(?,?,?,?,?,?)",
            arrayOf(stream.code, id, start, rows.size, rows.last()[0] as Long, bytes))
        // Re-read the stored blob before removing any originals. An exception rolls back both operations.
        val restored = read(db, stream, id, start)
        check(restored.size == rows.size && rows.indices.all { rows[it].contentDeepEquals(restored[it]) })
        check(db.delete(stream.table, where, args) == rows.size)
        return rows.size
    }

    private const val KEY = "stream=? AND deviceId=? AND hourStart=?"

    fun read(db: SupportSQLiteDatabase, stream: RawStream, id: String, start: Long): List<RawRow> =
        db.query("SELECT data,n,maxTs FROM rawChunk WHERE $KEY", arrayOf(stream.code, id, start)).use { c ->
            check(c.moveToFirst())
            RawChunkCodec.decode(stream, c.getBlob(0)).also { rows ->
                check(rows.size == c.getInt(1) && rows.last()[0] == c.getLong(2))
                check(rows.all { hour(it[0] as Long) == start })
            }
        }

    fun open(db: SupportSQLiteDatabase, stream: RawStream, id: String, start: Long) {
        check(db.inTransaction())
        val rows = read(db, stream, id, start)
        check(db.delete("rawChunk", KEY, arrayOf(stream.code, id, start)) == 1)
        val placeholders = rows.first().joinToString(",") { "?" }
        val step = stream == RawStream.STEPS
        db.compileStatement("INSERT INTO ${stream.table}(deviceId,ts,${stream.columns}${if (step) ",synced" else ""}) " +
            "VALUES(?,$placeholders${if (step) ",0" else ""})").use { statement ->
            statement.bindString(1, id)
            for (row in rows) {
                row.forEachIndexed { index, value ->
                    val i = index + 2
                    when (value) {
                        null -> statement.bindNull(i)
                        is Long -> statement.bindLong(i, value)
                        is Double -> statement.bindDouble(i, value)
                        is ByteArray -> statement.bindBlob(i, value)
                        else -> error("Invalid raw column")
                    }
                }
                check(statement.executeUpdateDelete() == 1)
            }
        }
    }

    fun reopen(db: SupportSQLiteDatabase, stream: RawStream, where: String, vararg args: Any) {
        val keys = db.query("SELECT deviceId,hourStart FROM rawChunk WHERE stream=? AND ($where)",
            arrayOf(stream.code, *args)).use { c ->
            buildList { while (c.moveToNext()) add(c.getString(0) to c.getLong(1)) }
        }
        for ((id, start) in keys) open(db, stream, id, start)
    }
}
