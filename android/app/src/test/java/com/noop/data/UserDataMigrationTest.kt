package com.noop.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.sql.DriverManager

/** MIGRATION_44_45 (GRDB v51-user-data-tables): the new tables and column, with existing rows kept. */
class UserDataMigrationTest {

    @Test fun addsTheRouteColumnAndUserDataTablesWithoutTouchingRows() {
        DriverManager.getConnection("jdbc:sqlite::memory:").use { c ->
            c.createStatement().use { s ->
                s.execute("CREATE TABLE workout (deviceId TEXT, startTs INTEGER, routePolyline TEXT)")
                s.execute("INSERT INTO workout VALUES ('my-whoop', 100, 'abc')")
                s.execute("ALTER TABLE workout ADD COLUMN routePointsJSON TEXT")
                WhoopDatabase.USER_DATA_TABLES_SQL.forEach { s.execute(it) }
                s.executeQuery("SELECT routePolyline, routePointsJSON FROM workout").use { r ->
                    r.next()
                    assertEquals("abc", r.getString(1))
                    assertNull(r.getString(2))
                }
                val tables = buildList {
                    s.executeQuery("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").use { r ->
                        while (r.next()) add(r.getString(1))
                    }
                }
                assertEquals(
                    listOf(
                        "caffeineIntake", "dismissedSleep", "dismissedSuggestion", "dismissedWorkout",
                        "hydrationEntry", "moment", "sleepMark", "unmatchedRoute", "workout",
                    ),
                    tables,
                )
            }
        }
        assertEquals(44, WhoopDatabase.MIGRATION_44_45.startVersion)
        assertEquals(45, WhoopDatabase.MIGRATION_44_45.endVersion)
    }

    @Test fun parsesTheLegacyPreferenceValues() {
        assertNull(UserDataPrefsMigration.parseCaffeine("not json"))
        assertEquals(
            listOf(CaffeineIntakeRow("x", 5, null)),
            UserDataPrefsMigration.parseCaffeine("""[{"id":"x","at":5,"mg":null},{"id":"y"}]"""),
        )
    }
}
