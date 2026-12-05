// URAM288 for the chip measurement only (bin/chip_synth.sh): the behaviour of the Xilinx UltraRAM as rtl/
// frame_mem_uram.sv and rtl/mf_band.sv use it (no cascade, no ECC, no sleep), written as an ordinary array so that
// yosys infers one memory of 4096 x 72 with two read/write ports and nine byte enables a port, which chip_mems then
// takes out as a macro. Per port: EN with RDB_WR = 1 writes the enabled bytes, EN with RDB_WR = 0 reads (no-change:
// the array output holds through a write); OREG = "TRUE" adds the output register loaded when OREG_CE is high.
// Not a model of the primitive's timing or reset; the cascade / ECC / injection ports exist only so that the
// instantiations elaborate, and their outputs are zero.
module URAM288 #(
    parameter string CASCADE_ORDER_A = "NONE", parameter string CASCADE_ORDER_B = "NONE",
    parameter string OREG_A = "FALSE", parameter string OREG_B = "FALSE",
    parameter string REG_CAS_A = "FALSE", parameter string REG_CAS_B = "FALSE",
    parameter string BWE_MODE_A = "PARITY_INDEPENDENT", parameter string BWE_MODE_B = "PARITY_INDEPENDENT",
    parameter string EN_AUTO_SLEEP_MODE = "FALSE",
    parameter string IREG_PRE_A = "FALSE", parameter string IREG_PRE_B = "FALSE",
    parameter string RST_MODE_A = "SYNC", parameter string RST_MODE_B = "SYNC",
    parameter string USE_EXT_CE_A = "FALSE", parameter string USE_EXT_CE_B = "FALSE"
) (
    input  logic        CLK, SLEEP, RST_A, RST_B,
    input  logic        EN_A, RDB_WR_A, EN_B, RDB_WR_B,
    input  logic [22:0] ADDR_A, ADDR_B,
    input  logic [8:0]  BWE_A, BWE_B,
    input  logic [71:0] DIN_A, DIN_B,
    output logic [71:0] DOUT_A, DOUT_B,
    input  logic        OREG_CE_A, OREG_CE_B, OREG_ECC_CE_A, OREG_ECC_CE_B,
    input  logic        INJECT_SBITERR_A, INJECT_DBITERR_A, INJECT_SBITERR_B, INJECT_DBITERR_B,
    input  logic [22:0] CAS_IN_ADDR_A, CAS_IN_ADDR_B,
    input  logic [8:0]  CAS_IN_BWE_A, CAS_IN_BWE_B,
    input  logic        CAS_IN_DBITERR_A, CAS_IN_DBITERR_B,
    input  logic [71:0] CAS_IN_DIN_A, CAS_IN_DIN_B, CAS_IN_DOUT_A, CAS_IN_DOUT_B,
    input  logic        CAS_IN_EN_A, CAS_IN_EN_B, CAS_IN_RDACCESS_A, CAS_IN_RDACCESS_B,
    input  logic        CAS_IN_RDB_WR_A, CAS_IN_RDB_WR_B, CAS_IN_SBITERR_A, CAS_IN_SBITERR_B,
    output logic [22:0] CAS_OUT_ADDR_A, CAS_OUT_ADDR_B,
    output logic [8:0]  CAS_OUT_BWE_A, CAS_OUT_BWE_B,
    output logic        CAS_OUT_DBITERR_A, CAS_OUT_DBITERR_B,
    output logic [71:0] CAS_OUT_DIN_A, CAS_OUT_DIN_B, CAS_OUT_DOUT_A, CAS_OUT_DOUT_B,
    output logic        CAS_OUT_EN_A, CAS_OUT_EN_B, CAS_OUT_RDACCESS_A, CAS_OUT_RDACCESS_B,
    output logic        CAS_OUT_RDB_WR_A, CAS_OUT_RDB_WR_B, CAS_OUT_SBITERR_A, CAS_OUT_SBITERR_B,
    output logic        DBITERR_A, DBITERR_B, SBITERR_A, SBITERR_B, RDACCESS_A, RDACCESS_B
);
    logic [71:0] mem [0:4095];
    logic [71:0] qa, qb;
    always_ff @(posedge CLK) begin
        if (EN_A && RDB_WR_A) begin for (int b = 0; b < 9; b++) if (BWE_A[b]) mem[ADDR_A[11:0]][8*b +: 8] <= DIN_A[8*b +: 8]; end
        if (EN_B && RDB_WR_B) begin for (int b = 0; b < 9; b++) if (BWE_B[b]) mem[ADDR_B[11:0]][8*b +: 8] <= DIN_B[8*b +: 8]; end
    end
    always_ff @(posedge CLK) if (EN_A && !RDB_WR_A) qa <= mem[ADDR_A[11:0]];
    always_ff @(posedge CLK) if (EN_B && !RDB_WR_B) qb <= mem[ADDR_B[11:0]];
    if (OREG_A == "TRUE") begin : g_oa
        always_ff @(posedge CLK) if (OREG_CE_A) DOUT_A <= qa;
    end else begin : g_na
        assign DOUT_A = qa;
    end
    if (OREG_B == "TRUE") begin : g_ob
        always_ff @(posedge CLK) if (OREG_CE_B) DOUT_B <= qb;
    end else begin : g_nb
        assign DOUT_B = qb;
    end
    assign {CAS_OUT_ADDR_A, CAS_OUT_ADDR_B, CAS_OUT_BWE_A, CAS_OUT_BWE_B, CAS_OUT_DBITERR_A, CAS_OUT_DBITERR_B} = '0;
    assign {CAS_OUT_DIN_A, CAS_OUT_DIN_B, CAS_OUT_DOUT_A, CAS_OUT_DOUT_B} = '0;
    assign {CAS_OUT_EN_A, CAS_OUT_EN_B, CAS_OUT_RDACCESS_A, CAS_OUT_RDACCESS_B, CAS_OUT_RDB_WR_A, CAS_OUT_RDB_WR_B} = '0;
    assign {CAS_OUT_SBITERR_A, CAS_OUT_SBITERR_B, DBITERR_A, DBITERR_B, SBITERR_A, SBITERR_B, RDACCESS_A, RDACCESS_B} = '0;
endmodule
