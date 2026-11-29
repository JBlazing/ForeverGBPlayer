"""Checks the MBC3 real-time clock: latching, counting, rollover, halt, register writes,
and saving/loading it (including time passing while the game is closed).

The clock is driven by a fake time source (core.SetClock), so no test waits in real time.
The cartridge is a blank MBC3+TIMER+RAM+BATTERY ROM built in Lua; the test only uses the
bus (core.Write / core.Read), the same path a game's code takes.

    py tools/test_rtc.py
"""
import pathlib
import sys

from lupa import lua51

ROOT = pathlib.Path(__file__).resolve().parent.parent
CORE = ROOT / "ForeverGBPlayer" / "core" / "Core.lua"
failures = []

DAY = 86400


def check(label, cond, detail=""):
    print(f"  {'ok  ' if cond else 'FAIL'} {label}{('  ' + detail) if detail else ''}")
    if not cond:
        failures.append(label)


class Cart:
    """A fresh runtime + core on a blank RTC cart, with a settable clock."""

    def __init__(self, cart_type=0x10, ram_size=0x8000):
        self.lua = lua51.LuaRuntime(unpack_returned_tuples=True)
        self.lua.execute(CORE.read_text(encoding="utf-8"))
        self.now = 1_700_000_000.0
        core, err = self.lua.eval("""function(ct, rs) local c, e = GBCore.New({
            name = "rtc", title = "RTC", size = 32768, numBanks = 2, cartType = ct, ramSize = rs,
            banks = { [0] = string.rep("\\0", 16384), [1] = string.rep("\\0", 16384) } }); return c, e end""")(
            cart_type, ram_size)
        if core is None:
            raise SystemExit(err)
        self.core = core
        core.SetClock(lambda: self.now)
        core.Write(0x0000, 0x0A)  # enable RAM/RTC access

    def adopt(self, t):
        """A GetRTC table from another runtime, copied in (like a SavedVariables round trip)."""
        if t is None:
            return None
        fields = {k: t[k] for k in ("s", "m", "h", "d", "halt", "carry", "time")}
        fields["latched"] = self.lua.table(*(t.latched[i] for i in range(1, 6)))
        return self.lua.table_from(fields)

    def wait(self, seconds):
        self.now += seconds

    def latch(self):
        self.core.Write(0x6000, 0x00)
        self.core.Write(0x6000, 0x01)

    def reg(self, r):
        self.core.Write(0x4000, r)
        return self.core.Read(0xA000)

    def set_reg(self, r, v):
        self.core.Write(0x4000, r)
        self.core.Write(0xA000, v)

    def time(self):
        """(days, hours, minutes, seconds, halt, carry) from the latched registers."""
        s, m, h, dl, dh = (self.reg(r) for r in range(8, 13))
        return (dl + (dh & 1) * 256, h, m, s, bool(dh & 0x40), bool(dh & 0x80))


