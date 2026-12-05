// chip_mems: a yosys pass for the chip measurement (bin/chip_synth.sh). Every memory ($mem_v2, after
// `memory -nomap`) of at least -min_bits bits is taken out of the logic and replaced by an instance of a blackbox
// macro of its own (csram_<n> for a RAM, crom_<n> for a ROM: no write port and an initial content), so that a
// 100-kbit array is counted as a memory (bits, ports) and never as flip-flops. Smaller arrays, and arrays with an
// asynchronous read port (the FPGA's LUT RAM idiom, which no compiled SRAM offers), are left for memory_map
// (flip-flops and muxes, counted as logic). One line per memory goes to the -report file:
//   kind name module memid width depth bits rd_sync rd_async wr ports_detail
// The macro's pins, per read port i: R<i>_CLK R<i>_EN R<i>_A R<i>_Q (an asynchronous read port has R<i>_A and
// R<i>_Q only), per write port j: W<j>_CLK W<j>_EN (one enable a bit) W<j>_A W<j>_D. Output-register resets of a
// read port (ARST / SRST) are dropped and counted in the report (column rd_rst).
#include "kernel/yosys.h"
#include "kernel/mem.h"

USING_YOSYS_NAMESPACE
PRIVATE_NAMESPACE_BEGIN

