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
            (root / "rust/xyz-axi/src/skill_guidance.md").write_bytes(
                (ROOT / "rust/xyz-axi/src/skill_guidance.md").read_bytes()
            )
            script = root / "scripts/skill.py"
            generate = subprocess.run([sys.executable, str(script)], capture_output=True)
            self.assertEqual(generate.returncode, 0, generate.stderr)
            check = subprocess.run([sys.executable, str(script), "--check"], capture_output=True)
            self.assertEqual(check.returncode, 0, check.stderr)
            target = root / "skills/xiaoyuzhou/SKILL.md"
            target.write_bytes(target.read_bytes() + b"\ndrift\n")
            stale = subprocess.run([sys.executable, str(script), "--check"], capture_output=True)
            self.assertNotEqual(stale.returncode, 0)


if __name__ == "__main__":
    unittest.main()
