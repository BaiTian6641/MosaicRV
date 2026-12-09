"""Regression for ICsprout55 cells with extensive conditional leakage tables."""

import tempfile
import unittest
from pathlib import Path

import common_ics55 as common


class LeakageTableTest(unittest.TestCase):
    def test_all_conditional_states_and_rails_before_signal_pins(self):
        with tempfile.TemporaryDirectory() as temp:
            liberty = Path(temp) / "long_header.lib"
            table = [
                "library (demo) {",
                '  leakage_power_unit : "1nW";',
                "  cell (WIDE) {",
                "    area : 3.0;",
            ]
            for index in range(128):
                for rail, value in [
                    ("VDD", index),
                    ("VNW", 2 * index),
                    ("VPW", 3 * index),
                ]:
                    table.append(
                        f'    leakage_power () {{ related_pg_pin : "{rail}"; '
                        f'when : "state{index}"; value : {value}; }}'
                    )
            table.extend(["    pin (Y) { direction : output; }", "  }", "}"])
            liberty.write_text("\n".join(table))
            result = common.parse_liberty_leakage_area(liberty)["WIDE"]
            self.assertEqual(
                (result["vdd_nw"], result["vnw_nw"], result["vpw_nw"]),
                (63.5, 127.0, 190.5),
            )
            self.assertEqual(result["total_nw"], 381.0)


if __name__ == "__main__":
    unittest.main()
