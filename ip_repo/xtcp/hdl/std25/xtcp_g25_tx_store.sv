// XTCP 25G retained TX stream: 1..16 B/cycle unaligned 128-bit producer, aligned 16 B/cycle row reader.
// Rev 36 (1 MiB Hybrid 128 RAMB36E2 + 16 URAM288 Default, ADDR_BITS = 20):
//   - Defaults ADDR_BITS=20 (1 MiB, parameterized 17..20):
//       * ADDR_BITS == 20: Hybrid 512 KiB lower half (rows 0..32767, 128 RAMB36E2, 0 extra BRAM vs Rev 35!)
//         + 512 KiB upper half (rows 32768..65535, Even/Odd row-interleaved 2x8 = 16 URAM288, 0 bank conflict on unaligned wrap!),
//         both operating at common-clock READ_LATENCY_B=2 (hard DOA_REG / OREG_B, 0 SYNTH-6).
//       * ADDR_BITS <= 19: Pure 4-quadrant localized BRAM (for 256 KiB / 512 KiB controlled XSim ablation).
module xtcp_g25_tx_store #(
    parameter integer ADDR_BITS = 20,
    parameter [31:0] INITIAL_OFFSET = 0,
    parameter integer ENABLE_DIAGNOSTICS = 0
)(
    input wire clk, clear, enabled,
    input wire [127:0] data,
    input wire [4:0] bytes,
    input wire [31:0] acknowledged,
    output reg [31:0] written,
    output wire afull,
    input wire [4*(ADDR_BITS-4)-1:0] read_row_bus,
    output wire [127:0] read_data,
    output reg [31:0] overflow_count
);
    localparam integer CAPACITY = 1 << ADDR_BITS;
    localparam integer ROW_BITS = ADDR_BITS - 4;
    localparam integer ROWS = 1 << ROW_BITS;

    wire [31:0] occupied = written - acknowledged;
    wire accept = enabled && !clear && (bytes != 5'd0) && (bytes <= 5'd16) &&
        (occupied + {27'd0, bytes} <= CAPACITY);
    assign afull = !enabled || clear || (occupied >= (CAPACITY - 256));

    // Any 1..16-byte write starting at written[3:0] touches base_wrow for lanes b >= written[3:0]
    // and wraps to next_wrow = base_wrow + 1 iff b < written[3:0].
    wire [ROW_BITS-1:0] base_wrow = written[ADDR_BITS-1:4];
    wire [ROW_BITS-1:0] next_wrow = base_wrow + 1'b1;

    // 4-quadrant replicated write pipeline: limits each register copy to 4 byte-lanes (<=32 RAMB36E2, max_fanout=16)
    (* keep = "true", max_fanout = 16 *) reg [3:0] accept_q;
    (* keep = "true", max_fanout = 16 *) reg [3:0] woff_q [0:3];
    (* keep = "true", max_fanout = 16 *) reg [4:0] bytes_q [0:3];
    (* keep = "true", max_fanout = 16 *) reg [ROW_BITS-1:0] base_wrow_q [0:3];
    (* keep = "true", max_fanout = 16 *) reg [ROW_BITS-1:0] next_wrow_q [0:3];
    reg [127:0] data_q;

    integer g;
    always @(posedge clk) begin
        for (g = 0; g < 4; g = g + 1) begin
            if (clear) accept_q[g] <= 1'b0;
            else accept_q[g] <= accept;
            woff_q[g] <= written[3:0];
            bytes_q[g] <= bytes;
            base_wrow_q[g] <= base_wrow;
            next_wrow_q[g] <= next_wrow;
        end
        data_q <= data;
    end

    generate
        if (ADDR_BITS <= 19) begin : gen_pure_bram
            for (genvar b = 0; b < 16; b = b + 1) begin : lanes
                localparam integer Q = b / 4;
                wire [3:0] input_lane = b[3:0] - woff_q[Q];
                wire lane_we = accept_q[Q] && ({1'b0, input_lane} < bytes_q[Q]);
                wire [ROW_BITS-1:0] lane_waddr = (b[3:0] < woff_q[Q]) ? next_wrow_q[Q] : base_wrow_q[Q];
                wire [ROW_BITS-1:0] lane_raddr = read_row_bus[Q*ROW_BITS +: ROW_BITS];
                wire [7:0] lane_wdata = data_q[127 - input_lane * 8 -: 8];
                wire [7:0] lane_rdata;

                xpm_memory_sdpram #(
                    .ADDR_WIDTH_A(ROW_BITS), .ADDR_WIDTH_B(ROW_BITS),
                    .AUTO_SLEEP_TIME(0), .BYTE_WRITE_WIDTH_A(8), .CLOCKING_MODE("common_clock"),
                    .ECC_MODE("no_ecc"), .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
                    .MEMORY_OPTIMIZATION("true"), .MEMORY_PRIMITIVE("block"),
                    .MEMORY_SIZE(ROWS * 8),
                    .MESSAGE_CONTROL(0), .READ_DATA_WIDTH_B(8), .READ_LATENCY_B(2),
                    .READ_RESET_VALUE_B("0"), .RST_MODE_B("SYNC"), .SIM_ASSERT_CHK(1),
                    .USE_EMBEDDED_CONSTRAINT(0), .USE_MEM_INIT(0), .WAKEUP_TIME("disable_sleep"),
                    .WRITE_DATA_WIDTH_A(8), .WRITE_MODE_B("read_first")
                ) mem_inst (
                    .clka(clk), .clkb(clk),
                    .ena(lane_we), .enb(1'b1),
                    .wea(1'b1), .addra(lane_waddr), .addrb(lane_raddr),
                    .dina(lane_wdata), .doutb(lane_rdata),
                    .regceb(1'b1), .rstb(1'b0), .sleep(1'b0),
                    .injectdbiterra(1'b0), .injectsbiterra(1'b0), .dbiterrb(), .sbiterrb()
                );
                assign read_data[b*8 +: 8] = lane_rdata;
            end
        end else begin : gen_hybrid_1m_bram_uram
            // ADDR_BITS == 20 (1 MiB = 65,536 rows x 16 B):
            //   - Half 0 (row[15] == 0, 32,768 rows = 512 KiB): 128 RAMB36E2 across 4 physical quadrants.
            //   - Half 1 (row[15] == 1, 32,768 rows = 512 KiB): Even-row URAM bank (16,384 x 144b = 8 URAM288)
            //     + Odd-row URAM bank (16,384 x 144b = 8 URAM288). Since next_wrow = base_wrow + 1 always toggles row[0],
            //     every unaligned 1..16 B write maps at most 1 row to Even URAM and 1 row to Odd URAM (0 port conflicts!).
            localparam integer HALF_ROW_BITS = ROW_BITS - 1; // 15 (32,768 rows per half)
            localparam integer HALF_ROWS     = 1 << HALF_ROW_BITS;
            localparam integer URAM_ROW_BITS = HALF_ROW_BITS - 1; // 14 (16,384 rows per Even/Odd URAM bank)
            localparam integer URAM_ROWS     = 1 << URAM_ROW_BITS;

            wire [127:0] bram_rdata;
            wire [143:0] uram_dina;
            wire [15:0]  uram_we_even;
            wire [15:0]  uram_we_odd;
            wire [143:0] uram_dout_even_raw, uram_dout_odd_raw;
            wire [127:0] uram_rdata_even, uram_rdata_odd;

            for (genvar b = 0; b < 16; b = b + 1) begin : lanes_1m
                localparam integer Q = b / 4;
                wire [3:0] input_lane = b[3:0] - woff_q[Q];
                wire lane_we = accept_q[Q] && ({1'b0, input_lane} < bytes_q[Q]);
                wire [ROW_BITS-1:0] lane_waddr = (b[3:0] < woff_q[Q]) ? next_wrow_q[Q] : base_wrow_q[Q];
                wire [ROW_BITS-1:0] lane_raddr = read_row_bus[Q*ROW_BITS +: ROW_BITS];
                wire [7:0] lane_wdata = data_q[127 - input_lane * 8 -: 8];
                wire [7:0] lane_bram_rdata;

                xpm_memory_sdpram #(
                    .ADDR_WIDTH_A(HALF_ROW_BITS), .ADDR_WIDTH_B(HALF_ROW_BITS),
                    .AUTO_SLEEP_TIME(0), .BYTE_WRITE_WIDTH_A(8), .CLOCKING_MODE("common_clock"),
                    .ECC_MODE("no_ecc"), .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
                    .MEMORY_OPTIMIZATION("true"), .MEMORY_PRIMITIVE("block"),
                    .MEMORY_SIZE(HALF_ROWS * 8),
                    .MESSAGE_CONTROL(0), .READ_DATA_WIDTH_B(8), .READ_LATENCY_B(2),
                    .READ_RESET_VALUE_B("0"), .RST_MODE_B("SYNC"), .SIM_ASSERT_CHK(1),
                    .USE_EMBEDDED_CONSTRAINT(0), .USE_MEM_INIT(0), .WAKEUP_TIME("disable_sleep"),
                    .WRITE_DATA_WIDTH_A(8), .WRITE_MODE_B("read_first")
                ) bram_half0 (
                    .clka(clk), .clkb(clk),
                    .ena(lane_we && !lane_waddr[ROW_BITS-1]), .enb(1'b1),
                    .wea(1'b1), .addra(lane_waddr[HALF_ROW_BITS-1:0]), .addrb(lane_raddr[HALF_ROW_BITS-1:0]),
                    .dina(lane_wdata), .doutb(lane_bram_rdata),
                    .regceb(1'b1), .rstb(1'b0), .sleep(1'b0),
                    .injectdbiterra(1'b0), .injectsbiterra(1'b0), .dbiterrb(), .sbiterrb()
                );

                assign bram_rdata[b*8 +: 8] = lane_bram_rdata;
                assign uram_dina[b*9 +: 9]  = {1'b0, lane_wdata};
                assign uram_we_even[b]      = lane_we && lane_waddr[ROW_BITS-1] && !lane_waddr[0];
                assign uram_we_odd[b]       = lane_we && lane_waddr[ROW_BITS-1] &&  lane_waddr[0];
                assign uram_rdata_even[b*8 +: 8] = uram_dout_even_raw[b*9 +: 8];
                assign uram_rdata_odd [b*8 +: 8] = uram_dout_odd_raw [b*9 +: 8];
            end

            (* keep = "true", max_fanout = 16 *) reg [URAM_ROW_BITS-1:0] uram_waddr_even_q;
            (* keep = "true", max_fanout = 16 *) reg [URAM_ROW_BITS-1:0] uram_waddr_odd_q;
            always @(posedge clk) begin
                uram_waddr_even_q <= base_wrow[0] ? next_wrow[HALF_ROW_BITS-1:1] : base_wrow[HALF_ROW_BITS-1:1];
                uram_waddr_odd_q  <= base_wrow[0] ? base_wrow[HALF_ROW_BITS-1:1] : next_wrow[HALF_ROW_BITS-1:1];
            end
            wire [URAM_ROW_BITS-1:0] uram_waddr_even = uram_waddr_even_q;
            wire [URAM_ROW_BITS-1:0] uram_waddr_odd  = uram_waddr_odd_q;
            wire [URAM_ROW_BITS-1:0] uram_raddr      = read_row_bus[HALF_ROW_BITS-1:1];

            xpm_memory_sdpram #(
                .ADDR_WIDTH_A(URAM_ROW_BITS), .ADDR_WIDTH_B(URAM_ROW_BITS),
                .AUTO_SLEEP_TIME(0), .BYTE_WRITE_WIDTH_A(9), .CLOCKING_MODE("common_clock"),
                .ECC_MODE("no_ecc"), .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
                .MEMORY_OPTIMIZATION("true"), .MEMORY_PRIMITIVE("ultra"),
                .MEMORY_SIZE(URAM_ROWS * 144),
                .MESSAGE_CONTROL(0), .READ_DATA_WIDTH_B(144), .READ_LATENCY_B(2),
                .READ_RESET_VALUE_B("0"), .RST_MODE_B("SYNC"), .SIM_ASSERT_CHK(1),
                .USE_EMBEDDED_CONSTRAINT(0), .USE_MEM_INIT(0), .WAKEUP_TIME("disable_sleep"),
                .WRITE_DATA_WIDTH_A(144), .WRITE_MODE_B("read_first")
            ) uram_half1_even (
                .clka(clk), .clkb(clk),
                .ena(|uram_we_even), .enb(1'b1),
                .wea(uram_we_even), .addra(uram_waddr_even), .addrb(uram_raddr),
                .dina(uram_dina), .doutb(uram_dout_even_raw),
                .regceb(1'b1), .rstb(1'b0), .sleep(1'b0),
                .injectdbiterra(1'b0), .injectsbiterra(1'b0), .dbiterrb(), .sbiterrb()
            );

            xpm_memory_sdpram #(
                .ADDR_WIDTH_A(URAM_ROW_BITS), .ADDR_WIDTH_B(URAM_ROW_BITS),
                .AUTO_SLEEP_TIME(0), .BYTE_WRITE_WIDTH_A(9), .CLOCKING_MODE("common_clock"),
                .ECC_MODE("no_ecc"), .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
                .MEMORY_OPTIMIZATION("true"), .MEMORY_PRIMITIVE("ultra"),
                .MEMORY_SIZE(URAM_ROWS * 144),
                .MESSAGE_CONTROL(0), .READ_DATA_WIDTH_B(144), .READ_LATENCY_B(2),
                .READ_RESET_VALUE_B("0"), .RST_MODE_B("SYNC"), .SIM_ASSERT_CHK(1),
                .USE_EMBEDDED_CONSTRAINT(0), .USE_MEM_INIT(0), .WAKEUP_TIME("disable_sleep"),
                .WRITE_DATA_WIDTH_A(144), .WRITE_MODE_B("read_first")
            ) uram_half1_odd (
                .clka(clk), .clkb(clk),
                .ena(|uram_we_odd), .enb(1'b1),
                .wea(uram_we_odd), .addra(uram_waddr_odd), .addrb(uram_raddr),
                .dina(uram_dina), .doutb(uram_dout_odd_raw),
                .regceb(1'b1), .rstb(1'b0), .sleep(1'b0),
                .injectdbiterra(1'b0), .injectsbiterra(1'b0), .dbiterrb(), .sbiterrb()
            );

            (* keep = "true", max_fanout = 16 *) reg [3:0] rhalf_s1, rhalf_s2;
            (* keep = "true", max_fanout = 16 *) reg [3:0] rodd_s1,  rodd_s2;
            always @(posedge clk) begin
                for (integer rq = 0; rq < 4; rq = rq + 1) begin
                    rhalf_s1[rq] <= read_row_bus[rq*ROW_BITS + (ROW_BITS-1)];
                    rodd_s1[rq]  <= read_row_bus[rq*ROW_BITS];
                    rhalf_s2[rq] <= rhalf_s1[rq];
                    rodd_s2[rq]  <= rodd_s1[rq];
                end
            end

            for (genvar mb = 0; mb < 16; mb = mb + 1) begin : mux_out
                localparam integer MQ = mb / 4;
                assign read_data[mb*8 +: 8] = !rhalf_s2[MQ] ? bram_rdata[mb*8 +: 8] :
                    (rodd_s2[MQ] ? uram_rdata_odd[mb*8 +: 8] : uram_rdata_even[mb*8 +: 8]);
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (clear) begin
            written <= INITIAL_OFFSET;
            overflow_count <= 32'd0;
        end else begin
            if (accept)
                written <= written + {27'd0, bytes};
            if (enabled && (bytes != 5'd0) && !accept)
                overflow_count <= overflow_count + 1'b1;
        end
    end
endmodule
