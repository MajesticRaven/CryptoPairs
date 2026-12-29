"""Offline regression entry point. The iOS test bundle runs separately in Xcode."""

import json
from pathlib import Path
import plistlib
import subprocess
import sys
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "CryptoPairs.xcodeproj"


class AuditTests(unittest.TestCase):
    def test_swift_suites(self):
        try:
            result = subprocess.run(
                ["bash", "Tests/run.sh"], cwd=ROOT, check=True, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            )
        except subprocess.CalledProcessError as error:
            print(error.stdout, file=sys.stderr, flush=True)
            raise
        print(result.stdout, file=sys.stderr, flush=True)
        lines = result.stdout.splitlines()
        suites = {
            "AuditChecks": "audit regressions",
            "LocalizationChecks": "language persistence",
            "MarketHistoryChecks": "catalog compatibility",
            "PriceStoreChecks": "activation, writes",
            "ProviderChecks": "ticker and OHLC recovery",
            "RegressionChecks": "quote validation",
            "StorageChecks": "cache replacement",
            "WidgetChecks": "widget page bounds",
        }
        for suite, outcome in suites.items():
            with self.subTest(suite=suite):
                self.assertEqual(lines.count(suite), 1)
                self.assertEqual(sum(line.startswith("Passed " + outcome) for line in lines), 1)
        for group in [
            "01 02 05 25", "09 10 30", "27 32", "22", "33", "23", "19 24 26", "18", "17",
            "03", "06 20", "07", "08", "11 12", "13 14", "28 29", "19 21 31",
            "15 16 markets=51 progress=1/2", "15 16 markets=101 progress=1/3",
        ]:
            with self.subTest(group=group):
                self.assertEqual(sum(line.startswith(f"Passed {group} ") for line in lines), 1)

    def test_privacy_and_deep_link_registration(self):
        for target in ["CryptoPairsApp", "CryptoPairsWidget"]:
            manifest = plistlib.loads((ROOT / target / "PrivacyInfo.xcprivacy").read_bytes())
            reasons = {
                reason for item in manifest["NSPrivacyAccessedAPITypes"]
                if item["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryUserDefaults"
                for reason in item["NSPrivacyAccessedAPITypeReasons"]
            }
            self.assertTrue({"1C8F.1", "CA92.1"} <= reasons, target)
        info = plistlib.loads((ROOT / "CryptoPairsApp/Info.plist").read_bytes())
        schemes = [scheme for item in info["CFBundleURLTypes"] for scheme in item["CFBundleURLSchemes"]]
        self.assertIn("cryptopairs", schemes)

    def test_localized_meaning(self):
        strings = json.loads((ROOT / "Shared/Localization/Translations.xcstrings").read_text())["strings"]
        for language, words in [
            ("en", ["attempt", "received", "earliest", "returning", "popular"]),
            ("ru", ["попытка", "получено", "самая ранняя", "возврате", "популярной"]),
        ]:
            def translated(key):
                return strings[key]["localizations"][language]["stringUnit"]["value"].lower()

            keys = ["refresh.lastAttempt", "quote.checked", "widget.earliestCheck",
                    "settings.refreshHelp", "editor.searchPrompt"]
            for key, word in zip(keys, words):
                self.assertIn(word, translated(key))
            self.assertNotEqual(translated("refresh.allPairs"), translated("chart.refresh"))
            self.assertIn("4", translated("quote.oldMarket"))
            self.assertIn("5", translated("quote.skew"))

    def test_shared_scheme_runs_screen_tests(self):
        scheme = ET.parse(PROJECT / "xcshareddata/xcschemes/CryptoPairs.xcscheme")
        test = scheme.find("./TestAction/Testables/TestableReference[@skipped='NO']/BuildableReference")
        self.assertIsNotNone(test)
        target = test.attrib["BlueprintIdentifier"]
        self.assertEqual(test.attrib["BuildableName"], "CryptoPairsTests.xctest")
        build = scheme.findall("./BuildAction/BuildActionEntries/BuildActionEntry[@buildForTesting='YES']/BuildableReference")
        self.assertIn(target, [ref.attrib["BlueprintIdentifier"] for ref in build])
        objects = json.loads(subprocess.check_output([
            "plutil", "-convert", "json", "-o", "-", str(PROJECT / "project.pbxproj"),
        ]))["objects"]
        self.assertEqual(objects[target]["productType"], "com.apple.product-type.bundle.unit-test")
        files = {
            objects[objects[item]["fileRef"]]["path"]
            for phase in objects[target]["buildPhases"] for item in objects[phase]["files"]
        }
        self.assertTrue({"ScreenTests.swift", "PairEditorView.swift", "SettingsView.swift",
                         "PairDetailView.swift", "ContentView.swift", "Localization/Translations.xcstrings"}
                        <= {Path(name).name if name.endswith(".swift") else name for name in files})
