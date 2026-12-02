"""A minimal AXI4 slave memory for cocotb: the write channels (INCR bursts of whole-bus beats with byte strobes: 8 bytes
on the 64-bit master, the frame state; 64 on reference fetch's, the picture flush; writer() makes the second channel) into
a dict of bytes keyed by address, the read channels (run_read: INCR bursts of whole-bus beats out of the same dict:
8 bytes on the 64-bit master, 64 on reference fetch's; reader() makes the second channel), and a read side for the testbench. Independent handshakes with random ready / valid gaps so
the masters' back-pressure handling is exercised; one write burst at a time, reads up to TS_AXI_OUT ahead with
TS_AXI_LAT cycles of latency (defaults 1 and 0). ReadRate (TS_AXI_RATE) models the memory controller behind one or
two 64-byte read channels as a shared rate of beats a clock (K60-162)."""
import collections
import os
import random
import cocotb
from cocotb.triggers import ReadOnly, RisingEdge, Timer


class ReadRate:
    """The memory controller behind the 64-byte read channel(s), as a rate (K60-162): the bursts of every channel given
    to it are served in the order their addresses were accepted (the controller answers one AXI ID in order), at no more
    than `rate` beats a clock for all channels together (a token bucket that holds two beats at most); a served beat
    goes to its channel, which hands it to the decoder as before, one beat a clock at most. The controller starts on a
    burst TS_AXI_LAT - 3 clocks after its address (the channel still delivers no sooner than TS_AXI_LAT after it), so
    with one channel and a rate of 1 or more the controller is always ahead of the delivery and the channel behaves
    clock for clock as without this model (rate_waits stays 0: the proof, printed by the benches). Measured rates of
    two channels on the memory twin (docs/reference-prefetch.md section 10.2): 1.38 beats a decoder clock at 80 MHz,
    1.23 at 90; 2.0 = both channels at their own limit, no controller limit."""
    def __init__(self, clk, rate, lat):
        self.clk = clk
        self.rate = float(rate)
        self.lead = max(0, lat - 3)
        self.order = collections.deque()    # [channel, beats left, first cycle it may be served]
        self.tokens = 0.0
        self.cycle = 0
        self.served = 0

    def accept(self, chan, length):
        self.order.append([chan, length, self.cycle + self.lead])

    async def run(self):
        while True:
            await RisingEdge(self.clk)
            self.cycle += 1
            self.tokens = min(2.0, self.tokens + self.rate)
            while self.tokens >= 1.0 and self.order and self.cycle >= self.order[0][2]:
                e = self.order[0]
                e[0].issued += 1
                e[1] -= 1
                self.tokens -= 1.0
                self.served += 1
                if e[1] == 0:
                    self.order.popleft()

    @staticmethod
    def share(readers):
        """With TS_AXI_RATE=<beats a clock> set: one controller for these read channels (start before their
        run_read()); returns it, or None without the variable (the channels then run as they always did)."""
        if not os.environ.get("TS_AXI_RATE"):
            return None
        ctl = ReadRate(readers[0].clk, float(os.environ["TS_AXI_RATE"]), int(os.environ.get("TS_AXI_LAT", "0")))
        for r in readers:
            r.ctl = ctl
        cocotb.start_soon(ctl.run())
        return ctl


