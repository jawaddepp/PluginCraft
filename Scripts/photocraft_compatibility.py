#!/usr/bin/env python3
"""Qualify an exact official PhotoCraft release before publishing a matching payload.

Only standard-library Python is used. Fixtures generated here are original synthetic
pixels. No licensed CCX, account state, installed user app, or upstream repository is
modified. Discovery and qualification need no write token; publication is a separate
command/job. A failed command is a failed gate, including an unavailable native UI.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import platform
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile
import zlib

PROJECT = "jawaddepp/PluginCraft"
UPSTREAM = "storytold/photocraft"
OFFICIAL_REQUIREMENT = '=anchor apple generic and identifier "ai.storyteller.photocraft" and certificate leaf[subject.OU] = "DJ6XS33FX8"'
VERSION = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\Z")
SHA1 = re.compile(r"[0-9a-f]{40}\Z")
SHA256 = re.compile(r"[0-9a-f]{64}\Z")
API_LIMIT = 8 << 20
ASSET_LIMIT = 768 << 20
REQUIRED_GATES = {
    "reviewed-patch-apply", "reviewed-patch-reverse-check", "parity-forward", "parity-reverse",
    "helper-tests", "resolver-tests", "swift-host-typecheck", "editor-dock-key-tests", "editor-dock-layout-tests", "history-sync-smoke", "history-version-tests", "history-version-test-count", "worker-tests", "worker-test-count",
    "panelactions", "panelnativeactions", "panelactionordering", "paneldownloadbridge", "panelstorageurl", "panelkeyboardshortcuts",
    "panelcolorpicker", "panelcolorpickerintegration", "panelnativehistory", "panel-feedback-logic",
    "ccx-smoke", "uxp-smoke", "panel-smoke", "native-release-build", "native-cli-build",
    "candidate-signature", "native-history-sync", "actual-worker-native-and-psd-reapply", "official-developer-id", "official-arm64", "patcher-build", "payload-format-smoke",
    "patcher-package", "inplace-and-native-bridge", "official-stock-still-signed", "patcher-archive-parity",
    "unpacked-patcher-signature", "source-archive-parity",
}

# Newer payloads must preserve the real renderer and its native dialog, not only
# compile the new parameter keys. Older reviewed baselines retain their gates.
TILT_DISTORTION_TESTS = {
    "tilt-distortion-algo": (17, (
        "gallery::tilt_shift_tests::tilt_shift_matches_frozen_kernel_at_band_boundaries_and_edges",
        "gallery::tilt_distortion_tests::positive_streaks_along_rays_and_negative_along_circles_about_the_centre",
        "gallery::tilt_distortion_tests::distortion_acts_below_the_band_by_default_and_on_both_sides_when_symmetric_turning_with_it",
        "gallery::tilt_distortion_tests::production_output_keeps_the_sharp_band_and_undistorted_side_exactly",
        "gallery::tilt_distortion_tests::declared_halo_covers_every_streak_tap",
        "gallery::tilt_distortion_tests::distortion_tiles_seamlessly_in_every_model_with_selections",
        "gallery::tilt_distortion_tests::streaks_conserve_energy_keep_hdr_and_premultiply_alpha_in_every_layout",
        "gallery::tilt_distortion_tests::admission_charges_distorted_windows_and_keeps_plain_estimates",
    )),
    "tilt-distortion-engine": (3, (
        "filters_ext::tilt_distortion_tests::tilt_distortion_zero_and_legacy_records_keep_the_same_pixels_and_history",
        "filters_ext::tilt_distortion_tests::tilt_distortion_commands_change_pixels_and_undo_without_touching_unselected_pixels",
        "filters_ext::tilt_distortion_tests::tilt_distortion_smart_filter_survives_save_reopen_reedit_and_undo",
    )),
    "tilt-distortion-ui": (3, (
        "dialogs::filter_dialog::tilt_distortion_tests::tilt_distortion_keyboard_controls_cancel_without_editing_the_document",
        "dialogs::filter_dialog::tilt_distortion_tests::tilt_distortion_native_preview_matches_ok_and_undo_restores_the_source",
        "dialogs::filter_dialog::tilt_distortion_tests::tilt_distortion_controls_fit_laptop_and_desktop_in_both_themes",
    )),
}

TILT_CONTROL_UI_TESTS = (
    "dialogs::filter_dialog::tilt_distortion_tests::tilt_distortion_side_panel_leaves_the_canvas_clear_and_band_fields_folded",
    "dialogs::filter_dialog::tilt_distortion_tests::tilt_distortion_band_position_is_keyboard_reachable_and_keeps_its_edits",
    "dialogs::filter_dialog::tilt_distortion_tests::tilt_distortion_native_panel_yields_to_the_workspace_and_returns_after_cancel",
)


def requires_tilt_distortion(candidate: dict) -> bool:
    return version_key(candidate["version"]) >= (0, 24, 5) and version_key(candidate["pluginVersion"]) >= (0, 4, 22)


def requires_tilt_controls(candidate: dict) -> bool:
    return version_key(candidate["version"]) >= (0, 24, 6) and version_key(candidate["pluginVersion"]) >= (0, 4, 23)


def tilt_distortion_test_count(log: Path, group: str, *, compact_controls: bool = False) -> int:
    minimum, names = TILT_DISTORTION_TESTS[group]
    if compact_controls and group == "tilt-distortion-ui":
        minimum, names = max(minimum, 6), names + TILT_CONTROL_UI_TESTS
    text = log.read_text()
    results = re.findall(r"test result: ok\. (\d+) passed; (\d+) failed; (\d+) ignored;", text)
    require(len(results) == 1 and int(results[0][0]) >= minimum and results[0][1:] == ("0", "0"),
            "The Tilt-Shift distortion tests must run with no failures or ignored tests.")
    for name in names:
        require(re.search(r"^test " + re.escape(name) + r" \.\.\. ok$", text, re.MULTILINE) is not None,
                "A required Tilt-Shift distortion regression did not run and pass.")
    return int(results[0][0])


class QualificationError(RuntimeError):
    pass


def require(condition: bool, message: str) -> None:
    if not condition:
        raise QualificationError(message)


def version_key(value: str) -> tuple[int, int, int]:
    require(isinstance(value, str) and VERSION.fullmatch(value) is not None, "Expected an exact x.y.z release version.")
    return tuple(map(int, value.split(".")))


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


@dataclass(frozen=True)
class Baseline:
    version: str
    commit: str
    patch: str
    sha256: str


def registry(path: Path) -> list[Baseline]:
    result = []
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        require(len(fields) == 4, f"Registry row {number} must have four tab-separated fields.")
        row = Baseline(*fields)
        version_key(row.version)
        require(SHA1.fullmatch(row.commit) is not None and SHA256.fullmatch(row.sha256) is not None,
                f"Registry row {number} has an invalid immutable fingerprint.")
        require(row.patch == f"PhotoCraft-v{row.version}.patch", f"Registry row {number} has an unexpected patch path.")
        require(not any(old.version == row.version for old in result), "Registry contains a duplicate version.")
        require(sha256(path.parent / row.patch) == row.sha256, f"Reviewed patch fingerprint differs for PhotoCraft {row.version}.")
        result.append(row)
    require(bool(result), "No reviewed PhotoCraft source baseline is available.")
    return sorted(result, key=lambda row: version_key(row.version))


def choose_baseline(rows: list[Baseline], version: str) -> Baseline:
    candidates = [row for row in rows if version_key(row.version) <= version_key(version)]
    require(bool(candidates), f"PhotoCraft {version} predates every reviewed source baseline; an older integration must be reviewed first.")
    return max(candidates, key=lambda row: version_key(row.version))


class Redirects(urllib.request.HTTPRedirectHandler):
    def __init__(self, hosts: set[str]):
        self.hosts = hosts

    def redirect_request(self, request, fp, code, message, headers, new_url):
        parsed = urllib.parse.urlsplit(new_url)
        require(parsed.scheme == "https" and parsed.hostname in self.hosts and parsed.port in (None, 443)
                and parsed.username is None and parsed.password is None, "A download redirected outside the trusted GitHub hosts.")
        require("Authorization" not in request.headers, "Authenticated API redirects are not permitted.")
        return super().redirect_request(request, fp, code, message, headers, new_url)


def api(path: str, *, method: str = "GET", body=None, missing=False, token=False):
    require(path.startswith(f"/repos/{PROJECT}/") or path.startswith(f"/repos/{UPSTREAM}/")
            or path in (f"/repos/{PROJECT}", f"/repos/{UPSTREAM}"), "Unexpected API repository.")
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "PluginCraft-compatibility",
               "X-GitHub-Api-Version": "2022-11-28", "Cache-Control": "no-cache"}
    secret = os.environ.get("GH_TOKEN", "")
    if token:
        require(bool(secret), "Publication needs the job-scoped GitHub token.")
    if secret:
        headers["Authorization"] = "Bearer " + secret
    data = None if body is None else json.dumps(body).encode()
    if data is not None:
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request("https://api.github.com" + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.build_opener(Redirects(set())).open(request, timeout=45) as response:
            raw = response.read(API_LIMIT + 1)
    except urllib.error.HTTPError as error:
        if missing and error.code == 404:
            return None
        raise QualificationError(f"GitHub API request failed with HTTP {error.code}.") from error
    require(len(raw) <= API_LIMIT, "GitHub API response exceeds the discovery limit.")
    return json.loads(raw)


def releases(repo: str):
    for page in range(1, 11):
        values = api(f"/repos/{repo}/releases?per_page=100&page={page}")
        require(isinstance(values, list), "Unexpected GitHub release response.")
        yield from (value for value in values if not value.get("draft") and not value.get("prerelease"))
        if len(values) < 100:
            return
    raise QualificationError("Release discovery exceeded 1,000 entries; update the bounded discovery strategy.")


def tag_commit(repo: str, tag: str) -> str:
    value = api(f"/repos/{repo}/git/ref/tags/{urllib.parse.quote(tag, safe='')}")["object"]
    for _ in range(5):
        require(SHA1.fullmatch(value.get("sha", "")) is not None, "The release tag has no immutable commit.")
        if value.get("type") == "commit":
            return value["sha"]
        require(value.get("type") == "tag", "The release tag points to an unsupported Git object.")
        value = api(f"/repos/{repo}/git/tags/{value['sha']}")["object"]
    raise QualificationError("The release tag has too many indirections.")


def stock_asset(release: dict, version: str) -> dict:
    name = f"photocraft-{version}-macos-universal.dmg"
    values = [asset for asset in release.get("assets", []) if asset.get("name") == name and asset.get("state") == "uploaded"]
    require(len(values) == 1, f"The official release must contain exactly one {name} asset.")
    asset = values[0]
    expected = f"https://github.com/{UPSTREAM}/releases/download/v{version}/{name}"
    digest = asset.get("digest", "")
    require(isinstance(digest, str) and digest.startswith("sha256:") and SHA256.fullmatch(digest[7:]) is not None,
            "The official DMG has no SHA256 release-asset digest.")
    require(asset.get("browser_download_url") == expected and 0 < asset.get("size", 0) <= ASSET_LIMIT,
            "The official DMG URL or size is unexpected.")
    return {"name": name, "url": expected, "size": asset["size"], "sha256": digest[7:]}


def plugin_version(root: Path) -> str:
    value = plistlib.loads((root / "Info.plist").read_bytes())["CFBundleShortVersionString"]
    version_key(value)
    return value


def command_output(args: list[str], cwd: Path | None = None, env: dict | None = None) -> str:
    return subprocess.check_output(args, cwd=cwd, env=env, text=True).strip()


def build_identity(candidate: dict) -> str:
    """Identify one integration and official build, including same-version rebuilds."""
    version_key(candidate["version"])
    version_key(candidate["pluginVersion"])
    plugin_commit, upstream_commit = candidate["pluginCommit"], candidate["upstreamCommit"]
    stock = candidate["stock"]
    require(isinstance(plugin_commit, str) and SHA1.fullmatch(plugin_commit) is not None
            and isinstance(upstream_commit, str) and SHA1.fullmatch(upstream_commit) is not None,
            "Build identity requires full immutable source commits.")
    require(isinstance(stock.get("sha256"), str) and SHA256.fullmatch(stock["sha256"]) is not None
            and type(stock.get("size")) is int and 0 < stock["size"] <= ASSET_LIMIT,
            "Build identity requires the official stock fingerprint and size.")
    fields = {"pluginCommit": plugin_commit, "upstreamCommit": upstream_commit,
              "stockSHA256": stock["sha256"], "stockSize": stock["size"],
              "version": candidate["version"], "pluginVersion": candidate["pluginVersion"]}
    return hashlib.sha256(json.dumps(fields, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def compatibility_tag(candidate: dict) -> str:
    return f"compat-photocraft-{candidate['version']}-plugincraft-{candidate['pluginVersion']}-{build_identity(candidate)}"


def has_published_payload(candidate: dict, published: dict) -> bool:
    """An asset with the same name in another build does not qualify this build."""
    tag, name = candidate["releaseTag"], candidate["assetName"]
    if (published.get("tag_name") != tag or published.get("draft") is not False
            or published.get("prerelease") is not False or not published.get("published_at")):
        return False
    assets = [asset for asset in published.get("assets", []) if asset.get("name") == name]
    if len(assets) != 1:
        return False
    asset = assets[0]
    digest = asset.get("digest")
    return (asset.get("state") == "uploaded" and type(asset.get("size")) is int and 0 < asset["size"] <= 384 << 20
            and isinstance(digest, str) and digest.startswith("sha256:") and SHA256.fullmatch(digest[7:]) is not None
            and asset.get("browser_download_url") == f"https://github.com/{PROJECT}/releases/download/{tag}/{name}")


def discover(root: Path, requested: str, output: Path, force: bool) -> dict:
    if requested:
        version_key(requested)
    require(api(f"/repos/{PROJECT}").get("private") is False, "This workflow is restricted to the free public repository.")
    rows = registry(root / "NativeHost/SupportedVersions.tsv")
    release = api(f"/repos/{UPSTREAM}/releases/tags/v{requested}") if requested else api(f"/repos/{UPSTREAM}/releases/latest")
    require(not release.get("draft") and not release.get("prerelease"), "Only published stable PhotoCraft releases can be qualified.")
    tag = release.get("tag_name", "")
    require(tag.startswith("v"), "The official tag does not name a version.")
    version = tag[1:]
    version_key(version)
    require(not requested or requested == version, "The requested version and official release differ.")
    baseline = choose_baseline(rows, version)
    plugin = plugin_version(root)
    asset_name = f"PluginCraft-v{plugin}-PhotoCraft-{version}-Patch-arm64.zip"
    commit = command_output(["git", "rev-parse", "HEAD"], root)
    require(SHA1.fullmatch(commit) is not None, "PluginCraft must be checked out at an immutable commit.")
    published_at = release.get("published_at", "")
    require(isinstance(published_at, str), "Missing official release timestamp.")
    datetime.fromisoformat(published_at.replace("Z", "+00:00"))
    result = {"schema": 1, "shouldRun": True, "version": version, "upstreamTag": tag,
              "upstreamCommit": tag_commit(UPSTREAM, tag), "publishedAt": published_at,
              "baseline": asdict(baseline), "pluginVersion": plugin, "pluginCommit": commit,
              "assetName": asset_name, "stock": stock_asset(release, version)}
    result["releaseTag"] = compatibility_tag(result)
    existing = any(has_published_payload(result, published) for published in releases(PROJECT))
    result["shouldRun"] = force or not existing
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(result, indent=2) + "\n")
    github_output = os.environ.get("GITHUB_OUTPUT")
    if github_output:
        with open(github_output, "a") as handle:
            handle.write(f"should_run={'true' if result['shouldRun'] else 'false'}\nversion={version}\n")
    print(f"PhotoCraft {version}: {'qualification required' if result['shouldRun'] else 'matching payload already published'}.")
    return result


def validate_candidate(candidate: dict) -> None:
    require(candidate.get("schema") == 1 and candidate.get("shouldRun") is True, "Discovery did not request qualification.")
    version_key(candidate["version"])
    version_key(candidate["pluginVersion"])
    require(SHA1.fullmatch(candidate["pluginCommit"]) is not None and SHA1.fullmatch(candidate["upstreamCommit"]) is not None,
            "Candidate source commits must be immutable Git fingerprints.")
    require(candidate["upstreamTag"] == "v" + candidate["version"], "Only an exact official version tag can be qualified.")
    require(candidate["assetName"] == f"PluginCraft-v{candidate['pluginVersion']}-PhotoCraft-{candidate['version']}-Patch-arm64.zip",
            "Unexpected candidate asset name.")
    stock = candidate["stock"]
    name = f"photocraft-{candidate['version']}-macos-universal.dmg"
    require(stock.get("name") == name and stock.get("url") == f"https://github.com/{UPSTREAM}/releases/download/v{candidate['version']}/{name}"
            and isinstance(stock.get("size"), int) and 0 < stock["size"] <= ASSET_LIMIT
            and SHA256.fullmatch(stock.get("sha256", "")) is not None, "Candidate has unexpected official stock metadata.")
    require(candidate["releaseTag"] == compatibility_tag(candidate), "Unexpected candidate release tag.")
    timestamp = datetime.fromisoformat(candidate["publishedAt"].replace("Z", "+00:00"))
    require(timestamp.tzinfo is not None, "Candidate release timestamp must include its time zone.")


def download(asset: dict, path: Path) -> None:
    url = urllib.parse.urlsplit(asset["url"])
    require(url.scheme == "https" and url.netloc == "github.com" and url.path.startswith(f"/{UPSTREAM}/releases/download/"),
            "Only official PhotoCraft release downloads are allowed.")
    digest = hashlib.sha256()
    count = 0
    opener = urllib.request.build_opener(Redirects({"github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"}))
    request = urllib.request.Request(asset["url"], headers={"User-Agent": "PluginCraft-compatibility"})
    with opener.open(request, timeout=90) as response, path.open("xb") as handle:
        while block := response.read(1 << 20):
            count += len(block)
            require(count <= asset["size"] <= ASSET_LIMIT, "The official download exceeded its expected size.")
            digest.update(block)
            handle.write(block)
    require(count == asset["size"] and digest.hexdigest() == asset["sha256"], "The official download failed size or SHA256 verification.")


class Gates:
    def __init__(self, logs: Path):
        logs.mkdir(parents=True, exist_ok=True)
        self.logs = logs
        self.passed = []

    def run(self, name: str, args, *, cwd=None, env=None, timeout=7200, capture=False) -> bytes | None:
        require(re.fullmatch(r"[a-z0-9-]+", name) is not None, "Invalid gate name.")
        command = [str(arg) for arg in args]
        try:
            with (self.logs / f"{name}.log").open("wb") as log:
                result = subprocess.run(command, cwd=cwd, env=env, stdout=subprocess.PIPE if capture else log,
                                        stderr=log, timeout=timeout, check=False)
                if capture:
                    log.write(result.stdout)
            if result.returncode:
                raise subprocess.CalledProcessError(result.returncode, command)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as error:
            if capture and isinstance(error, subprocess.TimeoutExpired) and error.stdout:
                with (self.logs / f"{name}.log").open("ab") as log:
                    log.write(error.stdout)
            # Keep a machine-readable failure and a visible Actions summary even
            # when no qualified output exists. Never include commands or log
            # contents: either may contain paths or data from the build input.
            failure = {"gate": name, "log": f"{name}.log", "passedGates": self.passed.copy(),
                       "returncode": getattr(error, "returncode", None),
                       "timedOut": isinstance(error, subprocess.TimeoutExpired)}
            (self.logs / "qualification-failure.json").write_text(json.dumps(failure, indent=2) + "\n")
            if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
                with open(summary, "a") as handle:
                    handle.write(f"\n### Compatibility qualification stopped\n\nFailed gate: `{name}`. "
                                 f"See `{name}.log` in the `qualification-logs` artifact. "
                                 "No payload was qualified or published.\n")
            print(f"FAIL {name}; see qualification-logs/{name}.log", file=sys.stderr, flush=True)
            raise
        self.passed.append(name)
        print(f"PASS {name}", flush=True)
        return result.stdout if capture else None


def source_patch(root: Path, engine: Path, candidate: dict, gates: Gates, env: dict) -> tuple[Path, str]:
    """Apply the reviewed patch to its exact base, then forward-port with full-index 3-way context."""
    row = Baseline(**candidate["baseline"])
    reviewed = root / "NativeHost" / row.patch
    require(sha256(reviewed) == row.sha256, "The reviewed baseline patch changed after discovery.")
    gates.run("git-init", ["git", "init", "--quiet", engine])
    gates.run("git-origin", ["git", "remote", "add", "origin", f"https://github.com/{UPSTREAM}.git"], cwd=engine)
    gates.run("fetch-immutable-source", ["git", "fetch", "--no-tags", "--filter=blob:none", "--depth=1", "origin", row.commit, candidate["upstreamCommit"]], cwd=engine)
    gates.run("checkout-reviewed-base", ["git", "checkout", "--quiet", "--detach", row.commit], cwd=engine)
    gates.run("reviewed-patch-check", ["git", "apply", "--check", "--unidiff-zero", reviewed], cwd=engine)
    gates.run("reviewed-patch-apply", ["git", "apply", "--unidiff-zero", reviewed], cwd=engine)
    gates.run("reviewed-patch-reverse-check", ["git", "apply", "--reverse", "--check", "--unidiff-zero", reviewed], cwd=engine)
    gates.run("reviewed-source-stage", ["git", "add", "--all"], cwd=engine)
    gates.run("reviewed-source-commit", ["git", "commit", "--quiet", "--no-gpg-sign", "-m", "Reviewed PluginCraft source " + candidate["pluginCommit"]], cwd=engine, env=env)
    base_tree = command_output(["git", "rev-parse", row.commit + "^{tree}"], engine)
    if row.commit != candidate["upstreamCommit"]:
        comparison = api(f"/repos/{UPSTREAM}/compare/{row.commit}...{candidate['upstreamCommit']}")
        require(comparison.get("merge_base_commit", {}).get("sha") == row.commit,
                "The requested release does not descend from the selected reviewed baseline.")
        context = gates.run("contextual-feature-diff", ["git", "diff", "--no-ext-diff", "--full-index", "-U3", row.commit, "HEAD"], cwd=engine, capture=True)
        contextual = engine.parent / "reviewed-context.patch"
        contextual.write_bytes(context)
        gates.run("checkout-new-upstream", ["git", "checkout", "--quiet", "--detach", candidate["upstreamCommit"]], cwd=engine)
        # A conflict is a failure. No reject files, whitespace overrides or automatic resolution.
        try:
            gates.run("forward-port-three-way", ["git", "apply", "--3way", contextual], cwd=engine)
        except subprocess.CalledProcessError as error:
            conflicts = command_output(["git", "diff", "--name-only", "--diff-filter=U"], engine).splitlines()
            if conflicts:
                # File paths originate in upstream Git. Bound and quote them for
                # diagnostics; never resolve a semantic conflict automatically.
                names = json.dumps(conflicts[:16], ensure_ascii=True)[:2048]
                diff = subprocess.check_output(["git", "diff", "--no-ext-diff", "--cc", "--", *conflicts], cwd=engine)
                (gates.logs / "forward-port-conflicts.diff").write_bytes(diff[:2 << 20])
                if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
                    with open(summary, "a") as handle:
                        handle.write("\nConflicted source paths: `" + names.replace("`", "\\u0060")
                                     + "`. The conflict diff is in `qualification-logs`.\n")
                raise QualificationError(f"PhotoCraft {candidate['version']} source conflicts: {names}. "
                                         "Review these changes before publishing support; no payload was generated.") from error
            raise
        gates.run("ported-source-stage", ["git", "add", "--all"], cwd=engine)
        gates.run("ported-source-commit", ["git", "commit", "--quiet", "--no-gpg-sign", "-m", f"PluginCraft for PhotoCraft {candidate['version']} from {candidate['pluginCommit']}"], cwd=engine, env=env)
    gates.run("source-whitespace", ["git", "diff", "--check", candidate["upstreamCommit"], "HEAD"], cwd=engine)
    patch = engine.parent / f"PhotoCraft-v{candidate['version']}.patch"
    patch.write_bytes(gates.run("generated-source-patch", ["git", "diff", "--no-ext-diff", "-U0", candidate["upstreamCommit"], "HEAD"], cwd=engine, capture=True))
    expected = command_output(["git", "rev-parse", "HEAD^{tree}"], engine)
    # Verify the published patch produces the exact compiled tree and restores the exact base.
    parity = engine.parent / "parity"
    gates.run("parity-worktree", ["git", "worktree", "add", "--quiet", "--detach", parity, candidate["upstreamCommit"]], cwd=engine)
    gates.run("parity-forward", ["git", "apply", "--index", "--unidiff-zero", patch], cwd=parity)
    require(command_output(["git", "write-tree"], parity) == expected, "Generated patch does not reproduce the compiled source tree.")
    gates.run("parity-reverse", ["git", "apply", "--index", "--reverse", "--unidiff-zero", patch], cwd=parity)
    require(command_output(["git", "write-tree"], parity) == command_output(["git", "rev-parse", candidate["upstreamCommit"] + "^{tree}"], engine),
            "Reversing the generated patch did not reproduce the official source tree.")
    require(base_tree == command_output(["git", "rev-parse", row.commit + "^{tree}"], engine), "Reviewed baseline changed during qualification.")
    gates.run("parity-cleanup", ["git", "worktree", "remove", "--force", parity], cwd=engine)
    return patch, expected


def official_stock(work: Path, candidate: dict, gates: Gates) -> Path:
    dmg = work / candidate["stock"]["name"]
    download(candidate["stock"], dmg)
    attached = gates.run("mount-official-stock", ["/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-plist", dmg], capture=True)
    entities = plistlib.loads(attached).get("system-entities", [])
    mounts = [Path(item["mount-point"]) for item in entities if "mount-point" in item]
    try:
        apps = [mount / "PhotoCraft.app" for mount in mounts if (mount / "PhotoCraft.app").is_dir()]
        require(len(apps) == 1, "The official DMG must contain one root PhotoCraft.app.")
        stock = work / "stock/PhotoCraft.app"
        stock.parent.mkdir()
        gates.run("copy-official-stock", ["/usr/bin/ditto", "--norsrc", "--noextattr", "--noacl", apps[0], stock])
    finally:
        for mount in mounts:
            gates.run("unmount-official-stock", ["/usr/bin/hdiutil", "detach", mount])
    info = plistlib.loads((stock / "Contents/Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == "ai.storyteller.photocraft" and info.get("CFBundleExecutable") == "PhotoCraft"
            and info.get("CFBundleShortVersionString") == candidate["version"] and "PluginCraftInPlacePatch" not in info,
            "The stock application identity differs from the official release.")
    gates.run("official-developer-id", ["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", OFFICIAL_REQUIREMENT, stock])
    executable = stock / "Contents/MacOS/PhotoCraft"
    (gates.logs / "official-stock-identity.json").write_text(json.dumps({
        "version": info["CFBundleShortVersionString"], "executableSHA256": sha256(executable),
        "dmgSHA256": candidate["stock"]["sha256"],
    }, indent=2) + "\n")
    gates.run("official-architectures", ["/usr/bin/lipo", executable, "-archs"])
    gates.run("official-arm64", ["/usr/bin/lipo", executable, "-verify_arch", "arm64"])
    return stock


def png_bytes(pixels: bytes, width: int, height: int) -> bytes:
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    scanlines = b"".join(b"\0" + pixels[y * width * 4:(y + 1) * width * 4] for y in range(height))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(scanlines)) + chunk(b"IEND", b"")


def png_rgba(path: Path) -> bytes:
    raw, offset, packed, header = path.read_bytes(), 8, bytearray(), None
    require(raw.startswith(b"\x89PNG\r\n\x1a\n"), "Worker result is not a PNG.")
    while offset < len(raw):
        length = struct.unpack(">I", raw[offset:offset + 4])[0]
        kind, data = raw[offset + 4:offset + 8], raw[offset + 8:offset + 8 + length]
        offset += length + 12
        if kind == b"IHDR":
            header = struct.unpack(">IIBBBBB", data)
        elif kind == b"IDAT":
            packed.extend(data)
    require(header is not None, "Worker result has no PNG header.")
    width, height, depth, kind, _, _, interlace = header
    require((width, height) == (64, 48) and depth == 8 and kind in (2, 6) and interlace == 0, "Unexpected worker fixture geometry/format.")
    channels, output = (4 if kind == 6 else 3), bytearray()
    stride = width * channels
    scanlines = zlib.decompress(packed)
    require(len(scanlines) == height * (stride + 1), "Invalid PNG scanline length.")
    previous = bytearray(stride)
    for y in range(height):
        flag = scanlines[y * (stride + 1)]
        row = bytearray(scanlines[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for x in range(stride):
            a, b, c = (row[x - channels] if x >= channels else 0), previous[x], (previous[x - channels] if x >= channels else 0)
            if flag == 0:
                prediction = 0
            elif flag == 1:
                prediction = a
            elif flag == 2:
                prediction = b
            elif flag == 3:
                prediction = (a + b) // 2
            elif flag == 4:
                p = a + b - c
                distances = abs(p - a), abs(p - b), abs(p - c)
                prediction = a if distances[0] <= min(distances[1:]) else b if distances[1] <= distances[2] else c
            else:
                raise QualificationError("Unsupported PNG scanline filter.")
            row[x] = (row[x] + prediction) & 255
        if channels == 4:
            output.extend(row)
        else:
            for x in range(width):
                output.extend(row[x * 3:x * 3 + 3] + b"\xff")
        previous = row
    return bytes(output)


def worker_transport(executable: Path, work: Path, gates: Gates, *, requires_checkpoints: bool = False) -> None:
    """Exercise the signed release binary in fresh processes, including editable PSD re-apply."""
    work.mkdir()
    original = bytearray(64 * 48 * 4)
    for y in range(5, 40):
        for x in range(5, 58):
            original[(y * 64 + x) * 4:(y * 64 + x + 1) * 4] = bytes((x * 11 % 256, y * 17 % 256, (x + y) * 7 % 256, 255))
    def offset(dx, dy):
        return {"command": "step", "descriptor": {"_obj": "offset", "horizontal": dx, "vertical": dy,
                "fill": {"_enum": "fillMode", "_value": "background"}}}
    def exchange(name, requests, source, source_name):
        directory = work / name
        directory.mkdir()
        (directory / source_name).write_bytes(source)
        for number, request in enumerate(requests, 1):
            request["id"] = number
        result = subprocess.run([executable, "--plugincraft-workspace", directory], input="".join(json.dumps(row) + "\n" for row in requests),
                                text=True, capture_output=True, timeout=90, check=True)
        replies = [json.loads(line) for line in result.stdout.splitlines()]
        (gates.logs / f"worker-{name}.log").write_text(result.stdout + result.stderr)
        require(len(replies) == len(requests) and all(row.get("ok") is True for row in replies), f"Actual worker transport failed in {name}.")
        if requires_checkpoints:
            require(replies[0].get("result", {}).get("value", {}).get("historyCheckpoints") is True,
                    "The actual worker must advertise native history checkpoints.")
        return directory, replies[-1]["result"]["value"]
    first, result = exchange("first", [{"command": "begin"}, {"command": "step", "descriptor": {"_obj": "newPlacedLayer"}},
                            offset(3, -2), {"command": "finish", "preferLayeredResult": True}], png_bytes(original, 64, 48), "source.png")
    index = result["resultLayerIndex"]
    require(result.get("nativeBytes", 0) > 0, "Actual worker failed to deliver an editable source.")
    second, _ = exchange("native-reapply", [{"command": "begin", "sourceLayerIndex": index}, offset(-3, 2), {"command": "finish"}],
                         (first / "result.pcraft").read_bytes(), "source.pcraft")
    require(png_rgba(second / "result.png") == original, "Native re-apply did not restore the original pixels.")
    third, result = exchange("psd-reapply", [{"command": "begin", "sourceLayerIndex": index}, offset(0, 0),
                                           {"command": "finish", "renderOnly": True, "retainEditableSource": True}],
                             (second / "result.psd").read_bytes(), "source.psd")
    require(png_rgba(third / "result.png") == original and result.get("nativeBytes", 0) > 0,
            "PSD re-apply lost pixels or editability.")
    gates.passed.append("actual-worker-native-and-psd-reapply")


def worker_test_count(log: Path, *, requires_checkpoints: bool = False) -> int:
    text = log.read_text()
    results = re.findall(r"test result: ok\. (\d+) passed; (\d+) failed; (\d+) ignored;", text)
    minimum = 61 if requires_checkpoints else 57
    require(len(results) == 1 and int(results[0][0]) >= minimum and results[0][1:] == ("0", "0"),
            f"The full worker module must run at least its {minimum} reviewed tests with no failures or ignored tests.")
    for name in ("editing_a_nested_smart_object_after_a_psd_restore_keeps_only_the_files_in_use",
                 "rewrapping_unpacked_contents_after_a_psd_restore_keeps_only_the_files_in_use",
                 "wrapping_an_unedited_restored_smart_object_keeps_the_file_it_uses"):
        require(re.search(r"^test actionjson::layered_transfer_tests::" + name + r" \.\.\. ok$", text, re.MULTILINE) is not None,
                "The nested-transfer regressions and referenced-source control must all run and pass.")
    for module, names in (
        ("adjust::group_offset_tests", (
            "offset_on_an_unpacked_group_shifts_its_layer_and_keeps_the_group_mask_in_place",
            "group_offset_reaches_every_nested_pixel_layer_and_smart_object_in_one_undoable_edit",
            "group_offset_on_an_empty_or_uniform_group_succeeds_without_an_edit",
            "group_offset_refuses_without_a_partial_edit_when_any_layer_cannot_be_offset",
            "worker_offsets_the_group_an_unpacked_masked_source_leaves_active")),
        ("mapper::tests", (
            "unsupported_action_diagnostics_stay_bounded_and_never_echo_unrecognized_text",
            "unsupported_actions_name_the_refused_action_field_or_mode_without_descriptor_values")),
    ):
        for name in names:
            require(re.search(r"^test actionjson::" + module + "::" + name + r" \.\.\. ok$", text, re.MULTILINE) is not None,
                    "The group-offset and bounded-diagnostic regressions must all run and pass.")
    if requires_checkpoints:
        for name in ("nested_rollback_restores_each_scope_and_the_workspace_keeps_editing",
                     "rollback_undoes_pixel_writes_and_contents_open_and_close",
                     "checkpoint_ids_are_validated_and_the_live_count_is_bounded",
                     "checkpoint_retained_tiles_count_against_the_worker_budget_until_released"):
            require(re.search(r"^test actionjson::checkpoint_tests::" + name + r" \.\.\. ok$", text, re.MULTILINE) is not None,
                    "The native workspace checkpoint regressions must all run and pass.")
    return int(results[0][0])


def history_version_test_count(log: Path) -> int:
    text = log.read_text()
    results = re.findall(r"test result: ok\. (\d+) passed; (\d+) failed; (\d+) ignored;", text)
    require(len(results) == 1 and int(results[0][0]) >= 14 and results[0][1:] == ("0", "0"),
            "The history and guard module must run at least its 14 reviewed tests with no failures or ignored tests.")
    for name in ("plugincraft_content_stamps_follow_history_versions_and_nothing_else",
                 "plugincraft_content_stamps_are_not_reissued_after_a_context_reset"):
        require(re.search(r"^test control::tests::" + name + r" \.\.\. ok$", text, re.MULTILINE) is not None,
                "The native history stamp regressions must both run and pass.")
    return int(results[0][0])


def inventory(root: Path) -> dict[str, tuple]:
    result = {}
    for path in root.rglob("*"):
        relative = path.relative_to(root).as_posix()
        if path.is_symlink():
            result[relative] = ("link", os.readlink(path))
        elif path.is_file():
            result[relative] = ("file", stat.S_IMODE(path.stat().st_mode), sha256(path))
    return result


def verify_zip(archive: Path, expected_root: Path) -> None:
    expected = inventory(expected_root)
    prefix = expected_root.name + "/"
    observed, names = {}, set()
    with zipfile.ZipFile(archive) as package:
        for member in package.infolist():
            name = member.filename
            components = PurePosixPath(name).parts
            require(name.startswith(prefix) and not name.startswith("/") and "\\" not in name
                    and not any(part in (".", "..") for part in components), "Unsafe or unexpected release ZIP path.")
            key = name.rstrip("/").casefold()
            require(key not in names, "Duplicate release ZIP path.")
            names.add(key)
            if member.is_dir():
                continue
            require(not member.flag_bits & 1, "Encrypted release ZIP member.")
            relative = name[len(prefix):]
            mode = member.external_attr >> 16
            data = package.read(member)
            if stat.S_ISLNK(mode):
                observed[relative] = ("link", data.decode())
            else:
                require(stat.S_IFMT(mode) in (0, stat.S_IFREG), "Special file in release ZIP.")
                observed[relative] = ("file", stat.S_IMODE(mode), hashlib.sha256(data).hexdigest())
    require(observed == expected, "Release ZIP differs from the verified directory's bytes, paths or modes.")


def source_bundle(root: Path, destination: Path, candidate: dict, patch: Path, work: Path, gates: Gates) -> None:
    stage = work / f"PluginCraft-v{candidate['pluginVersion']}-PhotoCraft-{candidate['version']}-source"
    stage.mkdir()
    archive = work / "plugin-source.tar"
    archive.write_bytes(subprocess.check_output(["git", "archive", candidate["pluginCommit"]], cwd=root))
    with tarfile.open(archive) as source:
        source.extractall(stage, filter="data")
    shutil.copyfile(patch, stage / "NativeHost" / patch.name)
    rows = registry(root / "NativeHost/SupportedVersions.tsv")
    replacement = Baseline(candidate["version"], candidate["upstreamCommit"], patch.name, sha256(patch))
    rows = [row for row in rows if row.version != replacement.version] + [replacement]
    (stage / "NativeHost/SupportedVersions.tsv").write_text("# PhotoCraft version\timmutable upstream commit\tpatch file\tSHA-256\n" + "".join(
        "\t".join((row.version, row.commit, row.patch, row.sha256)) + "\n" for row in sorted(rows, key=lambda row: version_key(row.version))))
    (stage / "COMPATIBILITY.json").write_text(json.dumps({"pluginSourceCommit": candidate["pluginCommit"], "upstreamCommit": candidate["upstreamCommit"],
        "version": candidate["version"], "generatedPatchSHA256": sha256(patch)}, indent=2) + "\n")
    gates.run("source-archive", ["/usr/bin/ditto", "-c", "-k", "--norsrc", "--noextattr", "--noacl", "--keepParent", stage, destination])
    verify_zip(destination, stage)
    # Source-only archive must never carry private build profiles or third-party packages.
    require(not any(part in (".build", ".git", "node_modules") or part.lower().endswith(".ccx")
                    for path in inventory(stage) for part in PurePosixPath(path).parts), "Private runtime material found in source archive.")
    gates.passed.append("source-archive-parity")


def qualify(root: Path, candidate_path: Path, work: Path, output: Path) -> dict:
    require(platform.system() == "Darwin" and platform.machine() == "arm64", "Qualification requires a macOS ARM64 host.")
    candidate = json.loads(candidate_path.read_text())
    validate_candidate(candidate)
    require(command_output(["git", "rev-parse", "HEAD"], root) == candidate["pluginCommit"], "Qualification source differs from discovery.")
    subprocess.run(["git", "diff", "--quiet", "HEAD", "--"], cwd=root, check=True)
    require(plugin_version(root) == candidate["pluginVersion"], "PluginCraft's version changed after discovery.")
    rows = registry(root / "NativeHost/SupportedVersions.tsv")
    require(asdict(choose_baseline(rows, candidate["version"])) == candidate["baseline"], "Reviewed baseline differs from discovery.")
    require(tag_commit(UPSTREAM, candidate["upstreamTag"]) == candidate["upstreamCommit"], "Official release tag changed after discovery.")
    require(not work.exists() and not output.exists(), "Use fresh qualification and output directories.")
    work.mkdir(parents=True)
    output.mkdir(parents=True)
    gates = Gates(work / "logs")
    env = os.environ.copy()
    # Build scripts never inherit the publication credential or a local developer's profile.
    for key in list(env):
        if key in ("GH_TOKEN", "GITHUB_TOKEN") or key.startswith(("PHOTOCRAFT_", "PLUGINCRAFT_")):
            del env[key]
    env.update(GIT_AUTHOR_NAME="PluginCraft compatibility", GIT_AUTHOR_EMAIL="compatibility@users.noreply.github.com",
               GIT_COMMITTER_NAME="PluginCraft compatibility", GIT_COMMITTER_EMAIL="compatibility@users.noreply.github.com",
               GIT_AUTHOR_DATE=candidate["publishedAt"], GIT_COMMITTER_DATE=candidate["publishedAt"],
               CARGO_TARGET_DIR=str(work / "target"), CARGO_BUILD_JOBS="2", CARGO_PROFILE_RELEASE_CODEGEN_UNITS="16",
               CARGO_PROFILE_RELEASE_LTO="false", RUSTUP_TOOLCHAIN=os.environ.get("RUSTUP_TOOLCHAIN", "stable"),
               CARGO_ENCODED_RUSTFLAGS=f"--remap-path-prefix={Path.home()}=/build\x1f--remap-path-prefix={work}=/build",
               GIT_TERMINAL_PROMPT="0")
    engine = work / "engine"
    patch, tree = source_patch(root, engine, candidate, gates, env)
    import tomllib
    engine_version = tomllib.loads((engine / "Cargo.toml").read_text())["workspace"]["package"]["version"]
    require(engine_version == candidate["version"], "The ported source version differs from the official release.")
    gates.run("swift-toolchain", ["/usr/bin/xcrun", "swiftc", "--version"])
    gates.run("rust-toolchain", ["rustc", "--version"], env=env)
    gates.run("node-toolchain", ["node", "--version"])
    gates.run("helper-tests", [sys.executable, "-m", "unittest", "discover", "-s", "Scripts/tests", "-v"], cwd=root)
    for suite in ("PanelActions", "PanelNativeActions", "PanelActionOrdering", "PanelDownloadBridge", "PanelStorageURL", "PanelKeyboardShortcuts", "PanelColorPicker", "PanelColorPickerIntegration", "PanelNativeHistory"):
        gates.run(suite.lower(), ["node", f"Tests/{suite}.cjs"], cwd=root)
    gates.run("panel-feedback-logic", [root / "Tests/PanelFeedbackLogic.sh"], cwd=root)
    gates.run("swift-host-typecheck", ["/usr/bin/xcrun", "swiftc", "-typecheck", "-warnings-as-errors", "-swift-version", "6", "Shared/UXPWire.swift", *sorted(root.glob("Sources/*.swift"))], cwd=root)
    gates.run("editor-dock-key-tests", [root / "Tests/EditorPanelDockKeys.sh"], cwd=root, env=env)
    gates.run("editor-dock-layout-tests", [root / "Tests/EditorPanelDockLayout.sh"], cwd=root, env=env)
    gates.run("resolver-tests", [root / "Tests/PatchResolverSmoke.sh"], cwd=root, env=env)
    gates.run("history-sync-smoke", [root / "Tests/PhotoCraftHistorySync.sh"], cwd=root, env=env)
    gates.run("history-version-tests", ["cargo", "test", "--locked", "--release", "-p", "photocraft-ui-egui", "--features", "plugincraft", "--lib", "plugincraft_", "--", "--test-threads=4"], cwd=engine, env=env)
    history_version_count = history_version_test_count(gates.logs / "history-version-tests.log")
    gates.passed.append("history-version-test-count")
    tilt_counts = {}
    if requires_tilt_distortion(candidate):
        for name, package, features, test_filter in (
            ("tilt-distortion-algo", "photocraft-algo", [], "tilt"),
            ("tilt-distortion-engine", "photocraft-engine-core", [], "tilt_distortion"),
            ("tilt-distortion-ui", "photocraft-ui-egui", ["--features", "plugincraft"], "tilt_distortion"),
        ):
            gates.run(name, ["cargo", "test", "--locked", "--release", "-p", package, *features,
                             "--lib", test_filter, "--", "--test-threads=1"], cwd=engine, env=env)
            tilt_counts[name] = tilt_distortion_test_count(gates.logs / (name + ".log"), name,
                                                          compact_controls=requires_tilt_controls(candidate))
        gates.passed.append("tilt-distortion-test-count")
    gates.run("ccx-smoke", [root / "Tests/CCXSmoke.sh"], cwd=root, env=env)
    gates.run("uxp-smoke", [root / "Tests/UXPSmoke.sh"], cwd=root, env=env)
    gates.run("panel-smoke", [root / "Tests/PanelSmoke.sh"], cwd=root, env=env)
    # This is the complete worker module, not one selected regression or an ignored-test run.
    gates.run("worker-tests", ["cargo", "test", "--locked", "--release", "-p", "photocraft", "--bin", "photocraft", "--features", "plugincraft,heif", "actionjson::", "--", "--test-threads=1"], cwd=engine, env=env)
    requires_checkpoints = version_key(candidate["version"]) >= version_key("0.24.3")
    worker_count = worker_test_count(gates.logs / "worker-tests.log", requires_checkpoints=requires_checkpoints)
    gates.passed.append("worker-test-count")
    app = work / "Candidate/PhotoCraft with PluginCraft.app"
    env["PLUGINCRAFT_NATIVE_BUNDLE"] = str(app)
    gates.run("native-release-build", [root / "build-native.sh", engine], cwd=root, env=env)
    gates.run("native-cli-build", ["cargo", "build", "--release", "--locked", "-p", "photocraft-cli", "--features", "heif"], cwd=engine, env=env)
    cli = work / "target/release/photocraft-cli"
    require(cli.is_file(), "The full bridge gate requires the native CLI; optional coverage must not silently disappear.")
    env["PLUGINCRAFT_TEST_CLI"] = str(cli)
    executable = app / "Contents/MacOS/PhotoCraft"
    gates.run("candidate-signature", ["/usr/bin/codesign", "--verify", "--deep", "--strict", app])
    gates.run("native-history-sync", [root / "Tests/PhotoCraftHistorySync.sh", executable], cwd=root, env=env)
    worker_transport(executable, work / "worker-transport", gates, requires_checkpoints=requires_checkpoints)
    stock = official_stock(work, candidate, gates)
    patcher = work / "PluginCraftPatcher"
    gates.run("patcher-build", ["/usr/bin/xcrun", "swiftc", "-O", "-warnings-as-errors", "-swift-version", "6", "-parse-as-library", "-target", "arm64-apple-macos13.0",
                               "NativeHost/InPlacePatcher.swift", "NativeHost/PatchResolver.swift", "-lz", "-o", patcher], cwd=root)
    gates.run("patcher-package", [root / "make-in-place-patch.sh", stock, app, patcher, work / "Package"], cwd=root, env=env)
    patcher_app = work / "Package/PhotoCraft PluginCraft Patcher.app"
    manifest = json.loads((patcher_app / "Contents/Resources/PatchManifest.json").read_text())
    payload_resources = patcher_app / "Contents/Resources"
    require(manifest.get("formatVersion") == 2 and manifest.get("architecture") == "arm64"
            and manifest.get("stockVersion") == candidate["version"]
            and manifest.get("stockExecutableSHA256") == sha256(stock / "Contents/MacOS/PhotoCraft")
            and manifest.get("patchedExecutableSHA256") == sha256(executable)
            and type(manifest.get("patchedExecutableSize")) is int
            and manifest.get("patchedExecutableSize") == executable.stat().st_size
            and (payload_resources / "PhotoCraft.gz").is_file() and not (payload_resources / "PhotoCraft.bsdiff").exists(),
            "The packaged payload manifest differs from the tested applications.")
    # Damaged format 2 packages must fail before the swap; this gate launches no app.
    gates.run("payload-format-smoke", [root / "Tests/InPlacePatchFormatSmoke.sh", stock, patcher_app], cwd=root, env=env)
    # InPlacePatchSmoke includes the complete bridge suite; do not run a second duplicate suite.
    gates.run("inplace-and-native-bridge", [root / "Tests/InPlacePatchSmoke.sh", stock, patcher_app], cwd=root, env=env)
    gates.run("official-stock-still-signed", ["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", OFFICIAL_REQUIREMENT, stock])
    archive = output / candidate["assetName"]
    gates.run("patcher-archive", ["/usr/bin/ditto", "-c", "-k", "--norsrc", "--noextattr", "--noacl", "--keepParent", patcher_app, archive])
    verify_zip(archive, patcher_app)
    gates.passed.append("patcher-archive-parity")
    unpack = work / "unpacked"
    gates.run("patcher-unpack", ["/usr/bin/ditto", "-x", "-k", archive, unpack])
    gates.run("unpacked-patcher-signature", ["/usr/bin/codesign", "--verify", "--deep", "--strict", unpack / patcher_app.name])
    require(inventory(unpack / patcher_app.name) == inventory(patcher_app), "Unpacked patcher differs from the tested package.")
    shutil.copyfile(patch, output / patch.name)
    source_archive = output / f"PluginCraft-v{candidate['pluginVersion']}-PhotoCraft-{candidate['version']}-source.zip"
    source_bundle(root, source_archive, candidate, patch, work, gates)
    report = {"schema": 1, "status": "qualified", "candidate": candidate, "sourceTree": tree,
              "engineCommit": command_output(["git", "rev-parse", "HEAD"], engine), "passedGates": gates.passed,
              "stockExecutableSHA256": sha256(stock / "Contents/MacOS/PhotoCraft"), "patchedExecutableSHA256": sha256(executable),
              "hostSHA256": sha256(app / "Contents/Frameworks/libPluginCraftHost.dylib"), "sourcePatchSHA256": sha256(patch),
              "nativeCliPresent": True, "workerTestCount": worker_count, "historyVersionTestCount": history_version_count, "licensedPluginGuiTested": False,
              "tiltDistortionTestCounts": tilt_counts,
              "toolchains": {"rust": command_output(["rustc", "--version"], env=env), "swift": command_output(["/usr/bin/xcrun", "swiftc", "--version"]), "python": platform.python_version()}}
    verification = output / "VERIFICATION.md"
    verification.write_text(f"# PhotoCraft {candidate['version']} compatibility qualification\n\n"
        f"PluginCraft source: `{candidate['pluginCommit']}`. Official source: `{candidate['upstreamCommit']}`.\n\n"
        "All listed gates completed on a macOS ARM64 host. A missing native UI, conflict, failed test, signature mismatch or archive mismatch fails qualification.\n\n"
        + "\n".join(f"- {name}" for name in gates.passed) + "\n\n"
        "The stock app passed the official Developer ID requirement. The patcher and modified app use local signatures. The generated source patch was checked forward and backward against exact Git trees.\n\n"
        "Native and worker fixtures use original synthetic pixels. No licensed third-party panel was opened; this does not establish Photoshop pixel parity or universal plug-in compatibility.\n")
    report["artifacts"] = [{"name": path.name, "size": path.stat().st_size, "sha256": sha256(path)} for path in sorted(output.iterdir())]
    (output / "qualification.json").write_text(json.dumps(report, indent=2) + "\n")
    (output / "SHA256SUMS.txt").write_text("".join(f"{sha256(path)}  {path.name}\n" for path in sorted(output.iterdir()) if path.name != "SHA256SUMS.txt"))
    print(f"Qualified PhotoCraft {candidate['version']}; no publication performed.")
    return report


def publication_files(output: Path, expected_commit: str) -> tuple[dict, list[Path]]:
    report = json.loads((output / "qualification.json").read_text())
    require(report.get("schema") == 1 and report.get("status") == "qualified" and report["candidate"]["pluginCommit"] == expected_commit,
            "Publication requires a qualified artifact from this exact PluginCraft source commit.")
    candidate = report["candidate"]
    validate_candidate(candidate)
    minimum_worker_tests = 61 if version_key(candidate["version"]) >= version_key("0.24.3") else 57
    require(REQUIRED_GATES.issubset(report.get("passedGates", [])) and report.get("workerTestCount", 0) >= minimum_worker_tests
            and report.get("historyVersionTestCount", 0) >= 14
            and report.get("nativeCliPresent") is True, "The required compatibility gates did not all complete.")
    if requires_tilt_distortion(candidate):
        required = set(TILT_DISTORTION_TESTS) | {"tilt-distortion-test-count"}
        counts = report.get("tiltDistortionTestCounts", {})
        require(isinstance(counts, dict) and required.issubset(report.get("passedGates", []))
                and all(type(counts.get(group)) is int and counts[group] >= minimum
                        for group, (minimum, _) in TILT_DISTORTION_TESTS.items()),
                "The required Tilt-Shift distortion gates did not all complete.")
        if requires_tilt_controls(candidate):
            require(counts["tilt-distortion-ui"] >= 6, "The compact Tilt-Shift controls were not qualified.")
    names = set()
    for artifact in report["artifacts"]:
        name = artifact["name"]
        require(Path(name).name == name and name not in names, "Unsafe or duplicate publication filename.")
        path = output / name
        require(path.is_file() and not path.is_symlink() and path.stat().st_size == artifact["size"] and sha256(path) == artifact["sha256"], "A qualified publication artifact changed.")
        names.add(name)
    expected_names = {candidate["assetName"], f"PhotoCraft-v{candidate['version']}.patch", "VERIFICATION.md",
                      f"PluginCraft-v{candidate['pluginVersion']}-PhotoCraft-{candidate['version']}-source.zip"}
    require(names == expected_names, "The compatibility artifacts do not match the expected patch, source and verification set.")
    names.update(("qualification.json", "SHA256SUMS.txt"))
    require({path.name for path in output.iterdir()} == names, "Publication directory contains unexpected files.")
    expected = "".join(f"{sha256(output / name)}  {name}\n" for name in sorted(names - {"SHA256SUMS.txt"}))
    require((output / "SHA256SUMS.txt").read_text() == expected, "Publication checksum inventory differs from the qualified files.")
    return report, [output / name for name in sorted(names)]


def publish(root: Path, output: Path) -> None:
    require(os.environ.get("GITHUB_REPOSITORY") == PROJECT and os.environ.get("GITHUB_REF") == "refs/heads/main",
            "Automatic publication is restricted to the public project's main branch.")
    commit = command_output(["git", "rev-parse", "HEAD"], root)
    require(commit == os.environ.get("GITHUB_SHA"), "Publication checkout differs from the workflow commit.")
    report, paths = publication_files(output, commit)
    candidate, tag = report["candidate"], report["candidate"]["releaseTag"]
    reference = f"/repos/{PROJECT}/git/ref/tags/{urllib.parse.quote(tag, safe='')}"
    if api(reference, missing=True) is None:
        # A draft release may not create its Git reference until publication. Create
        # the immutable reference first; a race/conflict fails rather than overwrites.
        # https://docs.github.com/en/rest/git/refs#create-a-reference
        api(f"/repos/{PROJECT}/git/refs", method="POST", token=True,
            body={"ref": f"refs/tags/{tag}", "sha": commit})
    require(tag_commit(PROJECT, tag) == commit, "The compatibility release tag points to another source commit.")
    existing = api(f"/repos/{PROJECT}/releases/tags/{tag}", missing=True)
    body = (output / "VERIFICATION.md").read_text()
    if existing is None:
        release = api(f"/repos/{PROJECT}/releases", method="POST", token=True,
                      body={"tag_name": tag, "target_commitish": commit, "name": f"PhotoCraft {candidate['version']} compatibility · PluginCraft {candidate['pluginVersion']}",
                            "body": body, "draft": True, "prerelease": False, "make_latest": "false"})
    else:
        release = existing
        require(release.get("body") == body and release.get("prerelease") is False, "An existing compatibility release has different qualification metadata.")
    require(tag_commit(PROJECT, tag) == commit, "The compatibility release tag points to another source commit.")
    remote = {asset["name"]: asset for asset in release.get("assets", [])}
    require(set(remote).issubset(path.name for path in paths), "Existing release contains unexpected assets; nothing was overwritten.")
    for path in paths:
        expected = "sha256:" + sha256(path)
        if path.name in remote:
            require(remote[path.name].get("digest") == expected and remote[path.name].get("size") == path.stat().st_size,
                    "An existing release asset differs; immutable payloads are never overwritten.")
            continue
        require(release.get("draft") is True, "A published compatibility release is incomplete; nothing was changed.")
        url = f"https://uploads.github.com/repos/{PROJECT}/releases/{release['id']}/assets?name={urllib.parse.quote(path.name)}"
        secret = os.environ.get("GH_TOKEN", "")
        require(bool(secret), "Publication needs the job-scoped GitHub token.")
        request = urllib.request.Request(url, data=path.read_bytes(), method="POST",
                  headers={"Authorization": "Bearer " + secret, "Content-Type": "application/octet-stream", "User-Agent": "PluginCraft-compatibility"})
        with urllib.request.build_opener(Redirects(set())).open(request, timeout=300) as response:
            uploaded = json.loads(response.read(API_LIMIT))
        require(uploaded.get("digest") == expected and uploaded.get("size") == path.stat().st_size, "GitHub's uploaded asset fingerprint differs.")
    checked = api(f"/repos/{PROJECT}/releases/{release['id']}")
    actual = {asset["name"]: (asset.get("size"), asset.get("digest")) for asset in checked.get("assets", [])}
    require(actual == {path.name: (path.stat().st_size, "sha256:" + sha256(path)) for path in paths}, "GitHub release inventory differs from the qualified files.")
    if checked.get("draft"):
        api(f"/repos/{PROJECT}/releases/{release['id']}", method="PATCH", token=True,
            body={"draft": False, "prerelease": False, "make_latest": "false"})
    final = api(f"/repos/{PROJECT}/releases/{release['id']}")
    require(final.get("draft") is False and final.get("prerelease") is False and final.get("tag_name") == tag,
            "Compatibility release did not become public under the expected tag.")
    final_assets = {asset["name"]: (asset.get("size"), asset.get("digest")) for asset in final.get("assets", [])}
    require(final_assets == {path.name: (path.stat().st_size, "sha256:" + sha256(path)) for path in paths},
            "The final public release inventory differs from the qualified files.")
    require(tag_commit(PROJECT, tag) == commit, "The final compatibility tag differs from the qualified source commit.")
    latest = api(f"/repos/{PROJECT}/releases/latest")
    # Another normal release may become latest concurrently; only this compatibility
    # release is forbidden from replacing the user's normal latest release.
    require(latest.get("id") != release["id"], "The compatibility release unexpectedly became latest.")
    print(final["html_url"])


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    sub = parser.add_subparsers(dest="command", required=True)
    discovery = sub.add_parser("discover")
    discovery.add_argument("--version", default="")
    discovery.add_argument("--output", type=Path, required=True)
    discovery.add_argument("--force", action="store_true", help="Requalify even when this exact build is already published.")
    qualification = sub.add_parser("qualify")
    qualification.add_argument("--candidate", type=Path, required=True)
    qualification.add_argument("--work", type=Path, required=True)
    qualification.add_argument("--output", type=Path, required=True)
    publication = sub.add_parser("publish")
    publication.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    root = args.root.resolve()
    if args.command == "discover":
        discover(root, args.version, args.output.resolve(), args.force)
    elif args.command == "qualify":
        qualify(root, args.candidate.resolve(), args.work.resolve(), args.output.resolve())
    else:
        publish(root, args.output.resolve())


if __name__ == "__main__":
    try:
        main()
    except (QualificationError, subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError, ValueError, KeyError) as error:
        print(f"Compatibility qualification stopped: {error}", file=sys.stderr)
        sys.exit(1)
