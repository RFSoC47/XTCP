// XTCP retained TX stream: 8 B/cycle unaligned producer, aligned 16 B/cycle row reader.
// Release ONLY by cumulative TCP ACK. Input MSB is first; read LSB is first.
// Sharing Even/Odd row write addresses and reading aligned 16-byte rows removes
// 32x 18-bit per-lane adders and the unregistered 128-bit 16:1 BRAM output rotator.
module xtcp_g10_tx_store #(
    parameter integer ADDR_BITS = 18,
    parameter [31:0] INITIAL_OFFSET = 0,
    parameter integer ENABLE_DIAGNOSTICS = 0
)(
    input wire clk, clear, enabled,
    input wire [63:0] data,
    input wire [3:0] bytes,
    input wire [31:0] acknowledged,
    output reg [31:0] written,
    output wire afull,
    input wire [ADDR_BITS-5:0] read_row,
    output wire [127:0] read_data,
    output reg [31:0] overflow_count
);
    localparam integer CAPACITY = 1 << ADDR_BITS;
    localparam integer ROW_BITS = ADDR_BITS - 4;
    localparam integer ROWS = 1 << ROW_BITS;

    wire [31:0] occupied = written - acknowledged;
    wire accept = enabled && !clear && (bytes != 4'd0) && (bytes <= 4'd8) &&
        (occupied + {28'd0, bytes} <= CAPACITY);
    assign afull = !enabled || clear || (occupied >= (CAPACITY - 256));

    // Any 1..8-byte write at written[3:0] spans at most one Even half-row and
    // one Odd half-row: Odd lanes (8..15) never wrap to row+1; Even lanes (0..7)
    // write to row+1 iff written[3]==1.
    wire [ROW_BITS-1:0] odd_waddr = written[ADDR_BITS-1:4];
    wire [ROW_BITS-1:0] even_waddr = written[ADDR_BITS-1:4] + {{(ROW_BITS-1){1'b0}}, written[3]};

    wire [7:0] rotated_in[0:7];
    generate
        for (genvar r = 0; r < 8; r = r + 1) begin : write_rot
            wire [2:0] src_idx = r[2:0] - written[2:0];
            assign rotated_in[r] = data[63 - src_idx * 8 -: 8];
        end
        for (genvar b = 0; b < 16; b = b + 1) begin : lanes
            (* ram_style = "block" *) reg [7:0] mem[0:ROWS-1];
            wire [3:0] input_lane = b[3:0] - written[3:0];
            wire lane_we = accept && (input_lane < bytes);
            wire [ROW_BITS-1:0] lane_waddr = (b < 8) ? even_waddr : odd_waddr;
            reg [7:0] q;
            always @(posedge clk) begin
                if (lane_we)
                    mem[lane_waddr] <= rotated_in[b % 8];
                q <= mem[read_row];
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
