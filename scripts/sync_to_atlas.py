#!/usr/bin/env python3
"""Syncs staged platform JSON outputs to alfa-reza/vdp-atlas via lilac-pony.

Features:
- Sanity guard: refuses to overwrite a platform file if the new scrape is
  empty or drops by >50% compared to the existing dataset.
- Anti-churn: compares `programs` arrays ignoring `synced_at` so files with
  identical data are not touched.
- Safe auth: uses GIT_ASKPASS with GITHUB_TOKEN (never embeds tokens in URLs).
- Auto-merge: opens a non-draft PR on sync/platforms and enables GitHub
  auto-merge so changes land cleanly before the 00:00 UTC mirror job.
"""
import hashlib
import json
import os
import pathlib
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request

from datetime import datetime, timezone

ATLAS_REPO = os.environ.get("ATLAS_REPO", "alfa-reza/vdp-atlas")
SYNC_BRANCH = os.environ.get("SYNC_BRANCH", "main").strip() or "main"
BOT_NAME = "lilac-pony"
BOT_EMAIL = "235009506+lilac-pony@users.noreply.github.com"


def build_commit_message(sync_date: str | None = None) -> str:
    date_str = sync_date or datetime.now(timezone.utc).strftime("%Y-%m-%d")
    return f"chore(platforms): sync automated platform listings ({date_str})"


def gh_api(method: str, path: str, token: str, payload: dict | None = None) -> dict:
    url = f"https://api.github.com{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(
        url,
        data=data,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read().decode("utf-8")
        return json.loads(raw) if raw else {}


def enable_auto_merge(pr_node_id: str, token: str) -> None:
    query = """
    mutation($prId: ID!) {
      enablePullRequestAutoMerge(input: {pullRequestId: $prId, mergeMethod: SQUASH}) {
        pullRequest { number }
      }
    }
    """
    try:
        gh_api("POST", "/graphql", token, {"query": query, "variables": {"prId": pr_node_id}})
    except urllib.error.HTTPError as e:
        print(f"Note: could not enable auto-merge ({e.code}); PR remains open for manual merge.")


def merge_preserved_records(new_doc: dict, old_progs: list, meta: dict) -> list:
    new_progs = list(new_doc.get("programs", []))
    new_by_id = {p.get("id"): p for p in new_progs if isinstance(p, dict) and p.get("id")}
    failed_ids = set(meta.get("failed_ids") or [])
    enrichment_skipped = bool(meta.get("enrichment_skipped"))
    platform = new_doc.get("platform")

    preserved = 0
    for old_p in old_progs:
        if not isinstance(old_p, dict):
            continue
        pid = old_p.get("id")
        if not pid:
            continue
        if pid in failed_ids:
            if pid in new_by_id:
                idx = next((i for i, p in enumerate(new_progs) if isinstance(p, dict) and p.get("id") == pid), None)
                if idx is not None and new_progs[idx] != old_p:
                    new_progs[idx] = old_p
                    new_by_id[pid] = old_p
                    preserved += 1
            else:
                new_progs.append(old_p)
                new_by_id[pid] = old_p
                preserved += 1
        elif pid not in new_by_id and (
            platform == "bugbountych"
            and enrichment_skipped
            and old_p.get("offers_bounties") is True
        ):
            new_progs.append(old_p)
            new_by_id[pid] = old_p
            preserved += 1

    if preserved:
        new_progs.sort(key=lambda p: p.get("id", ""))
        print(f"{platform}: preserved {preserved} prior record(s) from partial scrape.")
    return new_progs


VALID_META_STATUSES = {"complete", "partial"}


def merge_preserved_scopes(
    new_scopes: dict,
    old_scopes: dict,
    final_program_ids: set[str],
    meta: dict,
) -> dict:
    merged = {pid: val for pid, val in new_scopes.items() if pid in final_program_ids}
    failed_ids = set(meta.get("failed_ids") or [])
    for pid in failed_ids:
        if pid in final_program_ids and pid in old_scopes:
            merged[pid] = old_scopes[pid]
    return dict(sorted(merged.items()))


EXTERNAL_PLATFORMS = {"hackerone-external"}


