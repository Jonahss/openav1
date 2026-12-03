"""A digest of a module's ports, clock by clock: PortTrace(dut, names) samples the named signals after every rising
clock edge and hashes them (SHA-256 over the cycle's values in order). Two builds driven by the same stimulus that
print the same `cycles` and `digest` behaved the same on those ports in every clock: the proof that a parameter's
default leaves a module unchanged bit for bit and clock for clock (K60-153: HW8 = 0 against the tree before it).
The stimulus must be the same: set RANDOM_SEED (cocotb seeds Python's `random` from it) as well as the test's seed."""
import hashlib
import cocotb
from cocotb.triggers import RisingEdge, ReadOnly


class PortTrace:
    def __init__(self, dut, names):
        self.sigs = [getattr(dut, n) for n in names]
        self.clk = dut.clk
        self.h = hashlib.sha256()
        self.cycles = 0
        self.task = cocotb.start_soon(self._run())

    async def _run(self):
        while True:
            await RisingEdge(self.clk)
            await ReadOnly()
            self.h.update((",".join(format(int(s.value), "x") for s in self.sigs) + "\n").encode())
            self.cycles += 1

    def line(self):
        return f"port trace: cycles {self.cycles} digest {self.h.hexdigest()[:32]}"