struct ChipMemsPass : public Pass {
	ChipMemsPass() : Pass("chip_mems", "replace large memories by blackbox macros and report every memory") {}
	void help() override {
		log("\n    chip_mems [-min_bits N] [-async_macros] [-report FILE] [selection]\n");
		log("    chip_mems -mark_small [-min_bits N]   only mark the small ones (attribute chip_small)\n\n");
		log("Memories ($mem_v2) of at least N bits (default 1024) become blackbox macros csram_<n> / crom_<n>.\n");
		log("An array with an asynchronous read port stays logic unless -async_macros.\n");
		log("Every memory, kept or replaced, is written as one line of FILE.\n\n");
	}
	void execute(std::vector<std::string> args, RTLIL::Design *design) override {
		int min_bits = 1024;
		bool async_macros = false, mark_small = false;
		std::string report;
		size_t argidx;
		for (argidx = 1; argidx < args.size(); argidx++) {
			if (args[argidx] == "-min_bits" && argidx + 1 < args.size()) { min_bits = atoi(args[++argidx].c_str()); continue; }
			if (args[argidx] == "-report" && argidx + 1 < args.size()) { report = args[++argidx]; continue; }
			if (args[argidx] == "-async_macros") { async_macros = true; continue; }
			if (args[argidx] == "-mark_small") { mark_small = true; continue; }
			break;
		}
		extra_args(args, argidx, design);
		log_header(design, "Executing CHIP_MEMS pass (min_bits %d).\n", min_bits);
		if (mark_small) {
			// only set the attribute chip_small on every memory under min_bits, for "memory_map a:chip_small": an
			// array of output registers (q[c][i] <= mem[ra]) is itself a memory to yosys, and the large memory's read
			// is then registered by a memory write, which memory_dff does not merge; mapped to flip-flops first,
			// the registers are flip-flops and the read becomes synchronous
			int k = 0;
			for (auto module : design->selected_modules())
				for (auto &mem : Mem::get_selected_memories(module))
					if (mem.width * mem.size < min_bits && mem.cell) { mem.cell->set_bool_attribute(ID(chip_small)); k++; }
			log("chip_mems -mark_small: %d memories under %d bits marked\n", k, min_bits);
			return;
		}
		std::ofstream rf;
		if (!report.empty()) {
			rf.open(report);
			rf << "kind\tname\tmodule\tmemid\twidth\tdepth\tbits\trd_sync\trd_async\twr\trd_rst\tports\n";
		}
		int n = 0;
		for (auto module : design->selected_modules()) {
			if (module->get_blackbox_attribute()) continue;
			for (auto &mem : Mem::get_selected_memories(module)) {
				int bits = mem.width * mem.size;
				int rs = 0, ra = 0, rst = 0;
				std::string detail;
				for (auto &rp : mem.rd_ports) {
					if (rp.clk_enable) rs++; else ra++;
					if (rp.clk_enable && (!rp.arst.is_fully_const() || !rp.srst.is_fully_const() || !rp.arst.is_fully_zero() || !rp.srst.is_fully_zero())) rst++;
					detail += stringf("%sR%dx%d", rp.clk_enable ? "s" : "a", (int)rp.addr.size(), (int)rp.data.size()) + " ";
				}
				for (auto &wp : mem.wr_ports)
					detail += stringf("W%dx%d", (int)wp.addr.size(), (int)wp.data.size()) + " ";
				bool rom = mem.wr_ports.empty();
				// a macro only when every read port is synchronous: an asynchronous read (the FPGA's LUT RAM) is not
				// what a compiled SRAM or ROM does, so such an array stays logic (flip-flops and read muxes, or the
				// ROM's function as gates) at its full cost, and is listed apart ("flops-async" / "rom-logic")
				// (-async_macros: those too, as if the RTL were changed to read them synchronously: the other bound)
				bool take = bits >= min_bits && (ra == 0 || async_macros);
				std::string name = take ? stringf("%s_%d", rom ? "crom" : "csram", n++) : std::string("-");
				std::string kind = take ? (rom ? "ROM" : "SRAM") : rom ? "rom-logic" : (bits >= min_bits ? "flops-async" : "flops");
				if (rf.is_open())
					rf << kind << "\t" << name << "\t" << log_id(module) << "\t" << log_id(mem.memid) << "\t" << mem.width << "\t"
					   << mem.size << "\t" << bits << "\t" << rs << "\t" << ra << "\t" << mem.wr_ports.size() << "\t" << rst << "\t" << detail << "\n";
				log("  %s %s %s: %d x %d = %d bits, %d sync read, %d async read, %d write -> %s\n", log_id(module), log_id(mem.memid),
				    kind.c_str(), mem.width, mem.size, bits, rs, ra, (int)mem.wr_ports.size(), name.c_str());
				if (!take) continue;
				// the macro: a blackbox module of its own
				RTLIL::IdString mname = RTLIL::escape_id(name);
				RTLIL::Module *bb = design->addModule(mname);
				bb->set_bool_attribute(ID::blackbox);
				RTLIL::Cell *c = module->addCell(NEW_ID_SUFFIX(name), mname);
				int pid = 1;
				auto pin = [&](const std::string &pn, const RTLIL::SigSpec &sig, bool out) {
					RTLIL::Wire *w = bb->addWire(RTLIL::escape_id(pn), sig.size());
					w->port_id = pid++;
					if (out) w->port_output = true; else w->port_input = true;
					c->setPort(RTLIL::escape_id(pn), sig);
				};
				for (int i = 0; i < (int)mem.rd_ports.size(); i++) {
					auto &rp = mem.rd_ports[i];
					if (rp.clk_enable) {
						RTLIL::SigSpec ck = rp.clk;
						if (!rp.clk_polarity) ck = module->Not(NEW_ID, ck);
						pin(stringf("R%d_CLK", i), ck, false);
						pin(stringf("R%d_EN", i), rp.en, false);
					}
					pin(stringf("R%d_A", i), rp.addr, false);
					pin(stringf("R%d_Q", i), rp.data, true);
				}
				for (int j = 0; j < (int)mem.wr_ports.size(); j++) {
					auto &wp = mem.wr_ports[j];
					RTLIL::SigSpec ck = wp.clk;
					if (wp.clk_enable && !wp.clk_polarity) ck = module->Not(NEW_ID, ck);
					pin(stringf("W%d_CLK", j), ck, false);
					pin(stringf("W%d_EN", j), wp.en, false);
					pin(stringf("W%d_A", j), wp.addr, false);
					pin(stringf("W%d_D", j), wp.data, false);
				}
				bb->fixup_ports();
				mem.remove();
			}
		}
		log("chip_mems: %d memories replaced by macros\n", n);
	}
} ChipMemsPass;

PRIVATE_NAMESPACE_END
