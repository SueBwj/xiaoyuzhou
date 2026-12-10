import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class SkillGenerationTests(unittest.TestCase):
    def test_generated_skill_matches_source_and_drift_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for path in ["scripts", "rust/xyz-axi/src", "skills/xiaoyuzhou"]:
                (root / path).mkdir(parents=True)
            (root / "scripts/skill.py").write_bytes((ROOT / "scripts/skill.py").read_bytes())
            (root / "rust/xyz-axi/src/skill_guidance.md").write_text(
                "Synthetic static guidance.\n", encoding="utf-8"
            )
            script = root / "scripts/skill.py"
            generate = subprocess.run([sys.executable, str(script)], capture_output=True)
            self.assertEqual(generate.returncode, 0, generate.stderr)
            target = root / "skills/xiaoyuzhou/SKILL.md"
            self.assertEqual(target.read_text(encoding="utf-8"), "---\nname: xiaoyuzhou\ndescription: Discover the xyz-axi interface for Xiaoyuzhou authentication, inbox updates, recommendations, listening history, stats, playback queue, progress updates, episode details, primary comments, and local or remote transcripts.\n---\n\nSynthetic static guidance.\n")
            check = subprocess.run([sys.executable, str(script), "--check"], capture_output=True)
            self.assertEqual(check.returncode, 0, check.stderr)
            target.write_bytes(target.read_bytes() + b"\ndrift\n")
            stale = subprocess.run([sys.executable, str(script), "--check"], capture_output=True)
            self.assertEqual(stale.returncode, 1)
            self.assertIn(b"Skill is stale", stale.stderr)


if __name__ == "__main__":
    unittest.main()
