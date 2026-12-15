package com.noop.data

import java.io.ByteArrayOutputStream
import java.util.zip.DeflaterOutputStream
import java.util.zip.Inflater
import kotlin.math.abs

/** Persisted codes and columns match WhoopStore.RawStream. Lowercase means nullable. */
internal enum class RawStream(val code: Int, val table: String, val columns: String, val kinds: String) {
    HR(1, "hrSample", "bpm,synced", "II"),
    RR(2, "rrInterval", "rrMs,seq,synced,ord,srcChannel,tsSuspect", "IIIiii"),
    GRAVITY(3, "gravitySample", "x,y,z,synced,dynAccel", "RRRIr"),
    TEMP(4, "skinTempSample", "raw,synced,aux1Raw,aux2Raw", "IIii"),
    STEPS(5, "stepSample", "counter,activityClass", "Ii"),
    SLEEP(6, "sleepStateSample", "state,rawByte", "Ii"),
    AUX(7, "v18AuxSample", "fields", "B"),
}

internal typealias RawRow = Array<Any?>

/** Swift v1 column format. Each row begins with a unix second, followed by Long, Double or ByteArray. */
internal object RawChunkCodec {
    const val MAX_ROWS = 65536
    const val MAX_BYTES = 4 * 1024 * 1024

    private class Writer : ByteArrayOutputStream() {
        fun number(value: Long) {
            var v = value
            while (v ushr 7 != 0L) {
                write(v.toInt() or 128)
                v = v ushr 7
            }
            write(v.toInt())
        }

        fun sequence(values: LongArray) {
            var previous = 0L
            var i = 0
            while (i < values.size) {
                val delta = values[i] - previous
                previous = values[i++]
                number((delta shl 1) xor (delta shr 63))
                if (delta == 0L) {
                    val start = i
                    while (i < values.size && values[i] == previous) i++
                    number((i - start).toLong())
                }
            }
        }

        fun reals(values: List<Double>) {
            val exponent = (0..24).firstOrNull { k ->
                val scale = (1 shl k).toDouble()
                values.all { v ->
                    val n = v * scale
                    abs(n) <= 9007199254740992.0 && (n.toLong() / scale).toRawBits() == v.toRawBits()
                }
            }
            if (exponent != null) {
                write(2)
                write(exponent)
                sequence(LongArray(values.size) { (values[it] * (1 shl exponent)).toLong() })
                return
            }
            val single = values.all { it.toFloat().toDouble().toRawBits() == it.toRawBits() }
            write(if (single) 0 else 1)
            sequence(LongArray(values.size) {
                if (single) {
                    val b = values[it].toFloat().toRawBits()
                    (if (b < 0) b xor Int.MAX_VALUE else b).toLong()
                } else {
                    val b = values[it].toRawBits()
                    if (b < 0) b xor Long.MAX_VALUE else b
                }
            })
        }
    }

    fun encode(stream: RawStream, rows: List<RawRow>, compress: Boolean = true): ByteArray {
        require(rows.size <= MAX_ROWS)
        val out = Writer()
        out.number(rows.size.toLong())
        var previous = 0L
        out.sequence(LongArray(rows.size) {
            val t = rows[it][0] as Long
            (t - previous).also { previous = t }
        })
        stream.kinds.forEachIndexed { index, kind ->
            val col = index + 1
            if (kind.isLowerCase()) out.sequence(LongArray(rows.size) { if (rows[it][col] == null) 0 else 1 })
            val values = rows.mapNotNull { it[col] }
            require(kind.isLowerCase() || values.size == rows.size)
            when (kind.uppercaseChar()) {
                'I' -> out.sequence(LongArray(values.size) { values[it] as Long })
                'R' -> out.reals(values.map { it as Double })
                'B' -> {
                    val blobs = values.map { it as ByteArray }
                    out.sequence(LongArray(blobs.size) { blobs[it].size.toLong() })
                    for (pos in 0 until (blobs.maxOfOrNull { it.size } ?: 0)) {
                        out.sequence(blobs.mapNotNull { it.getOrNull(pos)?.toLong()?.and(255L) }.toLongArray())
                    }
                }
            }
        }
        val payload = out.toByteArray()
        require(payload.size <= MAX_BYTES)
        if (compress) {
            val z = ByteArrayOutputStream()
            DeflaterOutputStream(z).use { it.write(payload) }
            if (z.size() + 11 < payload.size) {
                val header = Writer()
                header.write(1)
                header.write(1)
                header.number(payload.size.toLong())
                return header.toByteArray() + z.toByteArray()
            }
        }
        return byteArrayOf(1, 0) + payload
    }

