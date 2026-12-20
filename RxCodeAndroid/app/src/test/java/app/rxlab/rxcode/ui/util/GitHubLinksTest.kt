package app.rxlab.rxcode.ui.util

import app.rxlab.rxcode.proto.ProjectCIStatus
import app.rxlab.rxcode.proto.SessionSummary
import java.time.Instant
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class GitHubLinksTest {
    private val status = ProjectCIStatus(owner = "Example", repo = "Alpha", branch = "feature", found = true, prNumber = 21)
    private val name = "example/alpha"
    private val root = "https://github.com/$name"

    @Test fun threadWinsOverCurrentBranch() {
        val thread = SessionSummary("id", UUID.randomUUID(), "Title", Instant.EPOCH, pullRequestURL = "$root/pull/42")
        val links = gitHubLinks(name, status, "feature", thread)
        assertEquals(root, links?.repository)
        assertEquals("$root/pull/42", links?.pullRequests)
        assertEquals(false, links?.isProjectFallback)
        val fallback = gitHubLinks(name, status, "feature", thread.copy(pullRequestURL = null))
        assertEquals("$root/pull/21", fallback?.pullRequests)
        assertEquals(true, fallback?.isProjectFallback)
    }

    @Test fun listForUnknownOrMismatchedPR() {
        assertNull(gitHubLinks(null, status, null))
        assertNull(gitHubLinks("../alpha", null, null))
        assertEquals("$root/pulls", gitHubLinks(name, null, null)?.pullRequests)
        assertEquals("$root/pulls", gitHubLinks(name, status, "other")?.pullRequests)
        assertEquals("$root/pulls", gitHubLinks(name, status.copy(repo = "other"), null)?.pullRequests)
        val foreign = status.copy(prNumber = null, prUrl = "https://example.org/example/alpha/pull/3")
        assertEquals("$root/pulls", gitHubLinks(name, foreign, null)?.pullRequests)
        assertEquals(7, gitHubLinks(name, foreign.copy(prUrl = "$root/pull/7"), null)?.number)
    }
}
