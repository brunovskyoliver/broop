package com.noop.data

import org.junit.Assert.*
import org.junit.Test

class RawChunkCodecTest {
    @Test fun swiftV1Oracle() {
        // swiftc -O RawChunkCodec.swift main.swift, compress: false, RawStream.allCases
        val expected = listOf(
            "010005a0389d380000040000000104000005000104000005",
            "010005a0389d380000040000000104000005000104000005000104000005020102000100000400000502010200010000040000050201020001000004000005",
            "010005a0389d380000040000020202050c00010001828080fc0780808004000101b4e6cc99b3e6ccf17fb3e6cc99b3e6ccf17f80808080808080888001b2e6cc99b3e6cce7ff0197b3e6cc99b3e6deff01000104000005020102000101b4e6cc99b3e6ccf17fcc99b3e6cc99b316b2e6cc99b3e6cce7ff0197b3e6cc99b3e6deff01",
            "010005a0389d38000004000000010400000500010400000502010200010000040000050201020001000004000005",
            "010005a0389d3800000400000001040000050201020001000004000005",
            "010005a0389d3800000400000001040000050201020001000004000005",
            "010005a0389d3800000400000403020200000000240001fe03bb030000",
        )
        for (stream in RawStream.entries) {
            val rows = listOf(3600L, 3601L, 3602L, 3605L, 3608L).mapIndexed { i, t ->
                arrayOf<Any?>(t, *stream.kinds.mapIndexed { j, k ->
                    when {
                        k.isLowerCase() && i == 1 -> null
                        k == 'B' -> listOf(byteArrayOf(0, -1), byteArrayOf(), byteArrayOf(18),
                            byteArrayOf(18, 33), byteArrayOf(18, 33))[i]
                        k.uppercaseChar() == 'I' -> listOf(0L, 0L, 2L, 2L, -1L)[i]
                        j == 0 -> listOf(0.25, -0.5, 1.0, 1.0, 1.0)[i]
                        j == 1 -> listOf(-0.0, 1.5, 2.0, 2.0, 2.0)[i]
                        else -> listOf(1.1, 0.0, 3.0, -4.1, 4.2)[i]
                    }
                }.toTypedArray())
            }
            val encoded = RawChunkCodec.encode(stream, rows, false)
            assertEquals(expected[stream.code - 1], encoded.joinToString("") { "%02x".format(it) })
            val full = List(3600) { rows[it % rows.size].clone().apply { set(0, 3600L + it) } }
            val compressed = RawChunkCodec.encode(stream, full)
            assertEquals(1, compressed[1].toInt())
            val decoded = RawChunkCodec.decode(stream, compressed)
            assertTrue(full.indices.all { full[it].contentDeepEquals(decoded[it]) })
            assertTrue(runCatching { RawChunkCodec.decode(stream, compressed.copyOf(compressed.size - 1)) }.isFailure)
        }
    }
}
