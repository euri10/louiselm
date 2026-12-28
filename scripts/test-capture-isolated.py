"""Select exact, serial Capture tests after CI has prepared their isolated fixture."""

import argparse
import os
from collections import Counter
from pathlib import Path
import subprocess


# The same HTTPS test exercises different paths with and without Android.
READ = "phone_control::http::tests::https_read_reaches_a_real_headless_session"
# The Android group names also identify required release jobs.
# Balance by Gradle launches (8, 8, 8, 6, 8). The archive launch took
# 38 s vs 16–18 s for most others in CI 52169003110.
PHONE = {
    "questions": {
        "lib": [
            "phone_control::http::interaction_tests::pinned_android_and_desktop_answer_the_same_question_once",
        ],
    },
    "plans and requests": {
        "lib": [
            "phone_control::http::interaction_tests::pinned_android_and_desktop_answer_plans_and_question_sets",
            "phone_control::http::permission_tests::pinned_android_reads_current_permission_until_desktop_resolution",
            "phone_control::http::interaction_tests::pinned_android_reads_current_interaction_until_desktop_resolution",
        ],
    },
    "reconciliation and settings": {
        "lib": [
            "phone_control::http::interaction_tests::pinned_android_reconciles_answers_and_rejects_permissions",
            "phone_control::http::settings_tests::pinned_android_displays_acknowledged_session_settings",
            "phone_control::http::setting_write_tests::personal_android_changes_advertised_session_setting",
            "phone_control::http::setting_write_tests::personal_android_closes_quiet_and_working_sessions",
        ],
    },
    "reading and voice": {
        "lib": [
            READ,
            "phone_control::http::voice_tests::pinned_receiver_and_android_review_archived_voice",
            "phone_control::http::voice_job_tests::pinned_android_recording_reaches_authorized_receiver_and_editable_draft",
            "phone_control::http::voice_job_tests::send::reviewed_voice_reaches_only_the_selected_native_session",
        ],
    },
    "sending and queue": {
        "lib": [
            "cli::service::tests::phone_send::one_enrollment_sends_to_selected_agents_across_restarts",
            "cli::service::tests::phone_send::unavailable_send_then_reviewed_send_after_enablement",
            "cli::service::tests::phone_send::reviewed_drafts_survive_send_orderings_and_reconcile",
            "cli::service::tests::phone_send::cleanup::completed_send_cleanup_survives_restart_without_replaying",
            "cli::service::tests::phone_send::cleanup::owner_fenced_send_cleanup_survives_restart_without_replaying",
            "phone_control::http::selection_tests::android_selection_reaches_a_real_owner_with_no_sessions",
            "phone_control::http::create_tests::android_creation_and_replay_survive_controller_replacement",
            "phone_control::http::queue_tests::personal_android_changes_the_session_queue",
        ],
    },
}

GROUPS = {
    **PHONE,
    "exclusion": {
        "lib": [
            "phone_control::barrier::namespace_exclusion::tests::production_names_are_global_and_exclusive_in_the_namespace",
        ],
        "phone_namespace_scope": [
            "real_receiver_and_offline_cutoff_share_exclusion",
        ],
        "phone_revoke_lock": [
            "offline_forget_refuses_a_live_lock_within_a_bound",
            "offline_forget_succeeds_after_lock_owner_death_with_a_duplicate_open",
            "offline_forget_succeeds_after_receiver_death_with_duplicate_and_paused_neovim",
            "offline_forget_without_a_provable_cutoff_is_unconfirmed",
        ],
    },
    "clock": {
        "lib": [
            "phone_control::authority::sleep_clock::tests::replaced_proc_clock_sources_are_rejected",
        ],
    },
    "startup": {
        "personal_phone_startup": [
            "approved_phone_and_native_journal_survive_restart_but_missing_evidence_does_not_reset",
            "capture_only_revoke_works_while_serving_and_after_shutdown",
            "competing_service_leaves_first_publication_to_the_admin_owner",
            "concurrent_first_services_converge_on_one_durable_generation",
            "existing_pairings_never_silently_replace_a_lost_receiver_key",
            "interrupted_first_initialization_is_not_retried_as_an_empty_store",
            "lost_key_and_pairing_do_not_discard_retained_phone_state",
            "missing_or_incomplete_state_never_reopens_write_registration",
        ],
    },
    "voice": {
        "voice_cli": [
            "missing_transcription_configuration_preserves_real_capture_upload",
        ],
    },
    "registration": {
        "managed_registration_cli": [
            "pair_and_serve_consume_registration_without_granting_authority",
        ],
    },
    "roster": {
        "lib": [
            "phone_control::http::roster_tests::signed_editor_roster",
        ],
    },
    "pending": {
        "personal_phone_pending_forget": [
            "pending_commit_is_fenced_after_offline_forget_and_survives_restart",
            "restart_refuses_outstanding_proofs_and_requests_but_keeps_approval",
        ],
    },
    "editor": {
        "lib": [
            READ,
        ],
    },
}

# Spawned by the Send tests. Running it independently would test nothing.
RECEIVER = "cli::service::tests::phone_send::serve_disposable_receiver"
CRATE = Path(__file__).resolve().parents[1] / "capture-service"
CARGO = ["cargo", "test", "--offline", "--locked", "--all-features"]


def check_selection(command, expected):
    listing = subprocess.check_output(
        [*command, "--list", "--format", "terse"], cwd=CRATE, text=True
    )
    actual = Counter(line.removesuffix(": test") for line in listing.splitlines())
    wanted = Counter(expected)
    if not wanted or actual != wanted or any(n != 1 for n in wanted.values()):
        raise SystemExit(
            f"Wrong ignored test selection: missing {sorted(wanted - actual)}, "
            f"unassigned {sorted(actual - wanted)}, "
            f"duplicates {sorted(k for k, n in wanted.items() if n > 1)}"
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("group", choices=["inventory", *GROUPS])
    group = parser.parse_args().group
    if group == "inventory":
        names = [name for targets in GROUPS.values() for tests in targets.values() for name in tests]
        if READ not in GROUPS["editor"]["lib"] or READ not in GROUPS["reading and voice"]["lib"]:
            raise SystemExit("The HTTPS read test needs both the editor and Android fixtures")
        names.remove(READ)  # Only this test should be assigned twice.
        check_selection([*CARGO, "--tests", "--", "--ignored"], [RECEIVER, *names])
        print(f"All {len(names)} ignored Capture tests and one child process accounted for")
        return

    if READ in GROUPS[group].get("lib", []):
        expected = "0" if group == "editor" else "1"
        if os.environ.get("LOUISELM_TEST_ANDROID", "0") != expected:
            raise SystemExit(f"{group} requires LOUISELM_TEST_ANDROID={expected}")

    # Fixed abstract socket names must never contend with a live receiver.
    if group in {"exclusion", "startup", "voice", "registration", "pending"}:
        outer = os.environ.get("LOUISELM_HOST_NET")
        if not outer or outer == os.readlink("/proc/self/ns/net"):
            raise SystemExit("Run this group in the private network namespace prepared by CI")

    for target, names in GROUPS[group].items():
        selector = ["--lib"] if target == "lib" else ["--test", target]
        command = [*CARGO, *selector, "--", "--ignored", "--exact"]
        # Cargo returns success for an exact filter that ran zero tests.
        check_selection([*command, *names], names)
        for name in names:
            subprocess.run([*command, name], cwd=CRATE, check=True)


if __name__ == "__main__":
    main()
