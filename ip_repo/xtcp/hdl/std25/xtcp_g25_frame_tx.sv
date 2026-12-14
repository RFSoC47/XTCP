// Unified XTCP 25G two-slot complete-frame queue (128-bit builder -> 128-bit CDC bridge).
// Parameterized by FRAME_BITS (11 for 1500 MTU = 2 RAMB36, 14 for 9000 MTU = 8 RAMB36).
module xtcp_g25_frame_tx #(
    parameter integer SLOT_BITS = 1,
    parameter integer FRAME_BITS = 11,
    parameter integer ENABLE_DIAGNOSTICS = 0
)(
    input wire clk, rst, flush,
    input wire [15:0] write_en,
    input wire [FRAME_BITS-1:0] write_addr,
    input wire [127:0] write_data,
    input wire start,
    input wire [FRAME_BITS-1:0] length,
    input wire [1:0] frame_kind,
    output reg [31:0] cancelled_count,
    output wire busy,
    output reg done,
    output wire [127:0] m_data,
    output reg [15:0] m_keep,
    output reg m_valid, m_last,
    input wire m_ready
);
    localparam integer ROW_BITS = FRAME_BITS - 4;
    localparam integer SLOTS = 1 << SLOT_BITS;

    reg [SLOT_BITS:0] producer, consumer;
    reg [FRAME_BITS-1:0] lengths[0:SLOTS-1];
    reg [1:0] kinds[0:SLOTS-1];
    reg [SLOTS-1:0] cancelled;
    reg [ROW_BITS-1:0] next_word;

    wire finish = m_valid && m_ready && m_last;
    wire [SLOT_BITS:0] occupancy = producer - consumer;
    assign busy = (occupancy == SLOTS);

    wire [SLOT_BITS:0] read_owner = consumer + (finish ? 1'b1 : 1'b0);
    wire selected_cancelled = cancelled[read_owner[SLOT_BITS-1:0]] ||
        (flush && (kinds[read_owner[SLOT_BITS-1:0]] == 2'd0));
    wire can_read = (!m_valid || m_ready) && (finish ? (occupancy > 1) : (occupancy != 0)) &&
        ((!finish && (next_word != 0)) || !selected_cancelled);
    wire skip_head = (occupancy != 0) && !m_valid && (next_word == 0) && selected_cancelled;
    wire accept_publication = start && !busy && !(flush && (frame_kind == 2'd0));
    wire [ROW_BITS-1:0] selected_word = finish ? {ROW_BITS{1'b0}} : next_word;
    wire [FRAME_BITS:0] next_byte = {1'b0, selected_word, 4'b0} + 17'd16;
    wire [FRAME_BITS-1:0] selected_length = lengths[read_owner[SLOT_BITS-1:0]];
    wire [SLOT_BITS+ROW_BITS-1:0] rd_index = {read_owner[SLOT_BITS-1:0], selected_word};
    wire [SLOT_BITS+ROW_BITS-1:0] wr_index = {producer[SLOT_BITS-1:0], write_addr[FRAME_BITS-1:4]};

    wire [143:0] packed_write, packed_read;
    wire [127:0] qword;
    generate
        for (genvar b = 0; b < 16; b = b + 1) begin : byte_lanes
            assign packed_write[b*9 +: 9] = {1'b0, write_data[b*8 +: 8]};
            assign qword[b*8 +: 8] = packed_read[b*9 +: 8];
        end
    endgenerate

    xpm_memory_sdpram #(
        .ADDR_WIDTH_A(SLOT_BITS + ROW_BITS), .ADDR_WIDTH_B(SLOT_BITS + ROW_BITS),
        .AUTO_SLEEP_TIME(0), .BYTE_WRITE_WIDTH_A(9), .CLOCKING_MODE("common_clock"),
        .ECC_MODE("no_ecc"), .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
        .MEMORY_OPTIMIZATION("true"), .MEMORY_PRIMITIVE("block"),
        .MEMORY_SIZE(SLOTS * (1 << ROW_BITS) * 144),
        .MESSAGE_CONTROL(0), .READ_DATA_WIDTH_B(144), .READ_LATENCY_B(1),
        .READ_RESET_VALUE_B("0"), .RST_MODE_B("SYNC"), .SIM_ASSERT_CHK(1),
        .USE_EMBEDDED_CONSTRAINT(0), .USE_MEM_INIT(0), .WAKEUP_TIME("disable_sleep"),
        .WRITE_DATA_WIDTH_A(144), .WRITE_MODE_B("read_first")
    ) storage (
        .clka(clk), .clkb(clk),
        .ena(!busy && !(flush && (frame_kind == 2'd0))), .enb(can_read),
        .wea(write_en), .addra(wr_index), .addrb(rd_index),
        .dina(packed_write), .doutb(packed_read),
        .regceb(1'b1), .rstb(1'b0), .sleep(1'b0),
        .injectdbiterra(1'b0), .injectsbiterra(1'b0), .dbiterrb(), .sbiterrb()
    );
    assign m_data = qword;

    always @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            producer <= {(SLOT_BITS+1){1'b0}};
            consumer <= {(SLOT_BITS+1){1'b0}};
            next_word <= {ROW_BITS{1'b0}};
            m_valid <= 1'b0;
            m_keep <= 16'd0;
            m_last <= 1'b0;
            cancelled <= {SLOTS{1'b0}};
            cancelled_count <= 32'd0;
            for (integer i = 0; i < SLOTS; i = i + 1) kinds[i] <= 2'd0;
        end else begin
            if (flush) begin
                for (integer i = 0; i < SLOTS; i = i + 1)
                    if (kinds[i] == 2'd0) cancelled[i] <= 1'b1;
            end
            if (accept_publication) begin
                lengths[producer[SLOT_BITS-1:0]] <= length;
                producer <= producer + 1'b1;
                kinds[producer[SLOT_BITS-1:0]] <= frame_kind;
                cancelled[producer[SLOT_BITS-1:0]] <= 1'b0;
            end
            if (skip_head) begin
                consumer <= consumer + 1'b1;
                cancelled_count <= cancelled_count + 1'b1;
            end
            if (finish) begin
                consumer <= consumer + 1'b1;
                next_word <= {ROW_BITS{1'b0}};
                m_valid <= 1'b0;
                m_last <= 1'b0;
                done <= 1'b1;
            end
            if (can_read) begin
                next_word <= selected_word + 1'b1;
                m_valid <= 1'b1;
                m_last <= (next_byte >= {1'b0, selected_length});
                m_keep <= (next_byte <= {1'b0, selected_length}) ? 16'hffff :
                    (16'hffff >> (5'd16 - {1'b0, selected_length[3:0]}));
            end
        end
    end
endmodule
