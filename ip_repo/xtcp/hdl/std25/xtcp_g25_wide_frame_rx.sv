// Unified 25G 128-bit ingress frame queue with Even/Odd dual-bank READ_LATENCY_B=2 (DOA_REG=1)
// SDP BRAM and compact 213-bit pre-decoded header descriptors.
// Eliminates the 512x876b raw-header + dead-checksum LUTRAM explosion (7,072 -> ~260 LUTRAM, -96%)
// and shrinks ingress buffering from 128 RAMB36 (512 KiB) to 16 RAMB36 (64 KiB) with 0 SYNTH-6.
module xtcp_g25_wide_frame_rx #(
    parameter integer SLOT_BITS = 6,
    parameter integer DATA_WORD_BITS = 12,
    parameter integer MAX_FRAME_BYTES = 1514,
    parameter [47:0] LOCAL_MAC = 48'h025100030001,
    parameter [31:0] LOCAL_IP = 32'hc0a80a0a,
    parameter [15:0] TCP_PORT = 16'd24,
    parameter [15:0] RBCP_PORT = 16'd4660,
    parameter integer ENABLE_DIAGNOSTICS = 0,
    localparam integer FRAME_BITS = $clog2(MAX_FRAME_BYTES + 1),
    localparam integer MAX_WORDS = (MAX_FRAME_BYTES + 15) / 16,
    localparam integer WORD_COUNT_BITS = $clog2(MAX_WORDS + 1)
)(
    input wire clk, rst, clear_statistics,
    input wire [127:0] s_data,
    input wire [15:0] s_keep,
    input wire s_valid, s_last, s_bad,
    output wire available,
    output wire [FRAME_BITS-1:0] frame_length,
    input wire pop,
    input wire [FRAME_BITS-1:0] read_addr,
    output wire [63:0] read_data,
    output wire [127:0] read_data128,
    output wire [47:0] frame_src_mac,
    output wire [31:0] frame_src_ip,
    output wire [15:0] frame_ip_length,
    output wire [15:0] frame_src_port,
    output wire [31:0] frame_seg_seq,
    output wire [31:0] frame_seg_ack,
    output wire [31:0] frame_hdr46_49,
    output wire frame_is_arp_req,
    output wire frame_is_ipv4_dst,
    output wire frame_ipv4_hdr_ok,
    output wire frame_is_tcp_port,
    output wire frame_is_rbcp_port,
    output wire [15:0] frame_ip_id,
    output wire frame_ip_valid, frame_l4_valid,
    output reg [31:0] frames, bad_frames, dropped, full_drops, format_drops,
    output wire [SLOT_BITS:0] queue_used,
    output reg [SLOT_BITS:0] queue_highwater,
    output reg [DATA_WORD_BITS:0] words_highwater,
    output wire full_start
);
    localparam integer SLOTS = 1 << SLOT_BITS;
    localparam integer DEPTH = 1 << DATA_WORD_BITS;
    localparam integer BANK_ADDR_BITS = DATA_WORD_BITS - 1;
    localparam integer BANK_WORDS = 1 << BANK_ADDR_BITS;
    localparam integer DESC_BITS = 213;

    reg [SLOT_BITS:0] wr_desc, rd_desc, visible;
    reg [DATA_WORD_BITS:0] wr_data, rd_data, frame_base;
    reg [DATA_WORD_BITS-1:0] bases[0:SLOTS-1];
    reg [WORD_COUNT_BITS-1:0] lengths_words[0:SLOTS-1];
    reg [FRAME_BITS-1:0] lengths[0:SLOTS-1];
    reg ip_good[0:SLOTS-1], l4_good[0:SLOTS-1];
    reg active, aborted, full_abort;
    reg [WORD_COUNT_BITS-1:0] index16;

    wire [DATA_WORD_BITS:0] used = wr_data - rd_data;
    assign queue_used = wr_desc - rd_desc;
    wire no_desc = (queue_used == SLOTS);
    wire no_data = (used == DEPTH);
    wire accept = s_valid && !(active ? aborted : no_desc) && !no_data && (index16 < MAX_WORDS);
    assign full_start = s_valid && !(active && aborted) && ((!active && no_desc) || no_data);

    function automatic [4:0] byte_count(input [15:0] mask);
        begin
            byte_count = 5'd0;
            for (integer i = 0; i < 16; i = i + 1)
                if (mask[i]) byte_count = i[4:0] + 5'd1;
        end
    endfunction

    wire keep_ok = (s_keep != 16'd0) && ((s_keep & (s_keep + 16'd1)) == 16'd0);
    wire [WORD_COUNT_BITS+4:0] total_bytes = {1'b0, index16, 4'b0} + {{(WORD_COUNT_BITS){1'b0}}, byte_count(s_keep)};
    wire publish = accept && s_last && !s_bad && keep_ok &&
        (total_bytes >= 14) && (total_bytes <= MAX_FRAME_BYTES);
    wire [SLOT_BITS-1:0] head = rd_desc[SLOT_BITS-1:0];
    wire [SLOT_BITS-1:0] tail = wr_desc[SLOT_BITS-1:0];

    assign available = (visible != rd_desc);
    assign frame_length = lengths[head];
    assign frame_ip_valid = ip_good[head];
    assign frame_l4_valid = l4_good[head];

    // Mask trailing keep=0 bytes on write; Even/Odd 128-bit XPM SDP BRAM banks with READ_LATENCY_B=2 (DOA_REG=1).
    wire [127:0] masked_s_data;
    generate
        for (genvar b = 0; b < 16; b = b + 1) begin : mask_in
            assign masked_s_data[b*8 +: 8] = s_keep[b] ? s_data[b*8 +: 8] : 8'd0;
        end
    endgenerate

    wire [DATA_WORD_BITS-1:0] abs_row = bases[head] + {{(DATA_WORD_BITS - (FRAME_BITS-4)){1'b0}}, read_addr[FRAME_BITS-1:4]};
    wire [BANK_ADDR_BITS-1:0] even_raddr = abs_row[DATA_WORD_BITS-1:1] + {{(BANK_ADDR_BITS-1){1'b0}}, abs_row[0]};
    wire [BANK_ADDR_BITS-1:0] odd_raddr = abs_row[DATA_WORD_BITS-1:1];

    reg bank_we_even_q, bank_we_odd_q;
    reg [BANK_ADDR_BITS-1:0] bank_waddr_q;
    reg [127:0] bank_wdata_q;
    always @(posedge clk) begin
        if (rst) begin
            bank_we_even_q <= 1'b0;
            bank_we_odd_q <= 1'b0;
        end else begin
            bank_we_even_q <= accept && !wr_data[0];
            bank_we_odd_q <= accept && wr_data[0];
        end
        bank_waddr_q <= wr_data[DATA_WORD_BITS-1:1];
        bank_wdata_q <= masked_s_data;
    end

    wire [127:0] even_q2, odd_q2;
    xpm_memory_sdpram #(
        .ADDR_WIDTH_A(BANK_ADDR_BITS), .ADDR_WIDTH_B(BANK_ADDR_BITS),
        .AUTO_SLEEP_TIME(0), .BYTE_WRITE_WIDTH_A(128), .CLOCKING_MODE("common_clock"),
        .ECC_MODE("no_ecc"), .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
        .MEMORY_OPTIMIZATION("true"), .MEMORY_PRIMITIVE("block"),
        .MEMORY_SIZE(BANK_WORDS * 128),
        .MESSAGE_CONTROL(0), .READ_DATA_WIDTH_B(128), .READ_LATENCY_B(2),
        .READ_RESET_VALUE_B("0"), .RST_MODE_B("SYNC"), .SIM_ASSERT_CHK(1),
        .USE_EMBEDDED_CONSTRAINT(0), .USE_MEM_INIT(0), .WAKEUP_TIME("disable_sleep"),
        .WRITE_DATA_WIDTH_A(128), .WRITE_MODE_B("read_first")
    ) even_bank (
        .clka(clk), .clkb(clk),
        .ena(bank_we_even_q), .enb(1'b1),
        .wea(1'b1), .addra(bank_waddr_q), .addrb(even_raddr),
        .dina(bank_wdata_q), .doutb(even_q2),
        .regceb(1'b1), .rstb(1'b0), .sleep(1'b0),
        .injectdbiterra(1'b0), .injectsbiterra(1'b0), .dbiterrb(), .sbiterrb()
    );

    xpm_memory_sdpram #(
        .ADDR_WIDTH_A(BANK_ADDR_BITS), .ADDR_WIDTH_B(BANK_ADDR_BITS),
        .AUTO_SLEEP_TIME(0), .BYTE_WRITE_WIDTH_A(128), .CLOCKING_MODE("common_clock"),
        .ECC_MODE("no_ecc"), .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
        .MEMORY_OPTIMIZATION("true"), .MEMORY_PRIMITIVE("block"),
        .MEMORY_SIZE(BANK_WORDS * 128),
        .MESSAGE_CONTROL(0), .READ_DATA_WIDTH_B(128), .READ_LATENCY_B(2),
        .READ_RESET_VALUE_B("0"), .RST_MODE_B("SYNC"), .SIM_ASSERT_CHK(1),
        .USE_EMBEDDED_CONSTRAINT(0), .USE_MEM_INIT(0), .WAKEUP_TIME("disable_sleep"),
        .WRITE_DATA_WIDTH_A(128), .WRITE_MODE_B("read_first")
    ) odd_bank (
        .clka(clk), .clkb(clk),
        .ena(bank_we_odd_q), .enb(1'b1),
        .wea(1'b1), .addra(bank_waddr_q), .addrb(odd_raddr),
        .dina(bank_wdata_q), .doutb(odd_q2),
        .regceb(1'b1), .rstb(1'b0), .sleep(1'b0),
        .injectdbiterra(1'b0), .injectsbiterra(1'b0), .dbiterrb(), .sbiterrb()
    );

    reg abs_odd_s1, abs_odd_s2;
    reg [3:0] read_sub_s1, read_sub_s2;
    always @(posedge clk) begin
        abs_odd_s1 <= abs_row[0];
        abs_odd_s2 <= abs_odd_s1;
        read_sub_s1 <= read_addr[3:0];
        read_sub_s2 <= read_sub_s1;
    end

    wire [255:0] pair256 = abs_odd_s2 ? {even_q2, odd_q2} : {odd_q2, even_q2};
    wire [255:0] shifted256 = pair256 >> {read_sub_s2, 3'b000};
    assign read_data128 = shifted256[127:0];
    assign read_data = shifted256[63:0];

    // Online pre-decoding of Ethernet/ARP/IPv4/TCP/UDP/RBCP header scalars across beats 0..3.
    reg [47:0] ing_src_mac;
    reg [31:0] ing_src_ip, ing_seg_seq, ing_seg_ack;
    reg [15:0] ing_ip_len, ing_ip_id, ing_src_port, ing_hdr46_47, ing_hdr48_49;
    reg [7:0] ing_proto;
    reg ing_is_ipv4_dst, ing_ip_b14_ok, ing_ip_s1_ok;
    reg ing_arp_s0_ok, ing_arp_s1_ok;
    reg ing_is_arp, ing_ipv4_hdr_ok, ing_is_tcp_port, ing_is_rbcp_port;

    wire [47:0] beat0_dst_mac = {s_data[7:0], s_data[15:8], s_data[23:16], s_data[31:24], s_data[39:32], s_data[47:40]};
    wire [47:0] beat0_src_mac = {s_data[55:48], s_data[63:56], s_data[71:64], s_data[79:72], s_data[87:80], s_data[95:88]};
    wire [15:0] beat0_etype   = {s_data[103:96], s_data[111:104]};

    wire beat2_arp_match = ing_arp_s1_ok && (&s_keep[9:0]) &&
        ({s_data[55:48], s_data[63:56], s_data[71:64], s_data[79:72]} == LOCAL_IP);
    wire beat2_ip_hdr_ok = ing_ip_s1_ok && (&s_keep[1:0]) &&
        ({s_data[7:0], s_data[15:8]} == LOCAL_IP[15:0]);
    wire beat2_tcp_port  = beat2_ip_hdr_ok && (&s_keep[15:0]) &&
        (ing_proto == 8'd6) && ({s_data[39:32], s_data[47:40]} == TCP_PORT);
    wire beat2_rbcp_port = beat2_ip_hdr_ok && (&s_keep[15:0]) &&
        (ing_proto == 8'd17) && ({s_data[39:32], s_data[47:40]} == RBCP_PORT);

    always @(posedge clk) begin
        if (rst) begin
            ing_src_mac <= 48'd0;
            ing_src_ip <= 32'd0;
            ing_seg_seq <= 32'd0;
            ing_seg_ack <= 32'd0;
            ing_ip_len <= 16'd0;
            ing_ip_id <= 16'd0;
            ing_src_port <= 16'd0;
            ing_hdr46_47 <= 16'd0;
            ing_hdr48_49 <= 16'd0;
            ing_proto <= 8'd0;
            ing_is_ipv4_dst <= 1'b0;
            ing_ip_b14_ok <= 1'b0;
            ing_ip_s1_ok <= 1'b0;
            ing_arp_s0_ok <= 1'b0;
            ing_arp_s1_ok <= 1'b0;
            ing_is_arp <= 1'b0;
            ing_ipv4_hdr_ok <= 1'b0;
            ing_is_tcp_port <= 1'b0;
            ing_is_rbcp_port <= 1'b0;
        end else if (accept) begin
            if (index16 == 0) begin
                ing_src_mac <= beat0_src_mac;
                ing_is_ipv4_dst <= (beat0_dst_mac == LOCAL_MAC) && (beat0_etype == 16'h0800);
                ing_ip_b14_ok <= (s_data[119:112] == 8'h45);
                ing_arp_s0_ok <= ((beat0_dst_mac == LOCAL_MAC) || (beat0_dst_mac == 48'hffffffffffff)) &&
                    (beat0_etype == 16'h0806) && ({s_data[119:112], s_data[127:120]} == 16'h0001);
                ing_ip_s1_ok <= 1'b0;
                ing_arp_s1_ok <= 1'b0;
                ing_is_arp <= 1'b0;
                ing_ipv4_hdr_ok <= 1'b0;
                ing_is_tcp_port <= 1'b0;
                ing_is_rbcp_port <= 1'b0;
            end else if (index16 == 1) begin
                ing_ip_len <= {s_data[7:0], s_data[15:8]};
                ing_ip_id <= {s_data[23:16], s_data[31:24]};
                ing_proto <= s_data[63:56];
                ing_ip_s1_ok <= ing_is_ipv4_dst && ing_ip_b14_ok &&
                    ((s_data[39:32] & 8'hbf) == 8'd0) && (s_data[47:40] == 8'd0) &&
                    (s_data[55:48] != 8'd0) && ({s_data[119:112], s_data[127:120]} == LOCAL_IP[31:16]);
                ing_arp_s1_ok <= ing_arp_s0_ok &&
                    ({s_data[7:0], s_data[15:8], s_data[23:16], s_data[31:24], s_data[39:32], s_data[47:40]} == 48'h080006040001) &&
                    ({s_data[55:48], s_data[63:56], s_data[71:64], s_data[79:72], s_data[87:80], s_data[95:88]} == ing_src_mac);
                ing_src_ip <= ing_arp_s0_ok ?
                    {s_data[103:96], s_data[111:104], s_data[119:112], s_data[127:120]} :
                    {s_data[87:80], s_data[95:88], s_data[103:96], s_data[111:104]};
            end else if (index16 == 2) begin
                ing_is_arp <= beat2_arp_match;
                ing_ipv4_hdr_ok <= beat2_ip_hdr_ok;
                ing_is_tcp_port <= beat2_tcp_port;
                ing_is_rbcp_port <= beat2_rbcp_port;
                ing_src_port <= {s_data[23:16], s_data[31:24]};
                ing_seg_seq <= {s_data[55:48], s_data[63:56], s_data[71:64], s_data[79:72]};
                ing_seg_ack <= {s_data[87:80], s_data[95:88], s_data[103:96], s_data[111:104]};
                ing_hdr46_47 <= {s_data[119:112], s_data[127:120]};
                ing_hdr48_49 <= 16'd0;
            end else if (index16 == 3) begin
                ing_hdr48_49 <= {s_data[7:0], s_data[15:8]};
            end
        end
    end

    wire final_is_ipv4_dst = (index16 == 0) ?
        ((beat0_dst_mac == LOCAL_MAC) && (beat0_etype == 16'h0800)) : ing_is_ipv4_dst;
    wire final_is_arp = (index16 < 2) ? 1'b0 :
        (index16 == 2) ? beat2_arp_match : ing_is_arp;
    wire final_ipv4_hdr_ok = (index16 < 2) ? 1'b0 :
        (index16 == 2) ? beat2_ip_hdr_ok : ing_ipv4_hdr_ok;
    wire final_is_tcp_port = (index16 < 3) ? 1'b0 :
        (index16 == 3) ? (ing_is_tcp_port && (&s_keep[5:0])) : ing_is_tcp_port;
    wire final_is_rbcp_port = (index16 < 3) ? 1'b0 :
        (index16 == 3) ? (ing_is_rbcp_port && (&s_keep[1:0])) : ing_is_rbcp_port;
    wire [47:0] final_src_mac = (index16 == 0) ? beat0_src_mac : ing_src_mac;
    wire [15:0] final_hdr48_49 = (index16 < 3) ? 16'd0 :
        (index16 == 3) ? {s_data[7:0], s_data[15:8]} : ing_hdr48_49;

    wire [DESC_BITS-1:0] desc_wdata = {
        final_is_arp,
        final_is_ipv4_dst,
        final_ipv4_hdr_ok,
        final_is_tcp_port,
        final_is_rbcp_port,
        final_src_mac,
        ing_src_ip,
        ing_ip_len,
        ing_src_port,
        ing_seg_seq,
        ing_seg_ack,
        {ing_hdr46_47, final_hdr48_49}
    };

    (* ram_style = "distributed" *) reg [DESC_BITS-1:0] desc_mem[0:SLOTS-1];
    initial begin
        for (integer idx = 0; idx < SLOTS; idx = idx + 1) begin
            bases[idx] = {DATA_WORD_BITS{1'b0}};
            lengths_words[idx] = {WORD_COUNT_BITS{1'b0}};
            lengths[idx] = {FRAME_BITS{1'b0}};
            ip_good[idx] = 1'b0;
            l4_good[idx] = 1'b0;
            desc_mem[idx] = {DESC_BITS{1'b0}};
        end
    end
    always @(posedge clk) begin
        if (!rst && publish)
            desc_mem[tail] <= desc_wdata;
    end
    assign {
        frame_is_arp_req,
        frame_is_ipv4_dst,
        frame_ipv4_hdr_ok,
        frame_is_tcp_port,
        frame_is_rbcp_port,
        frame_src_mac,
        frame_src_ip,
        frame_ip_length,
        frame_src_port,
        frame_seg_seq,
        frame_seg_ack,
        frame_hdr46_49
    } = desc_mem[head];

    generate
        if (ENABLE_DIAGNOSTICS != 0) begin : gen_ip_id
            (* ram_style = "distributed" *) reg [15:0] ip_id_mem[0:SLOTS-1];
            always @(posedge clk) begin
                if (!rst && publish) ip_id_mem[tail] <= ing_ip_id;
            end
            assign frame_ip_id = ip_id_mem[head];
        end else begin : gen_no_ip_id
            assign frame_ip_id = 16'd0;
        end
    endgenerate

    always @(posedge clk) begin
        if (rst) begin
            wr_desc <= {(SLOT_BITS+1){1'b0}};
            rd_desc <= {(SLOT_BITS+1){1'b0}};
            wr_data <= {(DATA_WORD_BITS+1){1'b0}};
            rd_data <= {(DATA_WORD_BITS+1){1'b0}};
            frame_base <= {(DATA_WORD_BITS+1){1'b0}};
            active <= 1'b0;
            aborted <= 1'b0;
            full_abort <= 1'b0;
            index16 <= {WORD_COUNT_BITS{1'b0}};
            frames <= 32'd0;
            bad_frames <= 32'd0;
            dropped <= 32'd0;
            full_drops <= 32'd0;
            format_drops <= 32'd0;
            queue_highwater <= {(SLOT_BITS+1){1'b0}};
            words_highwater <= {(DATA_WORD_BITS+1){1'b0}};
        end else begin
            if (queue_used > queue_highwater) queue_highwater <= queue_used;
            if (used > words_highwater) words_highwater <= used;
            if (pop && available) begin
                rd_desc <= rd_desc + 1'b1;
                rd_data <= rd_data + {{(DATA_WORD_BITS+1-WORD_COUNT_BITS){1'b0}}, lengths_words[head]};
            end
            if (s_valid) begin
                if (!active) begin
                    frame_base <= wr_data;
                    aborted <= no_desc || no_data;
                    full_abort <= no_desc || no_data;
                end
                if (no_data) begin
                    aborted <= 1'b1;
                    full_abort <= 1'b1;
                end
                if (!keep_ok || (!s_last && !(&s_keep)) || (index16 >= MAX_WORDS - 1))
                    aborted <= 1'b1;
                if (accept) wr_data <= wr_data + 1'b1;
                active <= !s_last;
                if (s_last) begin
                    index16 <= {WORD_COUNT_BITS{1'b0}};
                    aborted <= 1'b0;
                    full_abort <= 1'b0;
                    if (publish) begin
                        bases[tail] <= active ? frame_base[DATA_WORD_BITS-1:0] : wr_data[DATA_WORD_BITS-1:0];
                        lengths[tail] <= total_bytes[FRAME_BITS-1:0];
                        lengths_words[tail] <= index16 + 1'b1;
                        wr_desc <= wr_desc + 1'b1;
                        frames <= frames + 1'b1;
                    end else begin
                        wr_data <= active ? frame_base : wr_data;
                        if (s_bad) bad_frames <= bad_frames + 1'b1;
                        else begin
                            dropped <= dropped + 1'b1;
                            if (no_data || (active ? full_abort : no_desc)) full_drops <= full_drops + 1'b1;
                            else format_drops <= format_drops + 1'b1;
                        end
                    end
                end else if (!(&index16)) begin
                    index16 <= index16 + 1'b1;
                end
            end
            if (clear_statistics) begin
                full_drops <= 32'd0;
                format_drops <= 32'd0;
                queue_highwater <= queue_used;
                words_highwater <= used;
            end
        end
    end

    // 4-stage pipelined 128-bit IPv4 + L4 checksum verifier (dead 64-bit ip_sums/l4_sums LUTRAMs removed).
    reg [16:0] ip_end;
    reg [15:0] ip_length_cs, src0, src1, dst0, dst1;
    reg [7:0] proto_cs;
    always @(posedge clk) if (s_valid) begin
        if (index16 == 1) begin
            ip_length_cs <= {s_data[7:0], s_data[15:8]};
            ip_end <= {1'b0, s_data[7:0], s_data[15:8]} + 17'd14;
            proto_cs <= s_data[63:56];
            src0 <= {s_data[87:80], s_data[95:88]};
            src1 <= {s_data[103:96], s_data[111:104]};
            dst0 <= {s_data[119:112], s_data[127:120]};
        end
        if (index16 == 2) dst1 <= {s_data[7:0], s_data[15:8]};
    end
    wire [16:0] pseudo_src = {1'b0, src0} + {1'b0, src1};
    wire [16:0] pseudo_dst = {1'b0, dst0} + {1'b0, dst1};
    wire [17:0] pseudo_length = {2'd0, ip_length_cs} + {10'd0, proto_cs} - 18'd20;
    wire [17:0] pseudo_addresses = {1'b0, pseudo_src} + {1'b0, pseudo_dst};
    reg [18:0] pseudo0, pseudo1, pseudo2, pseudo3;

    wire same_end = ({{(13-WORD_COUNT_BITS){1'b0}}, index16} == ip_end[16:4]);
    wire before_end = ({{(13-WORD_COUNT_BITS){1'b0}}, index16} < ip_end[16:4]);
    reg [15:0] ipword[0:7], l4word[0:7];
    generate
        for (genvar j = 0; j < 8; j = j + 1) begin : sums
            wire in_ip = ((index16 == 0) && (j == 7)) || (index16 == 1) || ((index16 == 2) && (j == 0));
            wire l4 = (index16 > 2) || ((index16 == 2) && (j >= 1));
            wire hi = l4 && s_keep[2*j] && (before_end || (same_end && (2*j < ip_end[3:0])));
            wire lo = l4 && s_keep[2*j+1] && (before_end || (same_end && (2*j+1 < ip_end[3:0])));
            always @(posedge clk) begin
                ipword[j] <= {in_ip && s_keep[2*j] ? s_data[16*j +: 8] : 8'd0,
                              in_ip && s_keep[2*j+1] ? s_data[16*j+8 +: 8] : 8'd0};
                l4word[j] <= {hi ? s_data[16*j +: 8] : 8'd0,
                              lo ? s_data[16*j+8 +: 8] : 8'd0};
            end
        end
    endgenerate

    reg [16:0] ip_pair[0:3], l4_pair[0:3];
    generate
        for (genvar j = 0; j < 4; j = j + 1) begin : pairs
            always @(posedge clk) begin
                ip_pair[j] <= {1'b0, ipword[2*j]} + {1'b0, ipword[2*j+1]};
                l4_pair[j] <= {1'b0, l4word[2*j]} + {1'b0, l4word[2*j+1]};
            end
        end
    endgenerate

    reg [17:0] ip_half[0:1], l4_half[0:1];
    generate
        for (genvar j = 0; j < 2; j = j + 1) begin : halves
            always @(posedge clk) begin
                ip_half[j] <= {1'b0, ip_pair[2*j]} + {1'b0, ip_pair[2*j+1]};
                l4_half[j] <= {1'b0, l4_pair[2*j]} + {1'b0, l4_pair[2*j+1]};
            end
        end
    endgenerate

    reg [18:0] ip_beat, l4_beat;
    reg [3:0] v, first, last_commit;
    reg [SLOT_BITS-1:0] tags[0:3];
    reg [31:0] ip_acc, l4_acc, final_ip, final_l4;
    reg [18:0] final_pseudo;
    reg commit0, commit1;
    reg [SLOT_BITS-1:0] slot0, slot1;
    reg [31:0] ip_q, l4_q;

    function automatic [15:0] fold(input [31:0] x);
        reg [16:0] sum;
        begin
            sum = {1'b0, x[31:16]} + {1'b0, x[15:0]};
            fold = sum[15:0] + sum[16];
        end
    endfunction

    always @(posedge clk) begin
        ip_beat <= {1'b0, ip_half[0]} + {1'b0, ip_half[1]};
        l4_beat <= {1'b0, l4_half[0]} + {1'b0, l4_half[1]};
        pseudo0 <= {1'b0, pseudo_addresses} + {1'b0, pseudo_length};
        pseudo1 <= pseudo0;
        pseudo2 <= pseudo1;
        pseudo3 <= pseudo2;
        tags[0] <= tail;
        for (integer j = 1; j < 4; j = j + 1) tags[j] <= tags[j-1];
        if (rst) begin
            v <= 4'd0;
            first <= 4'd0;
            last_commit <= 4'd0;
            commit0 <= 1'b0;
            commit1 <= 1'b0;
            visible <= {(SLOT_BITS+1){1'b0}};
            ip_acc <= 32'd0;
            l4_acc <= 32'd0;
        end else begin
            v <= {v[2:0], s_valid};
            first <= {first[2:0], !active};
            last_commit <= {last_commit[2:0], publish};
            if (v[3]) begin
                ip_acc <= (first[3] ? 32'd0 : ip_acc) + {13'd0, ip_beat};
                l4_acc <= (first[3] ? 32'd0 : l4_acc) + {13'd0, l4_beat};
            end
            commit0 <= last_commit[3];
            commit1 <= commit0;
            if (last_commit[3]) begin
                slot0 <= tags[3];
                final_ip <= (first[3] ? 32'd0 : ip_acc) + {13'd0, ip_beat};
                final_l4 <= (first[3] ? 32'd0 : l4_acc) + {13'd0, l4_beat};
                final_pseudo <= pseudo3;
            end
            if (commit0) begin
                slot1 <= slot0;
                ip_q <= final_ip;
                l4_q <= final_l4 + {13'd0, final_pseudo};
            end
            if (commit1) begin
                ip_good[slot1] <= (fold(ip_q) == 16'hffff);
                l4_good[slot1] <= (fold(l4_q) == 16'hffff);
                visible <= visible + 1'b1;
            end
        end
    end
endmodule
