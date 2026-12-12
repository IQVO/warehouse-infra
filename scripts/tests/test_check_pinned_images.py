import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("cpi", Path(__file__).resolve().parent.parent / "check-pinned-images.py")
cpi = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cpi)

LOCK = """# header
run: 1
images:
  checkout:
    image: 53cd51a-arm64
  customer-ordering:
    frontend: 1426ff6-4de8513-arm64
    image: 1426ff6-arm64
"""


class CheckPinnedImages(unittest.TestCase):
    def test_parse_names_frontends(self):
        self.assertEqual(cpi.parse_lock(LOCK), [("checkout", "53cd51a-arm64"),
                                                ("customer-ordering-frontend", "1426ff6-4de8513-arm64"),
                                                ("customer-ordering", "1426ff6-arm64")])

    def test_missing_tag_is_red(self):  # 2026-12-05: a rule in prose is not a guard
        missing, unverified = cpi.check(cpi.parse_lock(LOCK), head=lambda n, t: 404 if n == "checkout" else 200)
        self.assertEqual(missing, [("checkout", "53cd51a-arm64")])
        self.assertEqual(unverified, [])

    def test_all_present_is_green(self):
        self.assertEqual(cpi.check(cpi.parse_lock(LOCK), head=lambda n, t: 200), ([], []))

    def test_offline_is_a_warning_not_a_failure(self):
        def offline(n, t):
            raise OSError("no route")
        missing, unverified = cpi.check(cpi.parse_lock(LOCK), head=offline)
        self.assertEqual(missing, [])
        self.assertEqual(len(unverified), 3)


if __name__ == "__main__":
    unittest.main()
