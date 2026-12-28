"""Regression cases for the ESP interrupt call graph."""

import io
import sys
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

import check_isr_safety as checker


class InterruptCalls(unittest.TestCase):
    def check(self, assembly, expected):
        sections = """0 .iram0.text 00001000 40080000 0
1 .flash.text 00001000 40100000 0
2 .dram0.bss 00001000 3ffb0000 0"""
        with patch.object(sys, "argv", ["check_isr_safety.py", "app.elf", "--objdump", "objdump"]), \
             patch.object(checker, "run", side_effect=[sections, assembly]), redirect_stdout(io.StringIO()) as log:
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
