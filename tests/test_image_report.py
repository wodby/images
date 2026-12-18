import argparse
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import image_update_report as report
import image_report_email as email


class ReportTests(unittest.TestCase):
    def test_report_and_email_pipeline(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            readme = root / "README.md"
            readme.write_text('''### Images based on official images (or forks)
| Image | Upstream | Versions |
| [wodby/python] | [python] | `3.13`, `3.10` |
''')
            args = argparse.Namespace(readme=str(readme), events_dir=str(root), eol_warning_days=90)
            with patch.object(report, "analyze_versions", return_value=([], [], [])):
                data = report.generate_report(args)
            self.assertNotIn("grype_exceptions", data)
            self.assertEqual(data["totals"]["updated_repos"], 0)
            self.assertEqual(data["totals"]["update_events"], 0)
            markdown = report.render_markdown(data)
            self.assertNotIn("Grype", markdown)
            self.assertIn("No reportable", markdown)
            (root / "image-update-report.json").write_text(json.dumps(data))
            data = email.load_report(root)
            counts = email.event_counts(data, "success", "success")
            self.assertFalse(email.has_email_worthy_events(counts))
            context = dict(run_url="https://example.com/run", event="schedule", sha="abc", workflow_result="success", artifact_result="success")
            for output in (email.build_body(data, counts, **context), email.build_html_body(data, counts, **context)):
                self.assertNotIn("Grype", output)
            for key in ("update_events", "workflow_failures", "artifact_failures"):
                self.assertTrue(email.has_email_worthy_events({**counts, key: 1}))

    def test_reports_from_before_the_change_still_render(self):
        data = {"generated_at": "today", "totals": dict(update_events=0, updated_repos=0, eol_notifications=0, major_version_notifications=0, warnings=0, grype_exceptions=2),
                "update_events": [], "major_version_notifications": [], "eol_notifications": [], "warnings": [],
                "grype_exceptions": [{"message": "old rule"}]}
        self.assertNotIn("old rule", report.render_markdown(data))
        self.assertNotIn("grype_exceptions", email.event_counts(data, "success", "success"))


if __name__ == "__main__":
    unittest.main()
