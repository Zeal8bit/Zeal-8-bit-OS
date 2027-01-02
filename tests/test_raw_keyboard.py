"""RAW keyboard syscall tests for a Zeal OS ROM with a US PS/2 layout."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


BLOCK, COOKED, NONBLOCK = 0, 1, 4

# A standalone Z80 probe so the emulator host needs no cross-assembler.
# At 0x4000 the debugger supplies the mode and capacity at 0x5ff8 and queues
# keyboard events. Wait for the PS/2 interrupts before each read.
PROBE = bytes.fromhex(
    "01 00 00 0b 78 b1 20 fb "       # ld bc,0 / wait: dec bc / ld a,b / or c / jr nz,wait
    "21 07 01 0e 00 ed 5b f8 5f cf "  # ioctl(stdin, KB_CMD_SET_MODE, [0x5ff8])
    "b7 20 fe "                       # or a / jr nz,$ (stop on error)
    "21 00 01 11 00 60 ed 4b fa 5f cf "  # read(stdin, 0x6000, [0x5ffa])
    "32 fd 5f ed 43 fe 5f c3 00 40"  # ld (0x5ffd),a / ld (0x5ffe),bc / jp 0x4000
)


@unittest.skipUnless(os.getenv("ZOS_IMG") and shutil.which("zeal-headless"),
                     "requires ZOS_IMG and zeal-headless")
class RawKeyboard(unittest.TestCase):
    def check_reads(self, *reads):
        commands = ["until 0x4000 100000000"]
        for mode, capacity, events, expected in reads:
            commands.append(f"wb 0x5ff8 {mode} 0 {capacity & 255} {capacity >> 8}")
            commands.append("wb 0x6000 " + "0xaa " * (len(expected) + 1))
            commands.extend(events)
            commands.append("until 0x4000 3000000")
            # Check success, the full BC count and a guard past the last byte.
            data = " ".join(str(b) for b in expected)
            commands.append(f"expect mem 0x5ffd 0 {len(expected)} 0 {data} 0xaa")

        with tempfile.TemporaryDirectory() as tmp:
            shutil.copyfile(os.environ["ZOS_IMG"], Path(tmp) / "os.img")
            (Path(tmp) / "probe.bin").write_bytes(PROBE)
            result = subprocess.run(
                ["zeal-headless", "--isolated", "--strict", "--console",
                 "--rom", "os.img", "--uprog", "probe.bin"],
                cwd=tmp, input="\n".join(commands) + "\n", text=True,
                capture_output=True, timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_release_boundary(self):
        for mode in (NONBLOCK, BLOCK):
            with self.subTest(mode=mode):
                self.check_reads(
                    (mode, 2, ["tap B"], b"b"),
                    (mode, 2, [], b"\xfeb"),
                    (mode, 3, ["press A", "tap SHIFT"], b"a\x93"),
                    (mode, 5, ["tap C"], b"\xfe\x93c\xfec"),
                    (mode, 2, ["release A"], b"\xfea"),
                    (NONBLOCK, 2, [], b""),
                )

    def test_press_only(self):
        self.check_reads(
            (NONBLOCK, 1, ["tap A"], b"a"),
            (NONBLOCK, 1, [], b""),
            (BLOCK, 1, ["tap B"], b"b"),
            (BLOCK, 1, ["tap C"], b"c"),
            (NONBLOCK, 2, [], b"\xfec"),
            (NONBLOCK, 2, ["tap SHIFT"], b"\x93"),
            (NONBLOCK, 1, ["press D"], b"d"),
            (NONBLOCK, 2, [], b""),
        )

    def test_pending_release_across_modes(self):
        self.check_reads(
            (NONBLOCK, 2, ["tap RIGHT"], b"\xa3"),
            (BLOCK, 2, [], b"\xfe\xa3"),
            (BLOCK, 2, ["tap B"], b"b"),
            (COOKED, 8, ["press ENTER"], b"\n"),
            (NONBLOCK, 2, [], b""),
        )

    def test_consecutive_events(self):
        self.check_reads(
            (NONBLOCK, 2, ["press A", "press B"], b"ab"),
            (NONBLOCK, 3, ["release A", "release B", "tap C"], b"\xfea"),
            (NONBLOCK, 3, [], b"\xfebc"),
            (NONBLOCK, 2, [], b"\xfec"),
            (NONBLOCK, 2, [], b""),
        )

    def test_large_buffer(self):
        self.check_reads(
            (NONBLOCK, 256, [], b""),
            (NONBLOCK, 1024, ["tap A"], b"a\xfea"),
        )


if __name__ == "__main__":
    unittest.main()
