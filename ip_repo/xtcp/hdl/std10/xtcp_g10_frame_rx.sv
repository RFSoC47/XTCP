// XTCP packed complete-frame queue with 2-bank 64-bit SDP BRAM and compact
// pre-decoded header descriptors. Eliminates the 16-lane forced-16-RAMB36 split,
// 16x 16-bit read adders, 128-bit 16:1 barrel rotator, and 768-LUTRAM raw header
// mirror while preserving zero side effects before MAC FCS/length acceptance.
module xtcp_g10_frame_rx #(
    parameter integer SLOT_BITS = 6,
    parameter integer DATA_WORD_BITS = 12,
    parameter [47:0] LOCAL_MAC = 48'h025100030001,
    parameter [31:0] LOCAL_IP = 32'hc0a80a0a,
    parameter [15:0] TCP_PORT = 16'd24,
    parameter [15:0] RBCP_PORT = 16'd4660,
    parameter integer ENABLE_DIAGNOSTICS = 0
)(
    input wire clk, rst, clear_statistics,
    input wire [63:0] s_data,
    input wire [7:0] s_keep,
    input wire s_valid, s_last, s_bad,
    output wire available,
    output wire [11:0] frame_length,
    input wire pop,
    input wire [10:0] read_addr,
    output wire [63:0] read_data,
    output wire [127:0] read_aligned128,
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
    output reg [31:0] frames, bad_frames, dropped,
    output reg [31:0] full_drops, format_drops,
    output wire [SLOT_BITS:0] queue_used,
    output reg [SLOT_BITS:0] queue_highwater,
    output reg [DATA_WORD_BITS:0] words_highwater,
    output wire full_start
);
    localparam integer SLOTS = 1 << SLOT_BITS;
    localparam integer DATA_WORDS = 1 << DATA_WORD_BITS;
    localparam integer BANK_ADDR_BITS = DATA_WORD_BITS - 1;
    localparam integer BANK_WORDS = 1 << BANK_ADDR_BITS;
    localparam integer DESC_BITS = 213;

    reg [DATA_WORD_BITS:0] data_producer, data_consumer, frame_start_word;
    reg [DATA_WORD_BITS-1:0] starts[0:SLOTS-1];
    reg [8:0] words[0:SLOTS-1];
    reg [SLOT_BITS:0] producer, consumer, visible_producer;
    reg [8:0] word_index;
    reg active, discard, discard_full;
    reg [11:0] lengths[0:SLOTS-1];
    reg ip_valid[0:SLOTS-1], l4_valid[0:SLOTS-1];

    reg [31:0] ip_acc, l4_acc;
    reg [15:0] ingress_ip_length, ing_ip_id, ing_src_port;
    reg [31:0] ingress_src, ingress_dst, pseudo_seed;
    reg [7:0] ingress_protocol;
    reg [47:0] ing_src_mac;
    reg [31:0] ing_seg_seq, ing_seg_ack, ing_hdr46_49;
    reg ing_dst_unicast, ing_dst_bcast;
    reg ing_is_ipv4_dst, ing_arp_ok, ing_ip_ok;
    reg ing_is_arp, ing_ipv4_hdr_ok, ing_is_tcp_port, ing_is_rbcp_port;

    wire [15:0] ip_limit = 16'd14 + ingress_ip_length;
    wire [15:0] ip_word[0:3], l4_word[0:3];
    wire [16:0] ip_pair[0:1], l4_pair[0:1];
    wire [17:0] beat_ip = {1'b0, ip_pair[0]} + {1'b0, ip_pair[1]};
    wire [17:0] beat_l4 = {1'b0, l4_pair[0]} + {1'b0, l4_pair[1]};

    generate
        for (genvar w = 0; w < 4; w = w + 1) begin : checksum_words
            wire [11:0] byte_pos0 = {word_index, 3'b000} + (2 * w);
            wire [11:0] byte_pos1 = {word_index, 3'b000} + (2 * w + 1);
            wire ih = s_keep[2*w] && (byte_pos0 >= 12'd14) && (byte_pos0 < 12'd34);
            wire il = s_keep[2*w+1] && (byte_pos1 >= 12'd14) && (byte_pos1 < 12'd34);
            wire lh = s_keep[2*w] && (byte_pos0 >= 12'd34) && ({4'd0, byte_pos0} < ip_limit);
            wire ll = s_keep[2*w+1] && (byte_pos1 >= 12'd34) && ({4'd0, byte_pos1} < ip_limit);
            assign ip_word[w] = {ih ? s_data[16*w +: 8] : 8'd0, il ? s_data[16*w+8 +: 8] : 8'd0};
            assign l4_word[w] = {lh ? s_data[16*w +: 8] : 8'd0, ll ? s_data[16*w+8 +: 8] : 8'd0};
        end
        for (genvar w = 0; w < 2; w = w + 1) begin : checksum_pairs
            assign ip_pair[w] = {1'b0, ip_word[2*w]} + {1'b0, ip_word[2*w+1]};
            assign l4_pair[w] = {1'b0, l4_word[2*w]} + {1'b0, l4_word[2*w+1]};
        end
    endgenerate

    wire [16:0] pseudo_src = {1'b0, ingress_src[31:16]} + {1'b0, ingress_src[15:0]};
    wire [16:0] pseudo_dst = {1'b0, ingress_dst[31:16]} + {1'b0, ingress_dst[15:0]};
    wire [17:0] pseudo_addresses = {1'b0, pseudo_src} + {1'b0, pseudo_dst};

    function automatic [15:0] fold(input [31:0] v);
        reg [16:0] t;
        begin
            t = {1'b0, v[15:0]} + {1'b0, v[31:16]};
            fold = t[15:0] + t[16];
        end
    endfunction

    reg [1:0] commit_valid;
    reg [SLOT_BITS-1:0] commit_slot0, commit_slot1;
    reg [31:0] final_ip0, final_ip1, final_l40, final_l41, final_pseudo;

    wire [SLOT_BITS:0] occupancy = producer - consumer;
    wire descriptor_full = (occupancy == SLOTS);
    wire [DATA_WORD_BITS:0] used_words = data_producer - data_consumer;
    wire data_full = (used_words == DATA_WORDS);
    wire full = descriptor_full || data_full;

    assign queue_used = occupancy;
    assign full_start = s_valid && !(active && discard) && ((!active && descriptor_full) || data_full);
    wire accept_word = s_valid && !(active ? discard : descriptor_full) && !data_full && (word_index < 9'd256);
    wire [DATA_WORD_BITS-1:0] write_index = data_producer[DATA_WORD_BITS-1:0];

    integer count;
    reg keep_ok;
    always @* begin
        count = 0;
        for (integer k = 0; k < 8; k = k + 1) count = count + s_keep[k];
        keep_ok = (s_keep != 8'd0) && ((({1'b0, s_keep} + 9'd1) & {1'b0, s_keep}) == 9'd0);
    end

    // Two interleaved 64-bit SDP BRAM banks (Even 8B words and Odd 8B words):
    // 8 RAMB36 total at DATA_WORD_BITS=12 (32 KiB), 4 RAMB36 at DATA_WORD_BITS=11 (16 KiB).
    wire [63:0] masked_s_data = {
        s_keep[7] ? s_data[63:56] : 8'd0,
        s_keep[6] ? s_data[55:48] : 8'd0,
        s_keep[5] ? s_data[47:40] : 8'd0,
        s_keep[4] ? s_data[39:32] : 8'd0,
        s_keep[3] ? s_data[31:24] : 8'd0,
        s_keep[2] ? s_data[23:16] : 8'd0,
        s_keep[1] ? s_data[15:8]  : 8'd0,
        s_keep[0] ? s_data[7:0]   : 8'd0
    };
    wire [DATA_WORD_BITS-1:0] abs_word = starts[consumer[SLOT_BITS-1:0]] +
        {{(DATA_WORD_BITS-8){1'b0}}, read_addr[10:3]};
    wire [BANK_ADDR_BITS-1:0] even_raddr = abs_word[DATA_WORD_BITS-1:1] +
        {{(BANK_ADDR_BITS-1){1'b0}}, abs_word[0]};
    wire [BANK_ADDR_BITS-1:0] odd_raddr = abs_word[DATA_WORD_BITS-1:1];

    (* ram_style = "block" *) reg [63:0] even_mem[0:BANK_WORDS-1];
    (* ram_style = "block" *) reg [63:0] odd_mem[0:BANK_WORDS-1];
    reg [63:0] even_q, odd_q;
    reg abs_odd_q;
    reg [2:0] read_sub_q;

    always @(posedge clk) begin
        if (accept_word && !write_index[0])
            even_mem[write_index[DATA_WORD_BITS-1:1]] <= masked_s_data;
        if (accept_word && write_index[0])
            odd_mem[write_index[DATA_WORD_BITS-1:1]] <= masked_s_data;
        even_q <= even_mem[even_raddr];
        odd_q <= odd_mem[odd_raddr];
        abs_odd_q <= abs_word[0];
        read_sub_q <= read_addr[2:0];
    end

    assign read_aligned128 = abs_odd_q ? {even_q, odd_q} : {odd_q, even_q};
    wire [127:0] shifted_read = read_aligned128 >> {read_sub_q, 3'b000};
    assign read_data = shifted_read[63:0];

    // Compact 213-bit pre-decoded header descriptor per slot (vs 832 LUTRAMs previously).
    wire [47:0] final_src_mac = (word_index == 9'd1) ?
        {ing_src_mac[47:32], s_data[7:0], s_data[15:8], s_data[23:16], s_data[31:24]} : ing_src_mac;
    wire final_is_ipv4_dst = (word_index == 9'd1) ?
        (ing_dst_unicast && ({s_data[39:32], s_data[47:40]} == 16'h0800)) : ing_is_ipv4_dst;
    wire final_is_arp = (word_index == 9'd5) ?
        (ing_arp_ok && (s_keep[1:0] == 2'b11) && ({s_data[7:0], s_data[15:8]} == LOCAL_IP[15:0])) : ing_is_arp;
    wire final_ipv4_hdr_ok = (word_index == 9'd4) ?
        (ing_ip_ok && (s_keep[1:0] == 2'b11) && ({s_data[7:0], s_data[15:8]} == LOCAL_IP[15:0])) : ing_ipv4_hdr_ok;
    wire final_is_tcp_port = (word_index == 9'd4) ?
        ((s_keep[5:0] == 6'h3f) && (ingress_protocol == 8'd6) && ({s_data[39:32], s_data[47:40]} == TCP_PORT)) : ing_is_tcp_port;
    wire final_is_rbcp_port = (word_index == 9'd4) ?
        ((s_keep[5:0] == 6'h3f) && (ingress_protocol == 8'd17) && ({s_data[39:32], s_data[47:40]} == RBCP_PORT)) : ing_is_rbcp_port;
    wire [15:0] final_seg_seq_lo = (word_index == 9'd5) ? {s_data[7:0], s_data[15:8]} : ing_seg_seq[15:0];
    wire [31:0] final_seg_ack = (word_index == 9'd5) ?
        {s_data[23:16], s_data[31:24], s_data[39:32], s_data[47:40]} : ing_seg_ack;
    wire [15:0] final_hdr46_47 = (word_index == 9'd5) ? {s_data[55:48], s_data[63:56]} : ing_hdr46_49[31:16];
    wire [15:0] final_hdr48_49 = (word_index == 9'd6) ? {s_data[7:0], s_data[15:8]} : ing_hdr46_49[15:0];

    wire frame_accept = s_valid && s_last && !s_bad &&
        !((active ? discard : descriptor_full) || data_full || !keep_ok || (word_index >= 9'd255) ||
          ((word_index * 8 + count) > 1514) || ((word_index * 8 + count) < 14));

    wire [DESC_BITS-1:0] desc_wdata = {
        final_is_arp,
        final_is_ipv4_dst,
        final_ipv4_hdr_ok,
        final_is_tcp_port,
        final_is_rbcp_port,
        final_src_mac,
        ingress_src,
        ingress_ip_length,
        ing_src_port,
        {ing_seg_seq[31:16], final_seg_seq_lo},
        final_seg_ack,
        {final_hdr46_47, final_hdr48_49}
    };

    (* ram_style = "distributed" *) reg [DESC_BITS-1:0] desc_mem[0:SLOTS-1];
    always @(posedge clk) begin
        if (!rst && frame_accept)
            desc_mem[producer[SLOT_BITS-1:0]] <= desc_wdata;
    end
    wire [DESC_BITS-1:0] desc_rdata = desc_mem[consumer[SLOT_BITS-1:0]];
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
    } = desc_rdata;

    generate
        if (ENABLE_DIAGNOSTICS != 0) begin : gen_ip_id_mem
            (* ram_style = "distributed" *) reg [15:0] ip_id_mem[0:SLOTS-1];
            always @(posedge clk) begin
                if (!rst && frame_accept)
                    ip_id_mem[producer[SLOT_BITS-1:0]] <= ing_ip_id;
            end
            assign frame_ip_id = ip_id_mem[consumer[SLOT_BITS-1:0]];
        end else begin : gen_no_ip_id
            assign frame_ip_id = 16'd0;
        end
    endgenerate

    assign available = (visible_producer != consumer);
    assign frame_length = lengths[consumer[SLOT_BITS-1:0]];
    assign frame_ip_valid = ip_valid[consumer[SLOT_BITS-1:0]];
    assign frame_l4_valid = l4_valid[consumer[SLOT_BITS-1:0]];

    always @(posedge clk) begin
        if (rst) begin
            producer <= {(SLOT_BITS+1){1'b0}};
            consumer <= {(SLOT_BITS+1){1'b0}};
            visible_producer <= {(SLOT_BITS+1){1'b0}};
            word_index <= 9'd0;
            active <= 1'b0;
            discard <= 1'b0;
            discard_full <= 1'b0;
            frames <= 32'd0;
            bad_frames <= 32'd0;
            dropped <= 32'd0;
            full_drops <= 32'd0;
            format_drops <= 32'd0;
            queue_highwater <= {(SLOT_BITS+1){1'b0}};
            data_producer <= {(DATA_WORD_BITS+1){1'b0}};
            data_consumer <= {(DATA_WORD_BITS+1){1'b0}};
            frame_start_word <= {(DATA_WORD_BITS+1){1'b0}};
            words_highwater <= {(DATA_WORD_BITS+1){1'b0}};
            ip_acc <= 32'd0;
            l4_acc <= 32'd0;
            ingress_ip_length <= 16'd0;
            ing_ip_id <= 16'd0;
            ing_src_port <= 16'd0;
            ingress_src <= 32'd0;
            ingress_dst <= 32'd0;
            ingress_protocol <= 8'd0;
            pseudo_seed <= 32'd0;
            ing_src_mac <= 48'd0;
            ing_seg_seq <= 32'd0;
            ing_seg_ack <= 32'd0;
            ing_hdr46_49 <= 32'd0;
            ing_dst_unicast <= 1'b0;
            ing_dst_bcast <= 1'b0;
            ing_is_ipv4_dst <= 1'b0;
            ing_arp_ok <= 1'b0;
            ing_ip_ok <= 1'b0;
            ing_is_arp <= 1'b0;
            ing_ipv4_hdr_ok <= 1'b0;
            ing_is_tcp_port <= 1'b0;
            ing_is_rbcp_port <= 1'b0;
            commit_valid <= 2'b00;
            commit_slot0 <= {SLOT_BITS{1'b0}};
            commit_slot1 <= {SLOT_BITS{1'b0}};
            final_ip0 <= 32'd0;
            final_ip1 <= 32'd0;
            final_l40 <= 32'd0;
            final_l41 <= 32'd0;
            final_pseudo <= 32'd0;
        end else begin
            if (ENABLE_DIAGNOSTICS != 0) begin
                if (occupancy > queue_highwater) queue_highwater <= occupancy;
                if (used_words > words_highwater) words_highwater <= used_words;
            end
            commit_valid <= {commit_valid[0], 1'b0};
            if (commit_valid[0]) begin
                final_ip1 <= final_ip0;
                final_l41 <= final_l40 + final_pseudo;
                commit_slot1 <= commit_slot0;
            end
            if (commit_valid[1]) begin
                ip_valid[commit_slot1] <= (fold(final_ip1) == 16'hffff);
                l4_valid[commit_slot1] <= (fold(final_l41) == 16'hffff);
                visible_producer <= visible_producer + 1'b1;
            end
            if (pop && available) begin
                consumer <= consumer + 1'b1;
                data_consumer <= data_consumer + {{(DATA_WORD_BITS+1-9){1'b0}}, words[consumer[SLOT_BITS-1:0]]};
            end
            if (s_valid) begin
                if (!active) begin
                    active <= 1'b1;
                    discard <= full;
                    discard_full <= full;
                    ingress_ip_length <= 16'd0;
                    frame_start_word <= data_producer;
                    ing_dst_unicast <= ({s_data[7:0], s_data[15:8], s_data[23:16], s_data[31:24], s_data[39:32], s_data[47:40]} == LOCAL_MAC);
                    ing_dst_bcast <= (&s_data[47:0]);
                    ing_src_mac[47:32] <= {s_data[55:48], s_data[63:56]};
                    ing_is_ipv4_dst <= 1'b0;
                    ing_arp_ok <= 1'b0;
                    ing_ip_ok <= 1'b0;
                    ing_is_arp <= 1'b0;
                    ing_ipv4_hdr_ok <= 1'b0;
                    ing_is_tcp_port <= 1'b0;
                    ing_is_rbcp_port <= 1'b0;
                end
                if (accept_word)
                    data_producer <= data_producer + 1'b1;
                if (data_full && !(active ? discard : descriptor_full)) begin
                    discard <= 1'b1;
                    discard_full <= 1'b1;
                end
                if (word_index == 9'd1) begin
                    ing_src_mac[31:0] <= {s_data[7:0], s_data[15:8], s_data[23:16], s_data[31:24]};
                    ing_is_ipv4_dst <= ing_dst_unicast && ({s_data[39:32], s_data[47:40]} == 16'h0800);
                    ing_arp_ok <= (ing_dst_unicast || ing_dst_bcast) &&
                                  ({s_data[39:32], s_data[47:40]} == 16'h0806) &&
                                  ({s_data[55:48], s_data[63:56]} == 16'h0001);
                    ing_ip_ok <= ing_dst_unicast &&
                                 ({s_data[39:32], s_data[47:40]} == 16'h0800) &&
                                 (s_data[55:48] == 8'h45);
                end
                if (word_index == 9'd2) begin
                    ingress_ip_length <= {s_data[7:0], s_data[15:8]};
                    if (ENABLE_DIAGNOSTICS != 0)
                        ing_ip_id <= {s_data[23:16], s_data[31:24]};
                    ingress_protocol <= s_data[63:56];
                    ing_arp_ok <= ing_arp_ok &&
                                  ({s_data[7:0], s_data[15:8], s_data[23:16], s_data[31:24], s_data[39:32], s_data[47:40]} == 48'h0800_0604_0001) &&
                                  ({s_data[55:48], s_data[63:56]} == ing_src_mac[47:32]);
                    ing_ip_ok <= ing_ip_ok &&
                                 ((s_data[39:32] & 8'hbf) == 8'h00) &&
                                 (s_data[47:40] == 8'h00) &&
                                 (s_data[55:48] != 8'h00);
                end
                if (word_index == 9'd3) begin
                    ingress_src <= ing_is_ipv4_dst ?
                        {s_data[23:16], s_data[31:24], s_data[39:32], s_data[47:40]} :
                        {s_data[39:32], s_data[47:40], s_data[55:48], s_data[63:56]};
                    ingress_dst[31:16] <= {s_data[55:48], s_data[63:56]};
                    ing_arp_ok <= ing_arp_ok &&
                                  ({s_data[7:0], s_data[15:8], s_data[23:16], s_data[31:24]} == ing_src_mac[31:0]);
                    ing_ip_ok <= ing_ip_ok &&
                                 ({s_data[55:48], s_data[63:56]} == LOCAL_IP[31:16]);
                end
                if (word_index == 9'd4) begin
                    ingress_dst[15:0] <= {s_data[7:0], s_data[15:8]};
                    ing_src_port <= {s_data[23:16], s_data[31:24]};
                    ing_seg_seq[31:16] <= {s_data[55:48], s_data[63:56]};
                    ing_arp_ok <= ing_arp_ok &&
                                  ({s_data[55:48], s_data[63:56]} == LOCAL_IP[31:16]);
                    if (s_keep[1:0] == 2'b11)
                        ing_ipv4_hdr_ok <= ing_ip_ok && ({s_data[7:0], s_data[15:8]} == LOCAL_IP[15:0]);
                    if (s_keep[5:0] == 6'h3f) begin
                        ing_is_tcp_port <= (ingress_protocol == 8'd6) && ({s_data[39:32], s_data[47:40]} == TCP_PORT);
                        ing_is_rbcp_port <= (ingress_protocol == 8'd17) && ({s_data[39:32], s_data[47:40]} == RBCP_PORT);
                    end
                end
                if (word_index == 9'd5) begin
                    pseudo_seed <= {14'd0, pseudo_addresses} + {16'd0, ingress_ip_length} - 32'd20 + {24'd0, ingress_protocol};
                    ing_seg_seq[15:0] <= {s_data[7:0], s_data[15:8]};
                    ing_seg_ack <= {s_data[23:16], s_data[31:24], s_data[39:32], s_data[47:40]};
                    ing_hdr46_49[31:16] <= {s_data[55:48], s_data[63:56]};
                    if (s_keep[1:0] == 2'b11)
                        ing_is_arp <= ing_arp_ok && ({s_data[7:0], s_data[15:8]} == LOCAL_IP[15:0]);
                end
                if (word_index == 9'd6) begin
                    ing_hdr46_49[15:0] <= {s_data[7:0], s_data[15:8]};
                end
                ip_acc <= (active ? ip_acc : 32'd0) + {14'd0, beat_ip};
                l4_acc <= (active ? l4_acc : 32'd0) + {14'd0, beat_l4};
                if (!keep_ok || (!s_last && (s_keep != 8'hff)) || (word_index >= 9'd255))
                    discard <= 1'b1;
                word_index <= word_index + 1'b1;
                if (s_last) begin
                    active <= 1'b0;
                    word_index <= 9'd0;
                    discard <= 1'b0;
                    if (s_bad) begin
                        bad_frames <= bad_frames + 1'b1;
                        data_producer <= active ? frame_start_word : data_producer;
                    end else if (!frame_accept) begin
                        dropped <= dropped + 1'b1;
                        if (ENABLE_DIAGNOSTICS != 0) begin
                            if (data_full || (active ? discard_full : descriptor_full))
                                full_drops <= full_drops + 1'b1;
                            else
                                format_drops <= format_drops + 1'b1;
                        end
                        data_producer <= active ? frame_start_word : data_producer;
                    end else begin
                        lengths[producer[SLOT_BITS-1:0]] <= word_index * 8 + count[11:0];
                        starts[producer[SLOT_BITS-1:0]] <= active ?
                            frame_start_word[DATA_WORD_BITS-1:0] : data_producer[DATA_WORD_BITS-1:0];
                        words[producer[SLOT_BITS-1:0]] <= word_index + 9'd1;
                        final_ip0 <= (active ? ip_acc : 32'd0) + {14'd0, beat_ip};
                        final_l40 <= (active ? l4_acc : 32'd0) + {14'd0, beat_l4};
                        final_pseudo <= pseudo_seed;
                        commit_slot0 <= producer[SLOT_BITS-1:0];
                        commit_valid[0] <= 1'b1;
                        producer <= producer + 1'b1;
                        frames <= frames + 1'b1;
                    end
                end
            end
            if ((ENABLE_DIAGNOSTICS != 0) && clear_statistics) begin
                full_drops <= 32'd0;
                format_drops <= 32'd0;
                queue_highwater <= occupancy;
                words_highwater <= used_words;
            end
        end
    end
endmodule
