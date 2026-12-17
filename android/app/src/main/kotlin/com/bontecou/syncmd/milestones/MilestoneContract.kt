package com.bontecou.syncmd.milestones

/**
 * The milestone table of `docs/analytics/app-milestones.md`. The server allowlist
 * (isolated-analytics `GITSYNC_APP_EVENTS`) holds exactly these name/label pairs; a pair outside
 * it is never recorded. [MilestoneContractTest] checks this enum against the doc's table.
 *
 * Every label is listed, including the ones Android never sends (see the doc's Android section and
 * [ANDROID_SENDS]).
 */
enum class MilestoneName(val wire: String, val labels: Set<String>) {
    ONBOARDING_STEP("onboarding_step", setOf("welcome", "other_ways", "token", "save_location")),
    GITHUB_SIGN_IN("github_sign_in", setOf("succeeded", "cancelled", "failed")),
    TOKEN_SIGN_IN("token_sign_in", setOf("succeeded", "failed")),
    ONBOARDING_DONE("onboarding_done", setOf("github", "token", "no_github", "demo")),
    SAVE_LOCATION("save_location", setOf("default", "custom")),
    FIRST_REPO("first_repo", setOf("cloned", "linked")),
    FIRST_SYNC("first_sync", setOf("pull", "push")),
    PAYWALL_VIEW("paywall_view", setOf("vault_check", "discover_repos", "suggested_repo", "publish_folder", "link_local_repo", "other")),
    PAYWALL_PRICE("paywall_price", setOf("loaded", "unavailable")),
    PAYWALL_TAP("paywall_tap", setOf("lifetime")),
    PURCHASE_DONE("purchase_done", setOf("lifetime", "restored")),
    PURCHASE_ISSUE("purchase_issue", setOf("cancelled", "pending", "failed", "restore_not_found")),
    ;

    companion object {
        fun fromWire(value: String): MilestoneName? = entries.firstOrNull { it.wire == value }
    }
}

/** One milestone: a contract name and one of its labels. */
data class Milestone(val name: MilestoneName, val label: String) {
    init {
        require(label in name.labels) // Only pairs in the contract table exist.
    }

    /** Storage key; names and labels never contain `|`. */
    val key: String get() = "${name.wire}|$label"

    companion object {
        /** Null for a key that is not (or no longer) in the contract. */
        fun fromKey(key: String): Milestone? {
            val separator = key.indexOf('|')
            if (separator <= 0) return null
            val name = MilestoneName.fromWire(key.substring(0, separator)) ?: return null
            val label = key.substring(separator + 1)
            return if (label in name.labels) Milestone(name, label) else null
        }
    }
}

/**
 * The pairs the Android app can send (`docs/analytics/app-milestones.md`, "Android"). Not sent:
 * `save_location` (Android's first-run sign-in shows the default clone folder without a choice),
 * `paywall_view suggested_repo` and `link_local_repo` (Android has no suggested repositories and
 * links existing clones only through repository discovery).
 */
val ANDROID_SENDS: Map<MilestoneName, Set<String>> = mapOf(
    MilestoneName.ONBOARDING_STEP to setOf("welcome", "other_ways", "token", "save_location"),
    MilestoneName.GITHUB_SIGN_IN to setOf("succeeded", "cancelled", "failed"),
    MilestoneName.TOKEN_SIGN_IN to setOf("succeeded", "failed"),
    MilestoneName.ONBOARDING_DONE to setOf("github", "token", "no_github", "demo"),
    MilestoneName.FIRST_REPO to setOf("cloned", "linked"),
    MilestoneName.FIRST_SYNC to setOf("pull", "push"),
    MilestoneName.PAYWALL_VIEW to setOf("vault_check", "discover_repos", "publish_folder", "other"),
    MilestoneName.PAYWALL_PRICE to setOf("loaded", "unavailable"),
    MilestoneName.PAYWALL_TAP to setOf("lifetime"),
    MilestoneName.PURCHASE_DONE to setOf("lifetime", "restored"),
    MilestoneName.PURCHASE_ISSUE to setOf("cancelled", "pending", "failed", "restore_not_found"),
)
