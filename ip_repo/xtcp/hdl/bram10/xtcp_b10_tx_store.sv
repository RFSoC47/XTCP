// XTCP-10G-BRAM retained TX stream: 8 B/cycle unaligned producer, 8 B/cycle aligned word reader.
// ADDR_BITS=16 (64 KiB = 16 RAMB36E2) or ADDR_BITS=17 (128 KiB = 32 RAMB36E2).
module xtcp_b10_tx_store #(
    parameter integer ADDR_BITS = 16,
    parameter [31:0] INITIAL_OFFSET = 0
)(
    input wire clk, clear, enabled,
    input wire [63:0] data,
    input wire [3:0] bytes,
    input wire [31:0] acknowledged,
    output reg [31:0] written,
    output wire afull,
    input wire [ADDR_BITS-4:0] read_word,
    output wire [63:0] read_data,
    output reg [31:0] overflow_count
);
    localparam integer CAPACITY = 1 << ADDR_BITS;
    localparam integer WORD_BITS = ADDR_BITS - 3;
    localparam integer WORDS = 1 << WORD_BITS;

    wire [31:0] occupied = written - acknowledged;
    wire accept = enabled && !clear && (bytes != 4'd0) && (bytes <= 4'd8) &&
        (occupied + {28'd0, bytes} <= CAPACITY);
    assign afull = !enabled || clear || (occupied >= (CAPACITY - 256));

    wire [WORD_BITS-1:0] cur_waddr = written[ADDR_BITS-1:3];
    wire [WORD_BITS-1:0] next_waddr = cur_waddr + 1'b1;

    generate
        for (genvar b = 0; b < 8; b = b + 1) begin : lanes
            (* ram_style = "block" *) reg [7:0] mem[0:WORDS-1];
            wire [2:0] src_idx = b[2:0] - written[2:0];
            wire lane_we = accept && ({1'b0, src_idx} < bytes);
            wire [WORD_BITS-1:0] lane_waddr = (b[2:0] < written[2:0]) ? next_waddr : cur_waddr;
            reg [7:0] q;
            always @(posedge clk) begin
                if (lane_we)
                    mem[lane_waddr] <= data[63 - src_idx * 8 -: 8];
                q <= mem[read_word];
            end
            assign read_data[b*8 +: 8] = q;
        end
    endgenerate

    always @(posedge clk) begin
        if (clear) begin
            written <= INITIAL_OFFSET;
            overflow_count <= 32'd0;
        end else begin
            if (accept)
                written <= written + {28'd0, bytes};
            if (enabled && (bytes != 4'd0) && !accept)
                overflow_count <= overflow_count + 1'b1;
        end
    end
endmodule
