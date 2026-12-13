"""Offline acceptance checks for Android measurement accounting."""

import argparse
import contextlib
import io
import json
import unittest
from unittest import mock

from tool import android_playback_check as probe


HEADER = ("run,elapsed_s,guest_elapsed_s,display,keyguard,foreground,same_process,"
          "state,queue_index,pss_kib,rss_kib,issues\n")
FIRST = "sample,0.15,0,Awake,false,true,true,PLAYING,0,117187,240000,\n"
LAST = "sample,2.7,2.55,Awake,false,true,true,PLAYING,1,117188,240012,\n"


class PlaybackCheck(unittest.TestCase):
    def setUp(self):
        self.args = argparse.Namespace(run="sample", seconds=2, min_changes=1,
                                       max_pss_mb=120, require_lock=False,
                                       require_foreground=True)

    def report(self, rows):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            samples = probe.read_csv(io.StringIO(HEADER + rows), self.args)
            status = probe.report_result(samples, self.args)
        return status, json.loads(out.getvalue())

    def test_decimal_threshold_is_independent_of_playback(self):
        result, summary = self.report(FIRST + LAST)
        self.assertEqual(result, 1)
        self.assertTrue(summary["playback_passed"])
        self.assertFalse(summary["memory_passed"])
        self.assertEqual(summary["pss_over_limit"], 1)
        self.assertEqual(summary["pss_kib"]["median"], 117187.5)
        self.assertEqual(summary["max_sample_gap_s"], 2.55)
        self.assertEqual(self.report(FIRST + LAST.replace("117188", "117187"))[0], 0)
        self.args.max_pss_mb = None
        result, summary = self.report(FIRST + LAST)
        self.assertEqual(result, 0)
        self.assertNotIn("memory_passed", summary)

    def test_rejects_missing_data_and_invalid_clocks(self):
        for rows in ("", LAST, FIRST + FIRST,
                     FIRST + LAST.replace("2.55", "nan"),
                     FIRST + LAST.replace("2.7", "-1"),
                     FIRST + LAST.replace("240012", "0"),
                     FIRST + LAST.replace("true", "missing")):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                self.report(rows)

    def test_session_and_duration_are_checked_again(self):
        self.args.max_pss_mb = None
        for last in (LAST.replace("PLAYING", "PAUSED"),
                     LAST.replace(",true,true,", ",false,true,"),
                     LAST.replace(",true,true,", ",true,false,"),
                     LAST.replace("Awake", "Asleep"),
                     LAST.replace(",1,117188,", ",0,117188,"),
                     LAST.replace("2.55", "1.9"),
                     LAST.replace("2.7", "1.9"),
                     LAST.rstrip() + "stale\n"):
            with self.subTest(last=last):
                status, summary = self.report(FIRST + last)
                self.assertEqual(status, 1)
                self.assertFalse(summary["playback_passed"])

    def test_locked_export_excludes_other_trials_and_never_reads_device(self):
        self.args.require_foreground = False
        self.args.require_lock = True
        source = (FIRST + LAST).replace("Awake,false,true", "Asleep,true,false")
        source = source.replace("117188", "117187")
        with mock.patch.object(probe.subprocess, "run", side_effect=AssertionError):
            status, summary = self.report(FIRST.replace("sample", "ignored") + source)
        self.assertEqual(status, 0)
        self.assertEqual(summary["samples"], 2)
        self.assertEqual(self.report(source.replace("Asleep,true", "Asleep,false"))[0], 1)


if __name__ == "__main__":
    unittest.main()
