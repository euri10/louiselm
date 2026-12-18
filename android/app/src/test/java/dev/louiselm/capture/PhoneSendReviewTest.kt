package dev.louiselm.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PhoneSendReviewTest {
    private val grant = PhoneControlGrant("11".repeat(16), 1, "22".repeat(32), "33".repeat(32), "44".repeat(32), TEST_PHONE_READ_KEY_HASH)
    private val target = PhoneControlTarget("aa".repeat(16), "bb".repeat(16))
    private val saved = PhoneOfflineSource(grant.receiverIdentity, target, "Saved Session", "mock", "/work")
    private val review = PhoneSendReview(
        PhoneControlPeriod(grant, "55".repeat(16), phoneControlWorkingKey().private, 0, readOnly = true), target,
        PhoneControlReply.SessionPage(target.controllerId, target.subjectId, "66".repeat(16), 1, "running",
            emptyList(), 0, true, PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false)),
        PhoneDraft(saved, "example", emptyList()), "example", 0, null, null, PhoneSendChoices(true, null, null),
    )

    @Test
    fun currentSelectionTakesPrecedenceOverTheRestoredDraftName() {
        assertEquals("Current Session", review.copy(destination = saved.copy(name = "Current Session")).destinationName("Open Session"))
        assertEquals("Saved Session", review.copy(destination = saved.copy(name = " ")).destinationName("Open Session"))
        assertEquals("Saved Session", review.copy(destination = saved.copy(name = "Open Session")).destinationName("Open Session"))
        assertEquals("Saved Session", review.destinationName("Open Session"))
    }

    @Test
    fun detachedDraftCannotNameAnotherDestination() {
        val other = "cc".repeat(16)
        for (source in listOf(saved.copy(receiver = "dd".repeat(32)),
            saved.copy(target = target.copy(controllerId = other)), saved.copy(target = target.copy(subjectId = other)))) {
            val detached = review.copy(draft = review.draft.copy(source = source), detached = source)
            assertNull(detached.destinationName("Open Session"))
            assertEquals("Saved Session", detached.copy(destination = saved).destinationName("Open Session"))
        }
    }
}
