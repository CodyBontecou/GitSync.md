package com.bontecou.syncmd.milestones

import com.bontecou.syncmd.billing.PurchaseUpdate
import com.bontecou.syncmd.onboarding.GuideTarget
import com.bontecou.syncmd.sync.VaultSyncKind

/** What opened the unlock sheet (`paywall_view`). */
enum class PaywallContext(val label: String) {
    /** The vault check's "Unlock & clone" (GitHub repository picker, clone screen, remote URL clone). */
    VAULT_CHECK("vault_check"),
    /** Local repositories: adding discovered working copies. */
    DISCOVER_REPOS("discover_repos"),
    /** Publish a folder to a new GitHub repository. */
    PUBLISH_FOLDER("publish_folder"),
    /** Settings › Full access, or any other entry point. */
    OTHER("other"),
}

/**
 * Maps app state to the labels of `docs/analytics/app-milestones.md`. Pure, so the meanings stay
 * the contract's (and iOS's) under unit test.
 */
object MilestoneLabels {
    /**
     * A choice on the onboarding welcome screen. GitHub records nothing yet: its sign-in on the
     * next screen decides `github_sign_in` / `token_sign_in` and `onboarding_done`.
     */
    fun onboardingChoice(target: GuideTarget): List<Milestone> = when (target) {
        // "SSH, token or another host": the other ways in, without GitHub sign-in.
        GuideTarget.URL -> listOf(Milestone(MilestoneName.ONBOARDING_STEP, "other_ways"), Milestone(MilestoneName.ONBOARDING_DONE, "no_github"))
        GuideTarget.SAMPLE -> listOf(Milestone(MilestoneName.ONBOARDING_DONE, "demo"))
        GuideTarget.LOGIN, GuideTarget.HOME, GuideTarget.STORAGE -> emptyList()
    }

    val WELCOME = Milestone(MilestoneName.ONBOARDING_STEP, "welcome")
    val TOKEN_STEP = Milestone(MilestoneName.ONBOARDING_STEP, "token")
    val SAVE_LOCATION_STEP = Milestone(MilestoneName.ONBOARDING_STEP, "save_location")
    val DEMO = Milestone(MilestoneName.ONBOARDING_DONE, "demo")

    /** A first-run sign-in that succeeded: by browser (GitHub) or personal access token. */
    fun signedIn(withToken: Boolean): List<Milestone> = if (withToken) {
        listOf(Milestone(MilestoneName.TOKEN_SIGN_IN, "succeeded"), Milestone(MilestoneName.ONBOARDING_DONE, "token"))
    } else {
        listOf(Milestone(MilestoneName.GITHUB_SIGN_IN, "succeeded"), Milestone(MilestoneName.ONBOARDING_DONE, "github"))
    }

    fun signInFailed(withToken: Boolean): Milestone =
        if (withToken) Milestone(MilestoneName.TOKEN_SIGN_IN, "failed") else Milestone(MilestoneName.GITHUB_SIGN_IN, "failed")

    /** The person backed out while the GitHub browser sign-in was open. */
    val GITHUB_CANCELLED = Milestone(MilestoneName.GITHUB_SIGN_IN, "cancelled")

    val FIRST_CLONE = Milestone(MilestoneName.FIRST_REPO, "cloned")
    val FIRST_LINK = Milestone(MilestoneName.FIRST_REPO, "linked")

    /** A successful vault sync started from a vault screen: which directions it completed. */
    fun sync(kind: VaultSyncKind): List<Milestone> = when (kind) {
        VaultSyncKind.PULL -> listOf(PULL)
        VaultSyncKind.PUSH, VaultSyncKind.COMMIT_PUSH, VaultSyncKind.PUSH_BRANCH -> listOf(PUSH)
        VaultSyncKind.PULL_THEN_PUSH -> listOf(PULL, PUSH)
    }

    val PULL = Milestone(MilestoneName.FIRST_SYNC, "pull")
    val PUSH = Milestone(MilestoneName.FIRST_SYNC, "push")

    fun paywallView(context: PaywallContext) = Milestone(MilestoneName.PAYWALL_VIEW, context.label)

    /** The unlock sheet asked Play for the product: null when Play had no offer. */
    fun paywallPrice(loaded: Boolean) = Milestone(MilestoneName.PAYWALL_PRICE, if (loaded) "loaded" else "unavailable")

    val BUY_TAP = Milestone(MilestoneName.PAYWALL_TAP, "lifetime")
    val PURCHASED = Milestone(MilestoneName.PURCHASE_DONE, "lifetime")
    val RESTORED = Milestone(MilestoneName.PURCHASE_DONE, "restored")
    val PURCHASE_FAILED = Milestone(MilestoneName.PURCHASE_ISSUE, "failed")
    val RESTORE_NOT_FOUND = Milestone(MilestoneName.PURCHASE_ISSUE, "restore_not_found")

    /** Play's answer to a purchase started from the unlock sheet. Owned is [PURCHASED] (decided by AppUnlock). */
    fun purchaseIssue(update: PurchaseUpdate): Milestone? = when (update) {
        PurchaseUpdate.Cancelled -> Milestone(MilestoneName.PURCHASE_ISSUE, "cancelled")
        PurchaseUpdate.Pending -> Milestone(MilestoneName.PURCHASE_ISSUE, "pending")
        is PurchaseUpdate.Failed -> PURCHASE_FAILED
        is PurchaseUpdate.Owned -> null
    }
}
