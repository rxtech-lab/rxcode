package app.rxlab.rxcode.ui.util

import app.rxlab.rxcode.proto.ProjectCIStatus
import app.rxlab.rxcode.proto.SessionSummary

internal data class GitHubLinks(
    val repository: String,
    val number: Int?,
    val isProjectFallback: Boolean,
) {
    val pullRequests = if (number == null) "$repository/pulls" else "$repository/pull/$number"
}

private val repositoryPattern = Regex("[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")

internal fun gitHubLinks(
    name: String?,
    status: ProjectCIStatus?,
    branch: String?,
    session: SessionSummary? = null,
): GitHubLinks? {
    if (name == null || !repositoryPattern.matches(name) || name.split('/').any { it == "." || it == ".." }) return null
    val root = "https://github.com/$name"
    // Extract only the number so a synced URL cannot redirect to another site or repository.
    fun numberFromUrl(url: String?): Int? {
        val prefix = "$root/pull/"
        if (url == null || !url.startsWith(prefix, ignoreCase = true)) return null
        return url.drop(prefix.length).substringBefore('?').substringBefore('#').trimEnd('/')
            .toIntOrNull()?.takeIf { it > 0 }
    }
    numberFromUrl(session?.pullRequestURL)?.let { return GitHubLinks(root, it, false) }
    val match = status?.takeIf {
        "${it.owner}/${it.repo}".equals(name, ignoreCase = true) &&
            (branch == null || it.branch == null || branch == it.branch)
    }
    val number = match?.prNumber?.takeIf { it > 0 } ?: numberFromUrl(match?.prUrl)
    return GitHubLinks(root, number, session != null && number != null)
}
