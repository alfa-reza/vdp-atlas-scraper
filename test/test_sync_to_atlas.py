import hashlib
import json
import os
import pathlib
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "scripts"))
import sync_to_atlas  # noqa: E402


def make_prog(pid: str, offers_bounties: bool = False, url: str = "https://example.com/p") -> dict:
    return {
        "id": pid,
        "platform": "intigriti",
        "name": pid,
        "program_url": url,
        "website": None,
        "country_code": "GLOBAL",
        "country_basis": "domain",
        "org_type": "unknown",
        "offers_bounties": offers_bounties,
        "reward_min": None,
        "reward_max": None,
        "reward_currency": None,
        "safe_harbor": "unknown",
        "scope_in_count": 1,
        "scope_out_count": 0,
        "submission_state": "open",
        "managed": False,
    }


def atlas_repo_dir() -> pathlib.Path | None:
    """Locate a vdp-atlas checkout for cross-repository candidate validation.

    CI clones vdp-atlas and sets ATLAS_REPO_DIR; local runs may use a sibling
    checkout named vdp-atlas next to this repository.
    """
    candidates = []
    env_dir = os.environ.get("ATLAS_REPO_DIR")
    if env_dir:
        candidates.append(pathlib.Path(env_dir))
    candidates.append(pathlib.Path(__file__).resolve().parents[2] / "vdp-atlas")
    for candidate in candidates:
        if (candidate / "scripts" / "validate_platforms.py").is_file():
            return candidate
    return None


