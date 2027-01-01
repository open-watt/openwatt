"""Regression cases for the ESP interrupt call graph."""

import io
import sys
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

import check_isr_safety as checker


class InterruptCalls(unittest.TestCase):
    def check(self, assembly, expected, *redecoded):
        sections = """0 .iram0.text 00001000 40080000 0
1 .flash.text 00001000 40100000 0
2 .dram0.bss 00001000 3ffb0000 0"""
        with patch.object(sys, "argv", ["check_isr_safety.py", "app.elf", "--objdump", "objdump"]), \
             patch.object(checker, "run", side_effect=[sections, assembly, *redecoded]), redirect_stdout(io.StringIO()) as log:
            self.assertEqual(checker.main(), expected, log.getvalue())
        return log.getvalue()

    def test_sdk_vectors_are_not_d_roots(self):
        self.check("""40080000 <_D7manager4wakeFZv>:
40080000: 000080 ret
40080100 <_DebugExceptionVector>:
40080100: 000005 call0 40100000 <panic>
40080200 <_DoubleExceptionVector>:
40080200: 000005 call0 40100000 <panic>""", 0)

    def test_callback_loaded_through_table(self):
        self.check("""40080000 <_D3urt6driver4gpio8dispatchFZv>:
40080000: fffc91 l32r a9, 40080004 <literal> (3ffb0000 <callbacks>)
40080003: a09890 addx4 a9, a8, a9
40080006: 0998 l32i.n a9, a9, 0
40080008: 0009e0 callx8 a9""", 0)

    def test_literal_flash_call(self):
        log = self.check("""40080000 <_D7manager4wakeFZv>:
40080000: fffc91 l32r a9, 40080004 <literal> (40100000 <logger>)
40080003: 0009e0 callx8 a9""", 1)
        self.assertIn("-> logger", log)

    def test_first_instruction_tail_jump(self):
        log = self.check("""40080000 <_D8protocol4gpio4edgeFZv>:
40080000: 000006 j 40100000 <ring_from_isr>""", 1)
        self.assertIn("-> ring_from_isr", log)

    def test_leading_jump_over_code(self):
        self.check("""40080000 <_D7manager4wakeFZv>:
40080000: a019 j 40080006 <_D7manager4wakeFZv+0x6>
40080002: 000005 jal 40100000 <logger>
40080006: 8082 ret""", 1)

    def test_literal_hides_function_entry(self):
        listing = """400806cc <_D3urt6driver5rearmFZv>:
400806cc: 000106 j 400806d4 <_D3urt6driver5rearmFZv+0x8>
400806cf: 65e000 lsi f0, a0, 404
400806d2: 364037 bnone a0, a3, 4008070c <next>
400806d5: dd0041 l32r a4, 40080ad8 <literal>
400806d8: 04cd05 call0 400808ac <sdk_boot+0x104>
400806db: 02ad mov.n a10, a2
400806dd: fffc81 l32r a8, 400806d0 <_D3urt6driver5rearmFZv+0x4> (40080700 <next>)
400806e0: 0008e0 callx8 a8
40080700 <next>:
40080700: f01d retw.n
400807a8 <sdk_boot>:
400807a8: 000005 call8 40100000 <logger>"""
        entry = """400806d4 <_D3urt6driver5rearmFZv+0x8>:
400806d4: 004136 entry a1, 32
400806d7: 05dd mov.n a13, a5
400806d9: 04cd mov.n a12, a4
400806db: 02ad mov.n a10, a2
400806dd: fffc81 l32r a8, 400806d0 <_D3urt6driver5rearmFZv+0x4> (40080700 <next>)
400806e0: 0008e0 callx8 a8"""
        self.check(listing, 0, entry)
        self.assertIn("-> logger", self.check(listing, 1, entry.replace("40080700 <next>", "40100000 <logger>")))

    def test_reports_call_path(self):
        log = self.check("""40080000 <_D7manager4wakeFZv>:
40080000: 000005 call8 40080100 <sdk_notify>
40080100 <sdk_notify>:
40080100: 000005 call8 40100000 <logger>""", 1)
        self.assertIn("reached from _D7manager4wakeFZv\n      40080000: 000005 call8 40080100 <sdk_notify>", log)

    def test_sdk_register_helpers(self):
        for opcode, helper in (("jalr", "save"), ("jr", "restore")):
            assembly = f"""40080000 <_D7manager4wakeFZv>:
40080000: 8082 ret
40080100 <sdk_callback>:
40080100: 00080297 auipc t0,0x80
40080104: f0028067 {opcode} -256(t0) # 40100000 <__riscv_{helper}_0>"""
            with self.assertRaisesRegex(SystemExit, "sdk_callback calls flash register helper"):
                self.check(assembly, 1)
            self.check(assembly.replace("40100000", "40080200"), 0)


if __name__ == "__main__":
    unittest.main()