    private class Reader(val data: ByteArray) {
        var offset = 0
        fun byte(): Int = data[offset++].toInt() and 255
        fun number(): Long {
            var n = 0L
            for (shift in 0..63 step 7) {
                val b = byte()
                require(shift < 63 || b <= 1)
                n = n or ((b.toLong() and 127) shl shift)
                if (b < 128) return n
            }
            error("Invalid varint")
        }
        fun sequence(size: Int): LongArray {
            val result = LongArray(size)
            var i = 0
            var value = 0L
            while (i < size) {
                val z = number()
                value += (z ushr 1) xor -(z and 1L)
                result[i++] = value
                if (z == 0L) {
                    val run = number()
                    require(run in 0L..(size - i).toLong())
                    result.fill(value, i, i + run.toInt())
                    i += run.toInt()
                }
            }
            return result
        }
    }

    fun decode(stream: RawStream, bytes: ByteArray): List<RawRow> {
        val header = Reader(bytes)
        require(header.byte() == 1)
        val input = when (header.byte()) {
            0 -> header
            1 -> {
                val size = header.number()
                require(size in 1L..MAX_BYTES.toLong())
                val inflater = Inflater()
                try {
                    inflater.setInput(bytes, header.offset, bytes.size - header.offset)
                    val data = ByteArray(size.toInt())
                    require(inflater.inflate(data) == data.size && inflater.finished() && inflater.remaining == 0)
                    Reader(data)
                } finally { inflater.end() }
            }
            else -> error("Unknown compression")
        }
        val n = input.number().also { require(it in 0L..MAX_ROWS.toLong()) }.toInt()
        val deltas = input.sequence(n)
        var ts = 0L
        val rows = List(n) { i ->
            ts += deltas[i]
            arrayOfNulls<Any>(stream.kinds.length + 1).also { it[0] = ts }
        }
        stream.kinds.forEachIndexed { index, kind ->
            val col = index + 1
            if (kind == 'B') {
                val sizes = input.sequence(n)
                require(sizes.all { it in 0..4096L } && sizes.sum() <= MAX_BYTES)
                val blobs = Array(n) { ByteArray(sizes[it].toInt()) }
                for (pos in 0 until (sizes.maxOrNull() ?: 0).toInt()) {
                    val values = input.sequence(blobs.count { pos < it.size })
                    var i = 0
                    for (b in blobs) if (pos < b.size) b[pos] = values[i++].also { require(it in 0..255L) }.toByte()
                }
                rows.forEachIndexed { i, row -> row[col] = blobs[i] }
            } else {
                val present = if (kind.isLowerCase()) input.sequence(n) else null
                require(present == null || present.all { it == 0L || it == 1L })
                val mode = if (kind.uppercaseChar() == 'R') input.byte().also { require(it <= 2) } else -1
                val scale = if (mode == 2) (1 shl input.byte().also { require(it <= 24) }).toDouble() else 1.0
                val values = input.sequence(present?.sum()?.toInt() ?: n)
                var i = 0
                rows.forEachIndexed { j, row ->
                    if (present?.get(j) != 0L) {
                        val v = values[i++]
                        row[col] = when (mode) {
                            0 -> Float.fromBits(if (v < 0) v.toInt() xor Int.MAX_VALUE else v.toInt()).toDouble()
                            1 -> Double.fromBits(if (v < 0) v xor Long.MAX_VALUE else v)
                            2 -> v / scale
                            else -> v
                        }
                    }
                }
            }
        }
        require(input.offset == input.data.size)
        return rows
    }
}