def validate_staged_metadata(
    src: pathlib.Path,
    raw_bytes: bytes,
    new_doc: object,
    meta_path: pathlib.Path,
    scopes_raw_bytes: bytes | None = None,
    new_scopes_doc: dict | None = None,
) -> tuple[dict | None, str | None]:
    if not isinstance(new_doc, dict):
        return None, "invalid JSON payload"
    if not meta_path.is_file():
        return None, "missing metadata"
    try:
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError) as e:
        return None, f"malformed metadata: {e}"
    if not isinstance(meta, dict):
        return None, "metadata must be an object"
    if meta.get("platform") != src.stem or new_doc.get("platform") != src.stem:
        return None, "metadata platform mismatch"
    doc_sv = new_doc.get("schema_version", 1)
    if type(doc_sv) is not int or doc_sv < 1:
        return None, f"invalid schema_version: {doc_sv!r}"
    if "schema_version" in meta:
        meta_sv = meta["schema_version"]
        if type(meta_sv) is not int or meta_sv != doc_sv:
            return None, f"metadata schema_version mismatch ({meta_sv!r} != {doc_sv!r})"
    if meta.get("status") not in VALID_META_STATUSES:
        return None, f"unrecognized metadata status: {meta.get('status')!r}"
    if meta.get("limited") is True:
        return None, "limited (--limit) output rejected for production sync"
    if "sha256" in meta:
        actual_sha = hashlib.sha256(raw_bytes).hexdigest()
        if meta["sha256"] != actual_sha:
            return None, "metadata sha256 mismatch"
    expects_sidecar = (
        meta.get("has_scope_sidecar") is True
        or "scopes_sha256" in meta
        or (doc_sv >= 2 and src.stem not in EXTERNAL_PLATFORMS)
    )
    if expects_sidecar and (scopes_raw_bytes is None or new_scopes_doc is None):
        return None, "missing staged scope sidecar"
    if scopes_raw_bytes is not None and new_scopes_doc is not None:
        if "scopes_sha256" in meta:
            actual_scopes_sha = hashlib.sha256(scopes_raw_bytes).hexdigest()
            if meta["scopes_sha256"] != actual_scopes_sha:
                return None, "metadata scopes_sha256 mismatch"
        if new_scopes_doc.get("platform") != src.stem:
            return None, "sidecar platform mismatch"
        if new_scopes_doc.get("synced_at") != new_doc.get("synced_at"):
            return None, "sidecar synced_at mismatch"
        if new_scopes_doc.get("schema_version") != doc_sv:
            return None, "sidecar schema_version mismatch"
    if "program_count" in meta and meta["program_count"] != len(new_doc.get("programs", [])):
        return None, "metadata program_count mismatch"
    if "synced_at" in meta and meta["synced_at"] != new_doc.get("synced_at"):
        return None, "metadata synced_at mismatch"
    if "failed_ids" in meta and not isinstance(meta["failed_ids"], list):
        return None, "metadata failed_ids must be a list"
    return meta, None