class AxiMem:
    import os as _os
    fill = int(_os.environ.get("TS_MEM_FILL", "0"), 0) & 0xFF   # unwritten bytes read as this (TS_MEM_FILL=0x5a: poison, 2026-10-31)
    def __init__(self, dut, clk, prefix="m_axi_", seed=1, stall=0.3):
        self.dut = dut
        self.clk = clk
        self.p = prefix
        self.mem = {}                       # byte address -> value
        self.bursts = 0
        self.beats = 0
        self.errors = []
        self.rng = random.Random(seed)
        self.stall = stall
        self.ctl = None                     # ReadRate: the controller's rate shared with the other 64-byte read channel
        self.issued = 0                     # read beats the controller has served this channel (ReadRate)
        self.read_beats = 0
        self.read_bursts = 0
        self.rate_waits = 0                 # clocks a beat waited for the controller's rate (ReadRate)
        # a master may have only the write or only the read channels (ref_fetch: read only)
        for name in ("awready", "wready", "bvalid", "bresp", "arready", "rvalid", "rdata", "rresp", "rlast"):
            try:
                self.sig(name).value = 0
            except AttributeError:
                pass

    def reader(self, prefix, seed=2):
        """A second read channel on the same memory (reference fetch's 64-byte one beside the 64-bit master): its own
        handshakes and stalls, the same bytes, errors and slow() rule. Start its run_read()."""
        r = AxiMem(self.dut, self.clk, prefix=prefix, seed=seed, stall=self.stall)
        r.mem = self.mem
        r.errors = self.errors
        r.slow = lambda a: (self.slow(a) if getattr(self, "slow", None) else 0)
        return r

    def writer(self, prefix, seed=3):
        """A second write channel on the same memory (the picture flush's 64-byte one beside the 64-bit master's):
        its own handshakes and stalls, the same bytes and errors. Start its run()."""
        w = AxiMem(self.dut, self.clk, prefix=prefix, seed=seed, stall=self.stall)
        w.mem = self.mem
        w.errors = self.errors
        return w

    def sig(self, name):
        return getattr(self.dut, self.p + name)

    async def run(self):
        s = self.sig
        nb = len(s("wdata")) // 8            # bytes a beat = the write data bus
        wsize = nb.bit_length() - 1
        while True:
            # address
            while self.rng.random() < self.stall:
                await RisingEdge(self.clk)
            s("awready").value = 1
            while True:
                await ReadOnly()
                if int(s("awvalid").value) == 1:
                    addr = int(s("awaddr").value)
                    length = int(s("awlen").value) + 1
                    size = int(s("awsize").value)
                    burst = int(s("awburst").value)
                    break
                await RisingEdge(self.clk)
            await RisingEdge(self.clk)
            await Timer(1, "ns")
            s("awready").value = 0
            if size != wsize or burst != 1:
                self.errors.append(f"burst at 0x{addr:x}: size {size} burst {burst}")
            if addr & (nb - 1):
                self.errors.append(f"write burst at 0x{addr:x}: not aligned to its {nb}-byte beats")
            if (addr & 0xFFF) + nb * length > 0x1000:
                self.errors.append(f"burst at 0x{addr:x} of {length} beats crosses 4 KB")
            # data
            a = addr & ~(nb - 1)
            for i in range(length):
                while self.rng.random() < self.stall:
                    await RisingEdge(self.clk)
                s("wready").value = 1
                while True:
                    await ReadOnly()
                    if int(s("wvalid").value) == 1:
                        data = int(s("wdata").value)
                        strb = int(s("wstrb").value)
                        last = int(s("wlast").value)
                        break
                    await RisingEdge(self.clk)
                await RisingEdge(self.clk)
                await Timer(1, "ns")
                s("wready").value = 0
                if last != (1 if i == length - 1 else 0):
                    self.errors.append(f"burst at 0x{addr:x}: wlast on beat {i} of {length}")
                for b in range(nb):
                    if strb >> b & 1:
                        self.mem[a + b] = (data >> (8 * b)) & 0xFF
                a += nb
                self.beats += 1
            # response
            while self.rng.random() < self.stall:
                await RisingEdge(self.clk)
            s("bvalid").value = 1
            s("bresp").value = 0
            while True:
                await ReadOnly()
                if int(s("bready").value) == 1:
                    break
                await RisingEdge(self.clk)
            await RisingEdge(self.clk)
            await Timer(1, "ns")
            s("bvalid").value = 0
            self.bursts += 1

    async def run_read(self):
        """Serve the read channels: INCR bursts of whole-bus beats from self.mem (unwritten bytes read fill). Up to
        TS_AXI_OUT bursts are accepted ahead (default 1: one at a time, as before 2026-11-03) and each is answered
        TS_AXI_LAT cycles (default 0) after its address was accepted, in order (one ID). TS_AXI_ARGAP=n (default 0):
        on a 64-byte port (reference fetch's) an address is accepted no sooner than n cycles after the one before, as
        the U200's smartconnect does with n = 4 (measured on the memory twin, 2026-11-27, K60-110). TS_AXI_LAT=48 TS_AXI_OUT=16
        is the U200's XDMA / DDR4 path as measured on 2026-11-02 (docs/reference-prefetch.md): the configuration that
        shows what the pipelined ref_fetch buys; the default keeps the quick answers the suites always had."""
        lat = int(os.environ.get("TS_AXI_LAT", "0"))
        out = max(1, int(os.environ.get("TS_AXI_OUT", "1")))
        s = self.sig
        nb = len(s("rdata")) // 8            # bytes a beat = the read data bus (8: the 64-bit master; 64: reference fetch's)
        argap = int(os.environ.get("TS_AXI_ARGAP", "0")) if nb == 64 else 0
        last_ar = -argap
        self.rsize = nb.bit_length() - 1
        q = collections.deque()
        self.cycle = 0
        self.in_flight = 0

        async def ticks():
            while True:
                await RisingEdge(self.clk)
                self.cycle += 1

        async def ar_side():
            nonlocal last_ar
            while True:
                while len(q) + self.in_flight >= out or self.cycle < last_ar + argap - 1 or self.rng.random() < self.stall:
                    await RisingEdge(self.clk)
                s("arready").value = 1
                while True:
                    await ReadOnly()
                    if int(s("arvalid").value) == 1:
                        addr = int(s("araddr").value)
                        length = int(s("arlen").value) + 1
                        size = int(s("arsize").value)
                        burst = int(s("arburst").value)
                        break
                    await RisingEdge(self.clk)
                await RisingEdge(self.clk)
                await Timer(1, "ns")
                s("arready").value = 0
                if size != self.rsize or burst != 1:
                    self.errors.append(f"read burst at 0x{addr:x}: size {size} burst {burst}")
                if addr & (nb - 1):
                    self.errors.append(f"read burst at 0x{addr:x}: unaligned")
                if (addr & 0xFFF) + nb * length > 0x1000:
                    self.errors.append(f"read burst at 0x{addr:x} of {length} beats crosses 4 KB")
                q.append((addr & ~(nb - 1), length, self.cycle))
                last_ar = self.cycle
                if self.ctl:
                    self.ctl.accept(self, length)

        cocotb.start_soon(ticks())
        cocotb.start_soon(ar_side())
        while True:
            while not q:
                await RisingEdge(self.clk)
            a, length, t0 = q.popleft()
            self.in_flight = 1
            slow = getattr(self, "slow", None)               # slow(address) -> extra cycles for that burst (a test's choice)
            while self.cycle < t0 + lat + (slow(a) if slow else 0):
                await RisingEdge(self.clk)
            for i in range(length):
                while self.ctl and self.issued <= self.read_beats:   # the controller has not served this beat yet
                    self.rate_waits += 1
                    await RisingEdge(self.clk)
                while self.rng.random() < self.stall:
                    await RisingEdge(self.clk)
                data = 0
                for b in range(nb):
                    data |= self._get(a + b) << (8 * b)
                s("rvalid").value = 1
                s("rdata").value = data
                s("rresp").value = 0
                s("rlast").value = 1 if i == length - 1 else 0
                while True:
                    await ReadOnly()
                    if int(s("rready").value) == 1:
                        break
                    await RisingEdge(self.clk)
                await RisingEdge(self.clk)
                await Timer(1, "ns")
                s("rvalid").value = 0
                s("rlast").value = 0
                a += nb
                self.read_beats += 1
            self.in_flight = 0
            self.read_bursts += 1

    def _get(self, a):
        """A byte for the read channel; with TS_MEM_FILL set, a read of a byte nobody wrote is logged (the first 24,
        then counted): the decoder reading memory the stream never produced (2026-10-31, test5466 after test5366)."""
        if a in self.mem:
            return self.mem[a]
        if self.fill:
            self.unwritten = getattr(self, "unwritten", 0) + 1
            if self.unwritten <= 24:
                print(f"[axi] UNWRITTEN read at 0x{a:010x} (#{self.unwritten})", flush=True)
            elif self.unwritten == 25:
                print("[axi] UNWRITTEN reads: more (counting only)", flush=True)
        return self.fill

    def read(self, addr, n):
        return bytes(self.mem.get(addr + i, self.fill) for i in range(n))

    def load(self, addr, data):
        """Place bytes in memory (the testbench's reference pictures)."""
        for i, v in enumerate(data):
            self.mem[addr + i] = v

    def written(self):
        return len(self.mem)
