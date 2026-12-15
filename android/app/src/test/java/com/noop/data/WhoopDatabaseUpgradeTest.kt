package com.noop.data

import androidx.room.Room
import androidx.room.testing.MigrationTestHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers
import org.robolectric.util.ReflectionHelpers.ClassParameter
import java.nio.file.Files
import java.nio.file.Path
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * Opens the last released Room schema through the production migration chain (#1803).
 *
 * The structural tests can prove that migration numbers are consecutive, but they cannot prove the
 * SQL produces the entity shape Room expects. That gap once shipped a staging build which crashed
 * every existing install on launch while fresh installs and the whole JVM suite stayed green.
 *
 * Exported schemas under `src/test/resources/roomSchemas` are release inputs, not generated test
 * answers. Starting from `SCHEMA_VERSION - 1` makes an entity edit under an unchanged version fail
 * Room's own identity check; after a legitimate version bump, the new previous-version export becomes
 * the next fixture.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class WhoopDatabaseUpgradeTest {

    private val databaseName = "noop-room-upgrade-${WhoopDatabase.SCHEMA_VERSION}.db"
    private val previousVersion = WhoopDatabase.SCHEMA_VERSION - 1
    private val schemaArchive = createSchemaArchive()

    private val instrumentation = InstrumentationRegistry.getInstrumentation().also { instrumentation ->
        listOf(instrumentation.context.assets, instrumentation.targetContext.assets).forEach { assets ->
            val cookie = ReflectionHelpers.callInstanceMethod<Int>(
                assets,
                "addAssetPath",
                ClassParameter.from(String::class.java, schemaArchive.toString()),
            )
            check(cookie != 0) { "Robolectric could not mount the Room schema test assets" }
        }
    }

    @get:Rule
    val helper = MigrationTestHelper(
        instrumentation,
        WhoopDatabase::class.java,
        emptyList(),
        FrameworkSQLiteOpenHelperFactory(),
    )

    @Test
    fun previousReleasedSchemaOpensThroughTheProductionMigrationChain() {
        helper.createDatabase(databaseName, previousVersion).close()

        val migrated = Room.databaseBuilder(
            instrumentation.targetContext,
            WhoopDatabase::class.java,
            databaseName,
        )
            .addMigrations(*WhoopDatabase.ALL_MIGRATIONS)
            .allowMainThreadQueries()
            .build()

        try {
            val db = migrated.openHelper.writableDatabase
            val cursor = db.query("PRAGMA user_version")
            cursor.use {
                check(it.moveToFirst()) { "PRAGMA user_version returned no row" }
                assertEquals(WhoopDatabase.SCHEMA_VERSION, it.getInt(0))
            }
        } finally {
            migrated.close()
        }
    }

    @Test
    fun staging555KeepsSamplesAcrossCompactionRestartAndExport() {
        helper.createDatabase(databaseName, 41).use { db ->
            db.execSQL("INSERT INTO hrSample VALUES ('a', 100, 61, 0), ('b', 100, 62, 1)")
            db.execSQL("INSERT INTO v18AuxSample VALUES ('a', 100, X'00FF01')")
            db.execSQL("INSERT INTO gravitySample(deviceId,ts,x,y,z,synced) VALUES ('a',100,1.25,-2.5,0,1)")
        }
        fun open() = Room.databaseBuilder(instrumentation.targetContext, WhoopDatabase::class.java, databaseName)
            .addMigrations(*WhoopDatabase.ALL_MIGRATIONS).allowMainThreadQueries().build()
        fun androidx.sqlite.db.SupportSQLiteDatabase.value(sql: String) = query(sql).use {
            check(it.moveToFirst())
            it.getString(0)
        }
        val room = open()
        try {
            val db = room.openHelper.writableDatabase
            db.execSQL("CREATE TEMP TABLE observed(n INTEGER)")
            db.execSQL("CREATE TEMP TRIGGER observe AFTER INSERT ON hrSample BEGIN INSERT INTO observed VALUES(1); END")
            // Simulate cancellation before commit. The original layout and both owners must survive.
            db.beginTransaction()
            try {
                StreamLayout.rebuild(db, "hrSample", true)
            } finally {
                db.endTransaction()
            }
            assertEquals("2", db.value("SELECT COUNT(rowid) FROM hrSample"))
            repeat(2) {
                for (table in StreamLayout.streams) {
                    room.runInTransaction { StreamLayout.rebuild(db, table, true) }
                }
            }
            assertEquals("2", db.value("SELECT COUNT(*) FROM hrSample"))
            assertEquals("00FF01", db.value("SELECT hex(fields) FROM v18AuxSample"))
            assertEquals("-2.5", db.value("SELECT y FROM gravitySample WHERE dynAccel IS NULL"))
            db.value(ANALYSIS_FINGERPRINT_SQL)
            kotlinx.coroutines.runBlocking {
                val row = HrSample("a", 101, 63)
                val ids = room.whoopDao().insertHr(listOf(row, row))
                check(ids.first() != -1L && ids.last() == -1L)
            }
            // The TEMP trigger and table live on the writer connection in WAL mode.
            room.runInTransaction { assertEquals("1", db.value("SELECT COUNT(*) FROM observed")) }
            db.execSQL("VACUUM")
            assertEquals("ok", db.value("PRAGMA integrity_check"))
        } finally {
            room.close()
        }
        val reopened = open()
        try {
            val db = reopened.openHelper.writableDatabase
            for (table in StreamLayout.exported) {
                reopened.runInTransaction { StreamLayout.rebuild(db, table, false) }
            }
            assertEquals("62", db.value("SELECT bpm FROM hrSample WHERE deviceId='b' AND synced=1"))
            db.execSQL("INSERT INTO hrSample VALUES ('a', 99, 60, 0)")
            assertEquals("99", db.value("SELECT ts FROM hrSample ORDER BY rowid DESC LIMIT 1"))
            assertEquals("4", db.value("SELECT COUNT(*) FROM hrSample"))
        } finally {
            reopened.close()
        }
    }

    @Test
    fun staging559HourlyStorageKeepsQueriesAndLateWrites() = kotlinx.coroutines.runBlocking {
        helper.createDatabase(databaseName, 44).use { db ->
            db.execSQL("INSERT INTO hrSample VALUES ('a',3600,61,1),('a',3601,65,0),('a',7200,75,0),('b',3601,70,0)")
            db.execSQL("INSERT INTO ppgHrSample VALUES ('a',3600,99,1,0),('a',3602,67,1,0)")
            db.execSQL("INSERT INTO rrInterval VALUES ('a',3600,800,0,0,1,5,NULL),('a',3600,800,1,0,0,5,NULL)," +
                "('a',3601,700,0,0,NULL,8,NULL),('a',3602,630,0,0,0,9,NULL),('a',3603,611,0,0,0,5,1)," +
                "('a',3604,721,0,0,NULL,1,NULL),('a',3605,750,0,0,NULL,3,NULL),('a',7200,710,0,0,0,7,NULL)")
            db.execSQL("INSERT INTO gravitySample VALUES ('a',3600,1.25,-2.5,0,1,0.123456789)")
            db.execSQL("INSERT INTO skinTempSample VALUES ('a',3600,3100,1,NULL,-23)")
            db.execSQL("INSERT INTO stepSample VALUES ('a',3600,3,2,0),('a',7200,4,NULL,1)")
            db.execSQL("INSERT INTO sleepStateSample VALUES ('a',3600,2,36)")
            db.execSQL("INSERT INTO v18AuxSample VALUES ('a',3600,X'00FF01')")
        }
        fun open() = Room.databaseBuilder(instrumentation.targetContext, WhoopDatabase::class.java, databaseName)
            .addMigrations(*WhoopDatabase.ALL_MIGRATIONS).allowMainThreadQueries().build()
        suspend fun snapshot(dao: WhoopDao) = with(dao) {
            listOf(hrSamples("a", 0, 9000, 4), rawHrSamples("a", 0, 9000, 1),
                hrBuckets("a", 0, 9000, 8000), hrWindowStats("a", "b", 0, 9000),
                rrIntervals("a", 3600, 7200, 99), rawRrIntervals("a", 3600, 7200, 99),
                whoop4RrIntervals("a", 3602, 7200, 99), whoop5RrIntervals("a", 3600, 7200, 1),
                gravitySamples("a", 0, 9000, 5), skinTempSamples("a", 0, 9000, 5),
                stepSamplesPage("a", 3599, 7200, 1), stepSampleBefore("a", 3601),
                hasStepActivityClasses("a", 3600, 3601), firstStepTimestamp("a", 3600, 7200),
                lastStepTimestamp("a", 3600, 7200), sleepStateSamples("a", 0, 9000, 5),
                v18AuxSamples("a", 0, 9000, 5).single().fields.toList(), latestHr("a"),
                countHr(), countRr(), countGravity(), countSteps(), countSkinTemp(), countSleepState(), countV18Aux(),
                countHrInWindow("a", 3601, 3602), maxHrTsInWindow("a", 3600, 3600),
                gravityWitnessInWindow("a", 3600, 3600), streamPresence("a", 3600, 3600),
                rawSampleCountsByDevice(3600, 3601), firstRecordedRrTs("a"), firstScorableWhoop5RrTs("a"),
                hasWhoop4HistoricalRrSource("a"), hasWhoop5RrSource("a"))
        }
        val room = open()
        val before = try {
            val db = room.openHelper.writableDatabase
            val snapshot = snapshot(room.whoopDao())
            db.beginTransaction()
            try { RawChunks.seal(db, RawStream.HR, "a", 3600) } finally { db.endTransaction() }
            assertEquals(snapshot, snapshot(room.whoopDao()))
            for (stream in RawStream.entries) {
                room.runInTransaction {
                    check(RawChunks.seal(db, stream, "a", 3600) > 0)
                    assertEquals(0, RawChunks.seal(db, stream, "a", 3600))
                }
            }
            room.runInTransaction { assertEquals(0, RawChunks.seal(db, RawStream.STEPS, "a", 7200)) }
            db.execSQL("VACUUM")
            snapshot
        } finally { room.close() }
        val again = open()
        try {
            val dao = again.whoopDao()
            assertEquals(before, snapshot(dao))
            val ids = dao.insertHr(listOf(HrSample("a", 3600, 80), HrSample("a", 3605, 65)))
            assertEquals(-1L, ids.first())
            assertEquals(61, dao.hrSamples("a", 3600, 3600, 1).first().bpm)
            assertEquals(5, dao.countHr())
            dao.insertV18Aux(listOf(3601L, 7200L, 10800L).map { V18AuxSampleEntity("a", it, byteArrayOf(1)) })
            again.runInTransaction {
                for (start in listOf(3600L, 7200L)) RawChunks.seal(again.openHelper.writableDatabase, RawStream.AUX, "a", start)
            }
            dao.pruneV18Aux("a", 3)
            assertEquals(listOf(3601L, 7200L, 10800L), dao.v18AuxSamples("a", 0, 11000, 5).map { it.ts })
            dao.reKeySteps("a", "b")
            assertEquals(2, dao.stepSamples("b", 0, 9000, 4).size)
            dao.deleteSleepStatesFor("a")
            assertEquals(0, dao.countSleepState())
            StreamLayoutWorker.prepareExport(instrumentation.targetContext, again)
            assertEquals(8, dao.countRr())
            again.openHelper.writableDatabase.query("SELECT COUNT(rowid) FROM rrInterval").use {
                check(it.moveToFirst())
                assertEquals(8, it.getInt(0))
            }
        } finally { again.close() }
    }

    /** A version bump is not complete until its exact Room export is preserved for the next upgrade. */
    @Test
    fun currentGeneratedSchemaIsCommitted() {
        val asset = "${WhoopDatabase::class.java.canonicalName}/${WhoopDatabase.SCHEMA_VERSION}.json"
        val committed = checkNotNull(javaClass.classLoader?.getResourceAsStream("roomSchemas/$asset")) {
            "committed Room schema missing: roomSchemas/$asset"
        }.use { it.readBytes() }
        val generatedRoot = checkNotNull(System.getProperty("room.schemaLocation")) {
            "room.schemaLocation is not configured by app/build.gradle.kts"
        }
        val generated = Files.readAllBytes(Path.of(generatedRoot).resolve(asset))

        assertArrayEquals(
            "The committed v${WhoopDatabase.SCHEMA_VERSION} schema must exactly match Room's export",
            generated,
            committed,
        )
    }

    @After
    fun removeSchemaArchive() {
        Files.deleteIfExists(schemaArchive)
    }

    /** Robolectric's AssetManager mounts archives, while Gradle keeps these fixtures as JVM resources. */
    private fun createSchemaArchive(): Path =
        Files.createTempFile("noop-room-schemas-", ".zip").also { archive ->
            archive.toFile().deleteOnExit()
            ZipOutputStream(Files.newOutputStream(archive)).use { zip ->
                for (version in 41..WhoopDatabase.SCHEMA_VERSION) {
                    val asset = "${WhoopDatabase::class.java.canonicalName}/$version.json"
                    val resource = "roomSchemas/$asset"
                    val input = checkNotNull(javaClass.classLoader?.getResourceAsStream(resource)) {
                        "committed Room schema missing: $resource"
                    }
                    input.use {
                        // addAssetPath treats the archive like an APK, whose visible asset root is
                        // the `assets/` directory rather than the archive root.
                        zip.putNextEntry(ZipEntry("assets/$asset"))
                        it.copyTo(zip)
                        zip.closeEntry()
                    }
                }
            }
        }
}