def validate_platform_candidate(
    new_doc: dict,
    filename: str,
    repo_dir: pathlib.Path,
    scopes_doc: dict | None = None,
) -> str | None:
    validator_script = repo_dir / "scripts" / "validate_platforms.py"
    if not validator_script.is_file():
        return None
    with tempfile.TemporaryDirectory() as tmp:
        tmp_data = pathlib.Path(tmp) / "data"
        plat_dir = tmp_data / "platforms"
        plat_dir.mkdir(parents=True)
        countries = repo_dir / "data" / "countries.json"
        if countries.is_file():
            shutil.copy2(countries, tmp_data / "countries.json")
        (plat_dir / filename).write_text(
            json.dumps(new_doc, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        if scopes_doc is not None:
            scopes_dir = plat_dir / "scopes"
            scopes_dir.mkdir(parents=True)
            (scopes_dir / filename).write_text(
                json.dumps(scopes_doc, indent=2, ensure_ascii=False) + "\n",
                encoding="utf-8",
            )
        proc = subprocess.run(
            ["python3", str(validator_script), str(tmp_data)],
            cwd=repo_dir,
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            msg = (proc.stdout + "\n" + proc.stderr).strip()
            return msg.splitlines()[0] if msg else "schema validation failed"
    return None


def sync_staged_files(
    staged_dir: pathlib.Path,
    dest_dir: pathlib.Path,
    repo_dir: pathlib.Path | None = None,
) -> tuple[list[str], list[str], list[str]]:
    updated = []
    unchanged = []
    skipped_guard = []

    for src in sorted(staged_dir.glob("*.json")):
        if src.name.endswith(".meta.json"):
            continue
        raw_bytes = src.read_bytes()
        try:
            new_doc = json.loads(raw_bytes.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as e:
            skipped_guard.append(f"{src.stem} (malformed JSON: {e})")
            continue

        staged_scopes_path = staged_dir / "scopes" / src.name
        scopes_raw_bytes = staged_scopes_path.read_bytes() if staged_scopes_path.is_file() else None
        new_scopes_doc: dict | None = None
        if scopes_raw_bytes is not None:
            try:
                new_scopes_doc = json.loads(scopes_raw_bytes.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as e:
                skipped_guard.append(f"{src.stem} (malformed scopes JSON: {e})")
                continue
            if not isinstance(new_scopes_doc, dict) or not isinstance(new_scopes_doc.get("scopes"), dict):
                skipped_guard.append(f"{src.stem} (invalid scopes payload)")
                continue

        meta_path = src.with_suffix(".meta.json")
        meta, meta_err = validate_staged_metadata(
            src,
            raw_bytes,
            new_doc,
            meta_path,
            scopes_raw_bytes=scopes_raw_bytes,
            new_scopes_doc=new_scopes_doc,
        )
        if meta_err or meta is None:
            skipped_guard.append(f"{src.stem} ({meta_err})")
            continue

        new_progs = new_doc.get("programs")
        if not isinstance(new_progs, list):
            skipped_guard.append(f"{src.stem} (programs must be a list)")
            continue
        dst = dest_dir / src.name
        dst_scopes = dest_dir / "scopes" / src.name

        old_scopes_map: dict | None = None
        if dst_scopes.is_file():
            try:
                old_scopes_doc = json.loads(dst_scopes.read_text(encoding="utf-8"))
                if isinstance(old_scopes_doc, dict) and isinstance(old_scopes_doc.get("scopes"), dict):
                    old_scopes_map = old_scopes_doc["scopes"]
            except (UnicodeDecodeError, json.JSONDecodeError):
                old_scopes_map = None

        if dst.is_file():
            old_doc = json.loads(dst.read_text(encoding="utf-8"))
            old_progs = old_doc.get("programs", []) if isinstance(old_doc, dict) else old_doc
            old_sv = old_doc.get("schema_version", 1) if isinstance(old_doc, dict) else 1
            new_sv = new_doc.get("schema_version", 1)
            same_schema = old_sv == new_sv
            if meta.get("failed_ids") or meta.get("enrichment_skipped"):
                if same_schema:
                    new_progs = merge_preserved_records(new_doc, old_progs, meta)
                    new_doc["programs"] = new_progs
                else:
                    print(
                        f"{src.stem}: schema transition ({old_sv} -> {new_sv}); "
                        "skipping prior-record preservation so incompatible records are not mixed."
                    )

            if new_scopes_doc is not None:
                final_ids = {p.get("id") for p in new_progs if isinstance(p, dict) and p.get("id")}
                new_scopes_doc["scopes"] = merge_preserved_scopes(
                    new_scopes_doc["scopes"],
                    (old_scopes_map or {}) if same_schema else {},
                    final_ids,
                    meta if same_schema else {},
                )

            if old_progs and (not new_progs or len(new_progs) < len(old_progs) * 0.5):
                skipped_guard.append(f"{src.stem} ({len(old_progs)} -> {len(new_progs)})")
                continue

            scopes_unchanged = (
                (new_scopes_doc is None and not dst_scopes.is_file())
                or (new_scopes_doc is not None and old_scopes_map == new_scopes_doc["scopes"])
            )
            if new_progs == old_progs and old_sv == new_sv and scopes_unchanged:
                unchanged.append(src.stem)
                continue
        elif not new_progs:
            skipped_guard.append(f"{src.stem} (empty)")
            continue

        if repo_dir is not None:
            val_err = validate_platform_candidate(new_doc, src.name, repo_dir, scopes_doc=new_scopes_doc)
            if val_err:
                skipped_guard.append(f"{src.stem} (validation failed: {val_err})")
                continue

        dst.write_text(json.dumps(new_doc, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        if new_scopes_doc is not None:
            dst_scopes.parent.mkdir(parents=True, exist_ok=True)
            dst_scopes.write_text(json.dumps(new_scopes_doc, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        elif dst_scopes.is_file():
            dst_scopes.unlink()
        updated.append(f"{src.stem}: {len(new_progs)}")

    # Retire legacy monolithic hackerone.json once hackerone-hosted.json is in place.
    legacy_h1 = dest_dir / "hackerone.json"
    if legacy_h1.is_file() and (dest_dir / "hackerone-hosted.json").is_file():
        legacy_h1.unlink()
        updated.append("hackerone: removed legacy file (migrated to hackerone-hosted)")

    return updated, unchanged, skipped_guard


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: sync_to_atlas.py <staged_json_dir>", file=sys.stderr)
        return 2

    staged_dir = pathlib.Path(sys.argv[1])
    token = os.environ.get("GITHUB_TOKEN", "").strip()
    if not token:
        print("ERROR: GITHUB_TOKEN is required to sync to vdp-atlas.", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = pathlib.Path(tmp)
        askpass = tmp_path / "git-askpass.sh"
        askpass.write_text("#!/bin/sh\necho \"$GITHUB_TOKEN\"\n", encoding="utf-8")
        askpass.chmod(askpass.stat().st_mode | stat.S_IXUSR)

        env = os.environ.copy()
        env["GIT_ASKPASS"] = str(askpass)
        env["GIT_TERMINAL_PROMPT"] = "0"

        repo_dir = tmp_path / "vdp-atlas"
        subprocess.run(
            ["git", "clone", "--depth=1", f"https://x-access-token@github.com/{ATLAS_REPO}.git", str(repo_dir)],
            check=True,
            env=env,
        )

        dest_dir = repo_dir / "data" / "platforms"
        dest_dir.mkdir(parents=True, exist_ok=True)

        updated, unchanged, skipped_guard = sync_staged_files(staged_dir, dest_dir, repo_dir=repo_dir)

        if skipped_guard:
            print("Sanity guard preserved existing data for:", ", ".join(skipped_guard))

        if not updated and not unchanged and skipped_guard:
            print("ERROR: all staged platform updates were rejected by sanity guard.", file=sys.stderr)
            return 1

        if not updated:
            print("No platform dataset changes detected; skipping sync.")
            return 0

        subprocess.run(["python3", "scripts/validate_platforms.py", "data"], cwd=repo_dir, check=True)

        subprocess.run(["git", "config", "user.name", BOT_NAME], cwd=repo_dir, check=True)
        subprocess.run(["git", "config", "user.email", BOT_EMAIL], cwd=repo_dir, check=True)
        if SYNC_BRANCH != "main":
            subprocess.run(["git", "checkout", "-B", SYNC_BRANCH], cwd=repo_dir, check=True)
        subprocess.run(["git", "add", "-A", "data/platforms/"], cwd=repo_dir, check=True)

        diff = subprocess.run(["git", "diff", "--cached", "--quiet"], cwd=repo_dir)
        if diff.returncode == 0:
            print("Nothing staged after git add; skipping sync.")
            return 0

        commit_msg = build_commit_message()
        subprocess.run(
            ["git", "commit", "-m", commit_msg],
            cwd=repo_dir,
            check=True,
        )

        if SYNC_BRANCH == "main":
            subprocess.run(
                ["git", "pull", "--rebase", "origin", "main"],
                cwd=repo_dir,
                check=True,
                env=env,
            )
            subprocess.run(
                ["git", "push", "origin", "main"],
                cwd=repo_dir,
                check=True,
                env=env,
            )
            print(f"Pushed updated platform datasets directly to {ATLAS_REPO}@main.")
            return 0

        subprocess.run(
            ["git", "push", "--force", "origin", SYNC_BRANCH],
            cwd=repo_dir,
            check=True,
            env=env,
        )

        body = (
            "Automated daily sync from `vdp-atlas-scraper`.\n\n"
            "Updated platforms:\n" + "\n".join(f"- {u}" for u in updated)
        )
        if skipped_guard:
            body += "\n\nPreserved existing data (sanity guard):\n" + "\n".join(f"- {s}" for s in skipped_guard)

        owner = ATLAS_REPO.split("/")[0]
        existing = gh_api("GET", f"/repos/{ATLAS_REPO}/pulls?head={owner}:{SYNC_BRANCH}&state=open", token)
        if existing:
            pr = existing[0]
            gh_api("PATCH", f"/repos/{ATLAS_REPO}/pulls/{pr['number']}", token, {"body": body})
            print(f"Updated PR #{pr['number']}: {pr['html_url']}")
        else:
            pr = gh_api(
                "POST",
                f"/repos/{ATLAS_REPO}/pulls",
                token,
                {
                    "title": "chore(platforms): automated daily platform sync",
                    "head": SYNC_BRANCH,
                    "base": "main",
                    "body": body,
                    "draft": False,
                },
            )
            print(f"Opened PR #{pr['number']}: {pr['html_url']}")
        enable_auto_merge(pr["node_id"], token)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
