"""Performance checks use only the synthetic in-memory bridge fixture."""
import unittest

from Pacing import parse_profile, faults


def segment(role, name):
    return f"""test host::tests::bridge::{role}_native_host_to_native_viewer_{name} ...
independent produced=601 selected=600 superseded=1 first=3 sourceFPS=60.00 ageP95=0.2ms ageMax=5.3ms
native received 1920×1080 target=60 measured=59.99 fps interval p50=16.72ms p95=19.12ms max=31.23ms
cadence received intervals=599 p99=25.10ms double=0 over50=0 over100=0
window received frames=300 lowest=59.82 fps
submission accepted=600 skipped=0 recovered=0 decoded=600
session footprint hostPeak=32.01 viewerPeak=20.40 rustPeak=4.18 combinedP50=54.88 combinedPeak=55.09 MiB samples=101
timing ready 4294965296 {"20000 "*45}
timing shown 1000 {"24000 "*45}
ok
"""


class Checks(unittest.TestCase):
    log = (segment("manual_grant", "h264") + segment("unattended", "hevc") +
           "test result: ok. 2 passed; 0 failed;")

    def test_all_roles_are_measured_and_paired_despite_wrapping_timestamps(self):
        result = parse_profile(self.log, "clock", 600)
        self.assertEqual([r["codec"] for r in result], ["H.264", "H.265"])
        self.assertEqual(result[0]["ready_p95_ms"], 4.0)
        self.assertEqual(result[0]["memory_peak_mib"], 55.09)
        self.assertFalse(any(faults(row) for row in result))

    def test_continuous_run_keeps_the_order_and_count_of_memory_samples(self):
        log = (self.log.replace("produced=601", "produced=18001").replace("=600", "=18000")
               .replace("intervals=599", "intervals=17999")
               .replace("samples=101", "samples=3001\nsession footprint fifths MiB 54.1 55.0 53.2 54.1 51.1")
               .replace("20000 "*45, "20000 "*1383).replace("24000 "*45, "24000 "*1383))
        rows = parse_profile(log, "scroll", 18000)
        self.assertEqual([rows[0][f"memory_segment_{i}_mib"] for i in range(1, 6)],
                         [54.1, 55.0, 53.2, 54.1, 51.1])
        for bad in [log.replace("3001", "3000", 1), log.replace(" 51.1", "", 1),
                    log.replace(" 51.1", " 88.0", 1)]:
            with self.assertRaises(ValueError):
                parse_profile(bad, "scroll", 18000)

    def test_automatic_codec_is_an_additional_case_with_the_same_thresholds(self):
        automatic = segment("manual_grant", "h264").replace(
            "manual_grant_native_host_to_native_viewer_h264", "automatic_mac_codec_negotiates_hevc_at_1080p60")
        automatic += "test result: ok. 1 passed; 0 failed;"
        row, = parse_profile(automatic, "automatic", 600)
        self.assertEqual(row["codec"], "H.265")
        self.assertFalse(faults(row))
        delayed, = parse_profile(automatic.replace("max=31.23ms", "max=50.00ms"), "automatic", 600)
        self.assertIn("long intervals", faults(delayed))
        with self.assertRaises(ValueError):
            parse_profile(self.log, "automatic", 600)
        with self.assertRaises(ValueError):
            parse_profile(automatic, "scroll", 600)

    def test_h264_cannot_be_replaced_by_hevc_or_an_incomplete_trace(self):
        explicit = (segment("manual_grant", "h264") + "video wireBytes=4000000 maxWireBytes=200000\n"
                    "test result: ok. 1 passed; 0 failed;")
        row, = parse_profile(explicit, "h264", 600)
        self.assertEqual(row["codec"], "H.264")
        self.assertEqual(row["max_wire_bytes"], 200000)
        self.assertFalse(faults(row))
        for old, replacement in [("h264", "hevc"), ("200000", "0"), ("4000000", "50000"),
                                 ("wireBytes=", "absent"), ("independent produced", "no timing")]:
            with self.assertRaises(ValueError):
                parse_profile(explicit.replace(old, replacement, 1), "h264", 600)
        with self.assertRaises(ValueError):
            parse_profile(explicit, "scroll", 600)

    def test_missing_measurements_fail_closed(self):
        for bad in ("test result: ok.", "cadence received", "timing ready", "combinedPeak", "independent produced",
                    "manual_grant", "submission accepted", "window received","1920×1080 target=60"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                parse_profile(self.log.replace(bad,"absent",1), "clock", 600)

    def test_smooth_average_does_not_hide_stalls_or_skipped_pictures(self):
        row = parse_profile(self.log, "clock", 600)[0]
        for key,value in dict(received_fps=58.2,worst_5s=54,over50=1,over100=1,skipped=1,
                              recovered=1,submitted=598,decoded=599,p99_ms=35.1,superseded=30).items():
            with self.subTest(key=key):
                self.assertTrue(faults({**row,key:value}))


if __name__ == "__main__":
    unittest.main()
