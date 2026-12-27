import runpy
import subprocess
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

SCRIPT = Path(__file__).resolve().parents[1] / ".github" / "scripts" / "solution_release.py"
RELEASE = runpy.run_path(str(SCRIPT))["release"]
REVISION = "a" * 40
OTHER = "b" * 40


class SolutionReleaseTests(unittest.TestCase):
    def manifest(self, version="1.2.0", *, head=REVISION, tag=REVISION,
                 tags="v1.0.0\nv1.1.0\nv1.2.0", impact="routine", changed=""):
        commands = {
            ("rev-parse", "--verify", "HEAD^{commit}"): head,
            ("rev-parse", "--verify", f"refs/tags/v{version}^{{commit}}"): tag,
            ("show", f"{REVISION}:azure.yaml"): "metadata:\n  template: azd-pim@1.2.0",
            ("show", "refs/tags/v1.1.0:azure.yaml"): "metadata:\n  template: azd-pim@1.1.0",
            ("tag", "--list", "v*"): tags,
            ("merge-base", "--is-ancestor", "refs/tags/v1.1.0", REVISION): "",
            ("diff", "--no-renames", "--name-only", "-z", "refs/tags/v1.1.0", REVISION): changed,
        }
        with patch.dict(RELEASE.__globals__, git=lambda *args: commands[args]):
            return RELEASE(version, REVISION, impact, "Migration notes")

    def test_excludes_existing_release_tag_and_preserves_impact_detection(self):
        result = self.manifest(changed="azd-permissions.json\0infra/main.bicep\0")
        self.assertEqual(result, {"schemaVersion": 1, "version": "1.2.0", "transitions": [{
            "from": "1.1.0", "breaking": False, "permissionsChanged": True,
            "configurationChanged": True, "notes": "Migration notes",
        }]})

    def test_requires_target_tag_and_checkout_to_match_selected_revision(self):
        with self.assertRaisesRegex(ValueError, "release tag"):
            self.manifest(tag=OTHER)
        with self.assertRaisesRegex(ValueError, "checked-out commit"):
            self.manifest(head=OTHER)

    def test_missing_tag_fails(self):
        git = Mock(side_effect=[REVISION, subprocess.CalledProcessError(128, "git rev-parse")])
        with patch.dict(RELEASE.__globals__, git=git):
            with self.assertRaises(subprocess.CalledProcessError):
                RELEASE("1.2.0", REVISION, "routine", "Migration notes")

    def test_prerelease_uses_only_stable_base_and_supports_manual_review(self):
        result = self.manifest("1.2.0-rc.1", tags="v1.1.0\nv1.2.0-rc.1\nv1.2.0-rc.2",
                               impact="review")
        self.assertEqual(result["version"], "1.2.0-rc.1")
        self.assertEqual(result["transitions"][0]["from"], "1.1.0")
        self.assertTrue(result["transitions"][0]["breaking"])

    def test_rejects_a_release_older_than_another_stable_tag(self):
        with self.assertRaisesRegex(ValueError, "newer"):
            self.manifest(tags="v1.1.0\nv1.2.0\nv1.3.0")

    def test_first_stable_release_has_no_transition(self):
        self.assertEqual(self.manifest(tags="v1.2.0")["transitions"], [])
