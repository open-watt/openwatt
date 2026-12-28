"""Check the linked RP2-02 FreeRTOS image and report its memory cost."""

from pathlib import Path
import struct
import subprocess
import sys


def check(directory):
    image = (directory / "fw.bin").read_bytes()
    elf = directory / "openwatt"
    listing = subprocess.check_output(
        ["arm-none-eabi-nm", "--defined-only", elf], text=True
    )
    symbols = {}
    for line in listing.splitlines():
        fields = line.split()
        if len(fields) == 3:
            address, kind, name = fields
            symbols[name] = (int(address, 16), kind)

    offset = symbols["__vector_table"][0] - 0x10000000
    assert offset == 256, "expected vectors immediately after boot2"
    vectors = struct.unpack_from("<16I", image, offset)
    assert vectors[0] == symbols["_stack_top"][0]
    assert "vTaskStartScheduler" in symbols
    print("### RP2-02 FreeRTOS (ARM_CM0)")
    for index, name in [(1, "Reset_Handler"), (11, "SVCall_Handler"),
                        (14, "PendSV_Handler"), (15, "SysTick_Handler")]:
        address, kind = symbols[name]
        assert kind == "T" and vectors[index] == address | 1, name
        print(f"- {name} at {vectors[index]:#010x}")

    size = subprocess.check_output(["arm-none-eabi-size", elf], text=True)
    _, data, bss = map(int, size.splitlines()[1].split()[:3])
    print(f"- Raw flash image {len(image)} bytes")
    print(f"- Static RAM {data + bss} bytes (data + BSS)")


if __name__ == "__main__":
    check(Path(sys.argv[1]))
