package io.github.lsiudut.qvrplay

import org.junit.Assert.*
import org.junit.Test

class NotificationCenterTest {
    @Test fun unreadSurvivesRestartUntilOpened() {
        var saved = emptyList<Entry>()
        var unread = false
        fun restore() = NotificationCenter(saved, unread) { rows, flag ->
            saved = rows
            unread = flag
        }
        restore().post(Notice.SnapshotSaved, 1000)
        val center = restore()
        assertTrue(center.unread)
        center.show()
        assertFalse(restore().unread)
        center.post(Notice.ClipFailed, 2000)
        assertFalse(center.unread)
        center.dismiss()
        center.post(Notice.SignInFailed, 3000)
        assertTrue(center.unread)
        assertEquals(Notice.SignInFailed, restore().entries.first().kind)
        center.clear()
        assertTrue(restore().entries.isEmpty())
        assertFalse(restore().unread)
    }

    @Test fun onlyConsecutiveRecentDuplicatesAreGrouped() {
        val center = NotificationCenter()
        center.post(Notice.ReplayFailed, 1000)
        center.post(Notice.ReplayFailed, 2500)
        assertEquals(listOf(Entry(Notice.ReplayFailed, 2500, 2)), center.entries)
        center.post(Notice.ReplayFailed, 63000)
        center.post(Notice.SnapshotSaved, 64000)
        center.post(Notice.ReplayFailed, 65000)
        assertEquals(4, center.entries.size)
    }

    @Test fun retainsNewestHundred() {
        val center = NotificationCenter()
        repeat(112) { center.post(Notice.SnapshotSaved, it * 70_000L) }
        assertEquals(100, center.entries.size)
        assertEquals(111 * 70_000L, center.entries.first().at)
        assertEquals(12 * 70_000L, center.entries.last().at)
    }
}