def basics():
    print("counting and latching")
    c = Cart()
    check("cart reports an RTC and a battery", bool(c.core.hasRTC) and bool(c.core.hasBattery))
    c.latch()
    check("starts at day 0 00:00:00", c.time() == (0, 0, 0, 0, False, False), str(c.time()))
    c.wait(3 * DAY + 4 * 3600 + 5 * 60 + 6)
    check("latched values don't move until the next latch", c.time()[:4] == (0, 0, 0, 0))
    c.latch()
    check("after 3d 4h 5m 6s", c.time()[:4] == (3, 4, 5, 6), str(c.time()))
    c.core.Write(0x6000, 0x01)
    c.wait(10)
    c.core.Write(0x6000, 0x01)
    check("1 -> 1 doesn't re-latch", c.time()[:4] == (3, 4, 5, 6))
    c.wait(0.4)
    c.latch()
    c.wait(0.7)
    c.latch()
    check("part-seconds add up", c.time()[:4] == (3, 4, 5, 17), str(c.time()))

    c.set_reg(0x0B, 255)
    c.set_reg(0x0C, 0x01)  # day 511
    c.set_reg(0x0A, 23)
    c.set_reg(0x09, 59)
    c.set_reg(0x08, 59)
    check("register writes mark the save dirty", bool(c.core.IsSaveDirty()))
    c.wait(1)
    c.latch()
    check("day 511 23:59:59 + 1s -> day 0 with the carry flag", c.time() == (0, 0, 0, 0, False, True), str(c.time()))
    c.wait(600 * DAY)
    c.latch()
    check("carry stays set until the game clears it", c.time()[5] and c.time()[0] == 88, str(c.time()))
    c.set_reg(0x0C, 0x00)
    c.latch()
    check("game can clear the carry", not c.time()[5])

    print("halt")
    c.set_reg(0x0C, 0x40)
    c.wait(5000)
    c.latch()
    before = c.time()
    check("halted clock reads halt flag", before[4], str(before))
    c.wait(DAY)
    c.latch()
    check("halted clock doesn't count", c.time()[:4] == before[:4], f"{before} -> {c.time()}")
    c.set_reg(0x0C, 0x00)
    c.wait(61)
    c.latch()
    d, h, m, s, *_ = before
    t = ((d * 24 + h) * 60 + m) * 60 + s + 61
    expect = (t // DAY, t // 3600 % 24, t // 60 % 60, t % 60)
    check("resumes from where it stopped", c.time()[:4] == expect, f"{before} -> {c.time()}")

    print("out-of-range values and masking")
    c.set_reg(0x0A, 0)
    c.set_reg(0x09, 0)
    c.set_reg(0x08, 0xFF)
    c.latch()
    check("seconds are 6 bits", c.reg(0x08) == 63, f"{c.reg(0x08)}")
    c.wait(1)
    c.latch()
    check("seconds 63 -> 0 without carrying into minutes", (c.reg(0x08), c.reg(0x09)) == (0, 0),
          f"{c.reg(0x08)} {c.reg(0x09)}")
    c.set_reg(0x0A, 31)
    c.wait(3600)
    c.latch()
    check("hours 31 + 1h -> 0 without carrying into days", c.reg(0x0A) == 0, f"{c.reg(0x0A)}")
    c.wait(25 * 3600)
    c.latch()
    check("then counts normally", c.reg(0x0A) == 1, f"{c.reg(0x0A)}")

    print("bus behaviour")
    c.core.Write(0x4000, 0x00)
    c.core.Write(0xA000, 0x42)
    c.set_reg(0x08, 7)
    c.core.Write(0x4000, 0x00)
    check("RAM bank 0 isn't touched by RTC writes", c.core.Read(0xA000) == 0x42)
    check("unmapped RTC register (0x0D) reads 0xFF", c.reg(0x0D) == 0xFF)
    c.core.Write(0x0000, 0x00)
    check("RTC reads 0xFF while RAM/RTC access is disabled", c.reg(0x08) == 0xFF)
    c.core.Write(0x0000, 0x0A)
    c.wait(-100)
    c.latch()
    check("a clock going backwards doesn't break it", 0 <= c.reg(0x08) < 60)


def saves():
    print("saving and loading")
    a = Cart()
    a.set_reg(0x0B, 10)
    a.set_reg(0x0A, 12)
    a.set_reg(0x09, 30)
    a.set_reg(0x08, 0)
    a.wait(45)
    saved = a.core.GetRTC()
    check("GetRTC returns a table", saved is not None and saved.d == 10)
    ram = a.core.GetSaveRAM()

    b = Cart()  # a new session, 2 days and 1 hour later
    b.now = a.now + 2 * DAY + 3600
    b.core.SetClock(lambda: b.now)
    check("LoadSaveRAM accepts the RAM", bool(b.core.LoadSaveRAM(ram)))
    check("LoadRTC accepts it", bool(b.core.LoadRTC(b.adopt(saved))))
    b.latch()
    check("clock caught up on the time the game was closed", b.time()[:4] == (12, 13, 30, 45), str(b.time()))
    check("rejects garbage", not b.core.LoadRTC(b.lua.eval("{ s = 99 }")))
    check("rejects a non-table", not b.core.LoadRTC("nope"))

    halted = Cart()
    halted.set_reg(0x0C, 0x40)
    t = halted.core.GetRTC()
    later = Cart()
    later.now = halted.now + 30 * DAY
    later.core.SetClock(lambda: later.now)
    later.core.LoadRTC(later.adopt(t))
    later.latch()
    check("a halted clock stays put across sessions", later.time()[:4] == (0, 0, 0, 0), str(later.time()))

    print("other carts")
    only = Cart(cart_type=0x0F, ram_size=0)
    check("MBC3+TIMER+BATTERY with no RAM still counts as battery-backed", bool(only.core.hasBattery))
    check("its save RAM is empty and loads back", only.core.GetSaveRAM() == "" and bool(only.core.LoadSaveRAM("")))
    plain = Cart(cart_type=0x13)
    check("MBC3 without TIMER has no RTC", not plain.core.hasRTC and plain.core.GetRTC() is None)
    check("its RTC registers read 0xFF", plain.reg(0x08) == 0xFF)


if __name__ == "__main__":
    basics()
    saves()
    print("rtc:", "PASS" if not failures else f"{len(failures)} failed: {failures}")
    sys.exit(1 if failures else 0)