class TestSyncToAtlas(unittest.TestCase):
    def test_local_cli_requires_valid_checkout_and_accepted_data(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            staged = root / "staged"
            atlas = root / "atlas"
            staged.mkdir()
            (atlas / "data" / "platforms").mkdir(parents=True)
            (atlas / "scripts").mkdir()
            (atlas / "scripts" / "validate_platforms.py").write_text(
                "raise SystemExit(0)\n", encoding="utf-8"
            )
            args = ["sync_to_atlas.py", str(staged), str(atlas)]
            with patch.object(sys, "argv", args), patch.dict(os.environ, {}, clear=True):
                self.assertEqual(1, sync_to_atlas.main())
                doc = {"platform": "intigriti", "synced_at": "2026-12-12",
                       "programs": [make_prog("ig-one")]}
                (staged / "intigriti.json").write_text(json.dumps(doc), encoding="utf-8")
                (staged / "intigriti.meta.json").write_text(
                    json.dumps({"platform": "intigriti", "status": "complete"}),
                    encoding="utf-8",
                )
                self.assertEqual(0, sync_to_atlas.main())
                self.assertEqual(0, sync_to_atlas.main())  # unchanged is valid
                self.assertEqual(doc, json.loads(
                    (atlas / "data" / "platforms" / "intigriti.json").read_text()
                ))

    def test_partial_scrape_preserves_failed_ids(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            staged = root / "staged"
            dest = root / "dest"
            staged.mkdir()
            dest.mkdir()

            old_progs = [make_prog(f"ig-{i:03d}") for i in range(100)]
            (dest / "intigriti.json").write_text(
                json.dumps({"platform": "intigriti", "synced_at": "2026-12-11", "programs": old_progs}),
                encoding="utf-8",
            )

            new_progs = [make_prog(f"ig-{i:03d}") for i in range(99)]
            (staged / "intigriti.json").write_text(
                json.dumps({"platform": "intigriti", "synced_at": "2026-12-12", "programs": new_progs}),
                encoding="utf-8",
            )
            (staged / "intigriti.meta.json").write_text(
                json.dumps({"platform": "intigriti", "status": "partial", "failed_ids": ["ig-099"], "enrichment_skipped": False}),
                encoding="utf-8",
            )

            updated, unchanged, skipped_guard = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertEqual(["intigriti"], unchanged)
            self.assertEqual([], skipped_guard)

    def test_bugbountych_preserves_firecrawl_records_when_enrichment_skipped(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            staged = root / "staged"
            dest = root / "dest"
            staged.mkdir()
            dest.mkdir()

            vdp = make_prog(
                "bbch-vdp-1",
                offers_bounties=False,
                url="https://app.signalfisher.com/public/engagement/list",
            )
            vdp["platform"] = "bugbountych"
            expired_vdp = make_prog(
                "bbch-expired-vdp",
                offers_bounties=False,
                url="https://app.signalfisher.com/public/engagement/list",
            )
            expired_vdp["platform"] = "bugbountych"
            bb = make_prog(
                "bbch-paid-1",
                offers_bounties=True,
                url="https://app.signalfisher.com/public/engagement/list",
            )
            bb["platform"] = "bugbountych"

            (dest / "bugbountych.json").write_text(
                json.dumps(
                    {
                        "platform": "bugbountych",
                        "synced_at": "2026-12-11",
                        "programs": [bb, expired_vdp, vdp],
                    }
                ),
                encoding="utf-8",
            )
            vdp_new = dict(vdp)
            vdp_new["name"] = "Updated VDP"
            (staged / "bugbountych.json").write_text(
                json.dumps({"platform": "bugbountych", "synced_at": "2026-12-12", "programs": [vdp_new]}),
                encoding="utf-8",
            )
            (staged / "bugbountych.meta.json").write_text(
                json.dumps({"platform": "bugbountych", "status": "partial", "failed_ids": [], "enrichment_skipped": True}),
                encoding="utf-8",
            )

            updated, _, skipped_guard = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual(["bugbountych: 2"], updated)
            self.assertEqual([], skipped_guard)
            merged = json.loads((dest / "bugbountych.json").read_text(encoding="utf-8"))
            self.assertEqual(["bbch-paid-1", "bbch-vdp-1"], [p["id"] for p in merged["programs"]])

    def test_sanity_guard_flags_all_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            staged = root / "staged"
            dest = root / "dest"
            staged.mkdir()
            dest.mkdir()

            old_progs = [make_prog(f"ig-{i:03d}") for i in range(10)]
            (dest / "intigriti.json").write_text(
                json.dumps({"platform": "intigriti", "synced_at": "2026-12-11", "programs": old_progs}),
                encoding="utf-8",
            )
            (staged / "intigriti.json").write_text(
                json.dumps({"platform": "intigriti", "synced_at": "2026-12-12", "programs": [make_prog("ig-000")]}),
                encoding="utf-8",
            )
            (staged / "intigriti.meta.json").write_text(
                json.dumps({"platform": "intigriti", "status": "complete", "failed_ids": [], "enrichment_skipped": False}),
                encoding="utf-8",
            )

            updated, unchanged, skipped_guard = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertEqual([], unchanged)
            self.assertEqual(["intigriti (10 -> 1)"], skipped_guard)

    def test_hackerone_split_retires_legacy_file_and_syncs_independently(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            staged = root / "staged"
            dest = root / "dest"
            staged.mkdir()
            dest.mkdir()

            old_h1 = [make_prog("h1-old")]
            (dest / "hackerone.json").write_text(
                json.dumps({"platform": "hackerone", "synced_at": "2026-12-11", "programs": old_h1}),
                encoding="utf-8",
            )
            (dest / "hackerone-hosted.json").write_text(
                json.dumps({"platform": "hackerone-hosted", "synced_at": "2026-12-11", "programs": old_h1}),
                encoding="utf-8",
            )
            (dest / "scopes").mkdir()
            (dest / "scopes" / "hackerone-hosted.json").write_text(
                json.dumps({"platform": "hackerone-hosted", "synced_at": "2026-12-11", "scopes": {}}),
                encoding="utf-8",
            )

            platform_prog = make_prog("h1-platform-101")
            platform_prog["platform"] = "hackerone-platform"
            external = {
                "id": "h1-ext-4834",
                "platform": "hackerone-external",
                "name": "External Org",
                "program_url": "https://hackerone.com/external-org",
                "website": "https://external.example",
                "policy_url": "https://external.example/security",
                "disclosure_url": "https://external.example/report",
                "contact_email": "security@external.example",
                "country_code": "GLOBAL",
                "country_basis": "domain",
                "org_type": "unknown",
                "offers_bounties": None,
                "reward_min": None,
                "reward_max": None,
                "reward_currency": None,
                "safe_harbor": "unknown",
                "scope_in_count": None,
                "scope_out_count": None,
                "submission_state": None,
                "managed": False,
            }

            (staged / "hackerone-platform.json").write_text(
                json.dumps({"platform": "hackerone-platform", "synced_at": "2026-12-12", "programs": [platform_prog]}),
                encoding="utf-8",
            )
            (staged / "hackerone-platform.meta.json").write_text(
                json.dumps({"platform": "hackerone-platform", "status": "complete", "failed_ids": [], "enrichment_skipped": False}),
                encoding="utf-8",
            )
            (staged / "hackerone-external.json").write_text(
                json.dumps({"platform": "hackerone-external", "synced_at": "2026-12-12", "programs": [external]}),
                encoding="utf-8",
            )
            (staged / "hackerone-external.meta.json").write_text(
                json.dumps({"platform": "hackerone-external", "status": "complete", "failed_ids": [], "enrichment_skipped": False}),
                encoding="utf-8",
            )

            updated, unchanged, skipped_guard = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], unchanged)
            self.assertEqual([], skipped_guard)
            self.assertIn("hackerone-platform: 1", updated)
            self.assertIn("hackerone-external: 1", updated)
            self.assertIn("hackerone: removed legacy file hackerone.json (migrated to hackerone-platform)", updated)
            self.assertIn("hackerone: removed legacy file hackerone-hosted.json (migrated to hackerone-platform)", updated)
            self.assertFalse((dest / "hackerone.json").exists())
            self.assertFalse((dest / "hackerone-hosted.json").exists())
            self.assertFalse((dest / "scopes" / "hackerone-hosted.json").exists())
            self.assertTrue((dest / "hackerone-platform.json").is_file())
            self.assertTrue((dest / "hackerone-external.json").is_file())

    def test_limited_output_rejected_for_production_sync(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            staged = root / "staged"
            dest = root / "dest"
            staged.mkdir()
            dest.mkdir()

            (staged / "intigriti.json").write_text(
                json.dumps({"platform": "intigriti", "synced_at": "2026-12-12", "programs": [make_prog("ig-000")]}),
                encoding="utf-8",
            )
            (staged / "intigriti.meta.json").write_text(
                json.dumps({"platform": "intigriti", "status": "partial", "limited": True, "failed_ids": []}),
                encoding="utf-8",
            )

            updated, unchanged, skipped_guard = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertEqual([], unchanged)
            self.assertTrue(any("limited (--limit)" in s for s in skipped_guard))
            self.assertFalse((dest / "intigriti.json").exists())

    def test_missing_or_malformed_or_mismatched_metadata_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            staged = root / "staged"
            dest = root / "dest"
            staged.mkdir()
            dest.mkdir()

            (staged / "intigriti.json").write_text(
                json.dumps({"platform": "intigriti", "synced_at": "2026-12-12", "programs": [make_prog("ig-000")]}),
                encoding="utf-8",
            )
            (staged / "bugcrowd.json").write_text(
                json.dumps({"platform": "bugcrowd", "synced_at": "2026-12-12", "programs": [make_prog("bc-000")]}),
                encoding="utf-8",
            )
            (staged / "bugcrowd.meta.json").write_text("{not valid json", encoding="utf-8")

            (staged / "yeswehack.json").write_text(
                json.dumps({"platform": "yeswehack", "synced_at": "2026-12-12", "programs": [make_prog("ywh-000")]}),
                encoding="utf-8",
            )
            (staged / "yeswehack.meta.json").write_text(
                json.dumps({"platform": "yeswehack", "status": "complete", "sha256": "0" * 64}),
                encoding="utf-8",
            )

            updated, unchanged, skipped_guard = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertEqual([], unchanged)
            self.assertTrue(any("missing metadata" in s for s in skipped_guard))
            self.assertTrue(any("malformed metadata" in s for s in skipped_guard))
            self.assertTrue(any("sha256 mismatch" in s for s in skipped_guard))

    def test_invalid_platform_isolated_from_valid_platforms(self):
        atlas_repo = atlas_repo_dir()
        if atlas_repo is None:
            self.skipTest("vdp-atlas checkout not present (set ATLAS_REPO_DIR)")

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            staged = root / "staged"
            dest = root / "dest"
            staged.mkdir()
            dest.mkdir()

            prior = make_prog("ywh-old")
            prior["platform"] = "yeswehack"
            (dest / "yeswehack.json").write_text(
                json.dumps({"platform": "yeswehack", "synced_at": "2026-12-11", "programs": [prior]}),
                encoding="utf-8",
            )

            invalid = make_prog("ywh-bad")
            invalid["platform"] = "yeswehack"
            invalid["submission_state"] = "disabled"
            (staged / "yeswehack.json").write_text(
                json.dumps({"platform": "yeswehack", "synced_at": "2026-12-12", "programs": [invalid]}),
                encoding="utf-8",
            )
            (staged / "yeswehack.meta.json").write_text(
                json.dumps({"platform": "yeswehack", "status": "complete", "failed_ids": []}),
                encoding="utf-8",
            )

            valid = make_prog("ig-new")
            (staged / "intigriti.json").write_text(
                json.dumps({"platform": "intigriti", "synced_at": "2026-12-12", "programs": [valid]}),
                encoding="utf-8",
            )
            (staged / "intigriti.meta.json").write_text(
                json.dumps({"platform": "intigriti", "status": "complete", "failed_ids": []}),
                encoding="utf-8",
            )

            updated, unchanged, skipped_guard = sync_to_atlas.sync_staged_files(staged, dest, repo_dir=atlas_repo)
            self.assertEqual(["intigriti: 1"], updated)
            self.assertEqual([], unchanged)
            self.assertTrue(any("yeswehack (validation failed:" in s for s in skipped_guard))
            preserved_ywh = json.loads((dest / "yeswehack.json").read_text(encoding="utf-8"))
            self.assertEqual("ywh-old", preserved_ywh["programs"][0]["id"])

    def test_scope_sidecar_sync_preservation_and_antichurn(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            staged = pathlib.Path(tmp) / "staged"
            dest = pathlib.Path(tmp) / "dest"
            (staged / "scopes").mkdir(parents=True)
            (dest / "scopes").mkdir(parents=True)

            old_keep = make_prog("ig-keep")
            old_keep["scope_in_count"] = 1
            old_failed = make_prog("ig-failed")
            old_failed["scope_in_count"] = 1
            (dest / "intigriti.json").write_text(
                json.dumps({"schema_version": 2, "platform": "intigriti", "synced_at": "2026-12-10", "programs": [old_failed, old_keep]}),
                encoding="utf-8",
            )
            (dest / "scopes" / "intigriti.json").write_text(
                json.dumps({
                    "schema_version": 2,
                    "platform": "intigriti",
                    "synced_at": "2026-12-10",
                    "scopes": {
                        "ig-keep": {"in_scope": [{"target": "keep.example", "type": "url", "bounty_tier": "Tier 1"}], "out_of_scope": []},
                        "ig-failed": {"in_scope": [{"target": "failed.example", "type": "url", "bounty_tier": "Tier 2"}], "out_of_scope": []},
                    },
                }),
                encoding="utf-8",
            )

            new_keep = make_prog("ig-keep")
            new_keep["scope_in_count"] = 1
            prog_bytes = (json.dumps({"schema_version": 2, "platform": "intigriti", "synced_at": "2026-12-11", "programs": [new_keep]}, indent=2) + "\n").encode("utf-8")
            scopes_bytes = (json.dumps({
                "schema_version": 2,
                "platform": "intigriti",
                "synced_at": "2026-12-11",
                "scopes": {
                    "ig-keep": {"in_scope": [{"target": "keep.example", "type": "url", "bounty_tier": "Tier 1"}], "out_of_scope": []},
                },
            }, indent=2) + "\n").encode("utf-8")
            (staged / "intigriti.json").write_bytes(prog_bytes)
            (staged / "scopes" / "intigriti.json").write_bytes(scopes_bytes)
            (staged / "intigriti.meta.json").write_text(
                json.dumps({
                    "platform": "intigriti",
                    "schema_version": 2,
                    "status": "partial",
                    "limited": False,
                    "synced_at": "2026-12-11",
                    "program_count": 1,
                    "sha256": hashlib.sha256(prog_bytes).hexdigest(),
                    "scopes_sha256": hashlib.sha256(scopes_bytes).hexdigest(),
                    "failed_ids": ["ig-failed"],
                }),
                encoding="utf-8",
            )

            # Both program and scope for ig-failed are preserved, making the merged result identical -> unchanged!
            updated, unchanged, skipped_guard = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertEqual(["intigriti"], unchanged)
            self.assertEqual([], skipped_guard)

            # Now change ig-keep scope asset -> should update and still preserve ig-failed scope
            scopes_bytes_v2 = (json.dumps({
                "schema_version": 2,
                "platform": "intigriti",
                "synced_at": "2026-12-12",
                "scopes": {
                    "ig-keep": {"in_scope": [{"target": "keep-v2.example", "type": "url", "bounty_tier": "Tier 1"}], "out_of_scope": []},
                },
            }, indent=2) + "\n").encode("utf-8")
            prog_bytes_v2 = (json.dumps({"schema_version": 2, "platform": "intigriti", "synced_at": "2026-12-12", "programs": [new_keep]}, indent=2) + "\n").encode("utf-8")
            (staged / "intigriti.json").write_bytes(prog_bytes_v2)
            (staged / "scopes" / "intigriti.json").write_bytes(scopes_bytes_v2)
            (staged / "intigriti.meta.json").write_text(
                json.dumps({
                    "platform": "intigriti",
                    "schema_version": 2,
                    "status": "partial",
                    "limited": False,
                    "synced_at": "2026-12-12",
                    "program_count": 1,
                    "sha256": hashlib.sha256(prog_bytes_v2).hexdigest(),
                    "scopes_sha256": hashlib.sha256(scopes_bytes_v2).hexdigest(),
                    "failed_ids": ["ig-failed"],
                }),
                encoding="utf-8",
            )
            updated, unchanged, skipped_guard = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual(["intigriti: 2"], updated)
            self.assertEqual([], skipped_guard)
            synced_scopes = json.loads((dest / "scopes" / "intigriti.json").read_text(encoding="utf-8"))["scopes"]
            self.assertEqual(["ig-failed", "ig-keep"], sorted(synced_scopes.keys()))
            self.assertEqual("failed.example", synced_scopes["ig-failed"]["in_scope"][0]["target"])
            self.assertEqual("keep-v2.example", synced_scopes["ig-keep"]["in_scope"][0]["target"])

    def test_stale_sidecar_and_metadata_mismatches_handled(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            staged = pathlib.Path(tmp) / "staged"
            dest = pathlib.Path(tmp) / "dest"
            staged.mkdir(parents=True)
            (dest / "scopes").mkdir(parents=True)

            old_prog = make_prog("ig-old")
            (dest / "intigriti.json").write_text(
                json.dumps({"schema_version": 2, "platform": "intigriti", "synced_at": "2026-12-10", "programs": [old_prog]}),
                encoding="utf-8",
            )
            (dest / "scopes" / "intigriti.json").write_text(
                json.dumps({"schema_version": 2, "platform": "intigriti", "synced_at": "2026-12-10", "scopes": {"ig-old": {"in_scope": [], "out_of_scope": []}}}),
                encoding="utf-8",
            )

            # 1. Per-platform platform-program update without staged sidecar is rejected (stale sidecar not left behind with new programs)
            new_prog = make_prog("ig-new")
            prog_bytes = (json.dumps({"schema_version": 2, "platform": "intigriti", "synced_at": "2026-12-11", "programs": [new_prog]}) + "\n").encode("utf-8")
            (staged / "intigriti.json").write_bytes(prog_bytes)
            (staged / "intigriti.meta.json").write_text(
                json.dumps({"platform": "intigriti", "schema_version": 2, "status": "complete", "synced_at": "2026-12-11", "program_count": 1, "sha256": hashlib.sha256(prog_bytes).hexdigest(), "failed_ids": []}),
                encoding="utf-8",
            )
            updated, _, skipped = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertTrue(any("missing staged scope sidecar" in s for s in skipped), skipped)

            # 2. Metadata schema_version mismatch with program file is rejected
            (staged / "intigriti.meta.json").write_text(
                json.dumps({"platform": "intigriti", "schema_version": 1, "status": "complete", "synced_at": "2026-12-11", "program_count": 1, "sha256": hashlib.sha256(prog_bytes).hexdigest(), "failed_ids": []}),
                encoding="utf-8",
            )
            updated, _, skipped = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertTrue(any("metadata schema_version mismatch" in s for s in skipped), skipped)

            # 3. Sidecar synced_at mismatch with program file is rejected
            (staged / "scopes").mkdir(parents=True, exist_ok=True)
            bad_scopes = (json.dumps({"schema_version": 2, "platform": "intigriti", "synced_at": "2026-12-09", "scopes": {}}) + "\n").encode("utf-8")
            (staged / "scopes" / "intigriti.json").write_bytes(bad_scopes)
            (staged / "intigriti.meta.json").write_text(
                json.dumps({
                    "platform": "intigriti", "schema_version": 2, "has_scope_sidecar": True,
                    "status": "complete", "synced_at": "2026-12-11", "program_count": 1,
                    "sha256": hashlib.sha256(prog_bytes).hexdigest(),
                    "scopes_sha256": hashlib.sha256(bad_scopes).hexdigest(),
                    "failed_ids": [],
                }),
                encoding="utf-8",
            )
            updated, _, skipped = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertTrue(any("sidecar synced_at mismatch" in s for s in skipped), skipped)

            # 4. Reverting to compact schema (no sidecar) removes stale destination sidecar in the same step
            (staged / "scopes" / "intigriti.json").unlink()
            compact_bytes = (json.dumps({"platform": "intigriti", "synced_at": "2026-12-11", "programs": [new_prog]}) + "\n").encode("utf-8")
            (staged / "intigriti.json").write_bytes(compact_bytes)
            (staged / "intigriti.meta.json").write_text(
                json.dumps({"platform": "intigriti", "schema_version": 1, "has_scope_sidecar": False, "status": "complete", "synced_at": "2026-12-11", "program_count": 1, "sha256": hashlib.sha256(compact_bytes).hexdigest(), "failed_ids": []}),
                encoding="utf-8",
            )
            updated, _, skipped = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual(["intigriti: 1"], updated)
            self.assertEqual([], skipped)
            self.assertFalse((dest / "scopes" / "intigriti.json").exists())

    def test_transition_sync_skips_incompatible_preserved_records_and_keeps_bugcrowd_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            staged = pathlib.Path(tmp) / "staged"
            dest = pathlib.Path(tmp) / "dest"
            (staged / "scopes").mkdir(parents=True)
            dest.mkdir(parents=True)

            # Previous compact-schema Bugcrowd file has one full program and one catalog fallback
            old_full = make_prog("bc-ok")
            old_full["platform"] = "bugcrowd"
            old_full["scope_in_count"] = 1
            old_full["scope_out_count"] = 0
            old_fallback = make_prog("bc-fallback")
            old_fallback["platform"] = "bugcrowd"
            old_fallback["offers_bounties"] = None
            old_fallback["scope_in_count"] = None
            old_fallback["scope_out_count"] = None
            old_fallback["submission_state"] = None
            (dest / "bugcrowd.json").write_text(
                json.dumps({"platform": "bugcrowd", "synced_at": "2026-12-10", "programs": [old_fallback, old_full]}),
                encoding="utf-8",
            )

            # New per-platform Bugcrowd scrape includes both records (fallback carries platform_data, omitted from sidecar).
            # failed_ids contains bc-fallback (as Bugcrowd always does) plus a failed program bc-missed absent from new scrape.
            new_full = dict(old_full)
            new_full["platform_data"] = {
                "slug": "ok",
                "brief_url": "/engagements/ok",
                "category": "bug_bounty",
                "catalog_fallback": False,
                "reward_ranges": [],
            }
            new_fallback = dict(old_fallback)
            new_fallback["platform_data"] = {
                "slug": "fallback",
                "brief_url": "/engagements/fallback",
                "category": "vdp",
                "catalog_fallback": True,
                "reward_ranges": [],
            }
            prog_bytes = (
                json.dumps({
                    "schema_version": 2,
                    "platform": "bugcrowd",
                    "synced_at": "2026-12-11",
                    "programs": [new_fallback, new_full],
                }, indent=2) + "\n"
            ).encode("utf-8")
            scopes_bytes = (
                json.dumps({
                    "schema_version": 2,
                    "platform": "bugcrowd",
                    "synced_at": "2026-12-11",
                    "scopes": {
                        "bc-ok": {
                            "in_scope": [{"target": "ok.example", "type": "website", "group_index": 0}],
                            "out_of_scope": [],
                        }
                    },
                }, indent=2) + "\n"
            ).encode("utf-8")
            (staged / "bugcrowd.json").write_bytes(prog_bytes)
            (staged / "scopes" / "bugcrowd.json").write_bytes(scopes_bytes)
            (staged / "bugcrowd.meta.json").write_text(
                json.dumps({
                    "platform": "bugcrowd",
                    "schema_version": 2,
                    "has_scope_sidecar": True,
                    "status": "partial",
                    "limited": False,
                    "synced_at": "2026-12-11",
                    "program_count": 2,
                    "sha256": hashlib.sha256(prog_bytes).hexdigest(),
                    "scopes_sha256": hashlib.sha256(scopes_bytes).hexdigest(),
                    "failed_ids": ["bc-fallback", "bc-missed"],
                }),
                encoding="utf-8",
            )

            repo_dir = atlas_repo_dir()
            updated, unchanged, skipped = sync_to_atlas.sync_staged_files(staged, dest, repo_dir=repo_dir)
            self.assertEqual(["bugcrowd: 2"], updated)
            self.assertEqual([], unchanged)
            self.assertEqual([], skipped)

            synced = json.loads((dest / "bugcrowd.json").read_text(encoding="utf-8"))
            self.assertEqual(2, synced["schema_version"])
            by_id = {p["id"]: p for p in synced["programs"]}
            self.assertEqual(["bc-fallback", "bc-ok"], sorted(by_id.keys()))
            self.assertTrue(by_id["bc-fallback"]["platform_data"]["catalog_fallback"])
            self.assertIn("platform_data", by_id["bc-ok"])

    def test_non_integer_schema_version_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            staged = pathlib.Path(tmp) / "staged"
            dest = pathlib.Path(tmp) / "dest"
            staged.mkdir(parents=True)
            dest.mkdir(parents=True)

            bad_doc_bytes = (
                json.dumps({"schema_version": "2", "platform": "intigriti", "synced_at": "2026-12-11", "programs": [make_prog("ig-1")]}) + "\n"
            ).encode("utf-8")
            (staged / "intigriti.json").write_bytes(bad_doc_bytes)
            (staged / "intigriti.meta.json").write_text(
                json.dumps({
                    "platform": "intigriti",
                    "schema_version": "2",
                    "status": "complete",
                    "synced_at": "2026-12-11",
                    "program_count": 1,
                    "sha256": hashlib.sha256(bad_doc_bytes).hexdigest(),
                    "failed_ids": [],
                }),
                encoding="utf-8",
            )
            updated, _, skipped = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertTrue(any("invalid schema_version" in s for s in skipped), skipped)

            good_doc_bytes = (
                json.dumps({"schema_version": 2, "platform": "intigriti", "synced_at": "2026-12-11", "programs": [make_prog("ig-1")]}) + "\n"
            ).encode("utf-8")
            (staged / "intigriti.json").write_bytes(good_doc_bytes)
            (staged / "intigriti.meta.json").write_text(
                json.dumps({
                    "platform": "intigriti",
                    "schema_version": True,
                    "status": "complete",
                    "synced_at": "2026-12-11",
                    "program_count": 1,
                    "sha256": hashlib.sha256(good_doc_bytes).hexdigest(),
                    "failed_ids": [],
                }),
                encoding="utf-8",
            )
            updated, _, skipped = sync_to_atlas.sync_staged_files(staged, dest)
            self.assertEqual([], updated)
            self.assertTrue(any("metadata schema_version mismatch" in s for s in skipped), skipped)


if __name__ == "__main__":
    unittest.main()
