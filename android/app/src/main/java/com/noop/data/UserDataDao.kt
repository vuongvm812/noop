package com.noop.data

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Transaction

/** The v45 user-data tables Android writes. Swift twin: WhoopStore `UserDataStore`. */
@Dao
interface UserDataDao {
    /** Intakes at or after [since], newest first. */
    @Query("SELECT * FROM caffeineIntake WHERE ts >= :since ORDER BY ts DESC, id")
    suspend fun caffeineSince(since: Long): List<CaffeineIntakeRow>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsertCaffeine(rows: List<CaffeineIntakeRow>)

    @Query("DELETE FROM caffeineIntake WHERE id = :id")
    suspend fun deleteCaffeine(id: String)

    @Query("SELECT * FROM dismissedSuggestion")
    suspend fun dismissedSuggestions(): List<DismissedSuggestion>

    @Insert(onConflict = OnConflictStrategy.IGNORE)
    suspend fun addDismissedSuggestions(rows: List<DismissedSuggestion>)

    @Query("DELETE FROM dismissedSuggestion")
    suspend fun clearDismissedSuggestions()

    @Transaction
    suspend fun replaceDismissedSuggestions(rows: List<DismissedSuggestion>) {
        clearDismissedSuggestions()
        addDismissedSuggestions(rows)
    }
}
