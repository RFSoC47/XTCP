// Unified 25G XTCP 128-bit packet builder (IP_MTU = 1500 or 9000) with RFC 2018/2883 SACK/D-SACK support.
// Interfaces cleanly with READ_LATENCY_B=2 (DOA_REG=1) aligned-row xtcp_g25_tx_store:
//   - Combinationally pre-drives store_read_row = idle_row3 in B_IDLE (eliminating B_REQ1 on steady-state !frame_busy),
//   - Writes Row 0 in B_SETUP and backfills Row 16 (with pre-folded IPv4 checksum) in B_DRAIN,
//   - Expands header template to 768 bits (6 x 128b rows, bytes 0..95) to cover 32..48-byte TCP headers (1..3-block RFC 2018 SACK/D-SACK & SYN WS+SACK),
//   - Captures aligned 128-bit BRAM output into prev_row FF gearbox (0 SYNTH-6),
//   - Keeps 2-stage registered L4 checksum tree for >195.3125 MHz timing closure.
module xtcp_g25_packet_builder #(
    parameter [47:0] LOCAL_MAC = 48'h025100030001,
    parameter [31:0] LOCAL_IP = 32'hc0a80a0a,
    parameter [15:0] TCP_PORT = 16'd24, RBCP_PORT = 16'd4660,
    parameter integer LOCAL_WINDOW_SHIFT = 0,
    parameter [15:0] LOCAL_MSS = 16'd1460,
    parameter integer FRAME_BITS = 11,
    parameter integer TX_ADDR_BITS = 20,
    parameter integer ENABLE_DIAGNOSTICS = 0
)(
    input wire clk, rst, flush,
    input wire descriptor_valid,
    output wire descriptor_ready,
    output wire schedule_ready,
    input wire [1:0] descriptor_kind,
    input wire [47:0] descriptor_mac,
    input wire [31:0] descriptor_ip, descriptor_seq, descriptor_ack, descriptor_offset,
    input wire [4*(TX_ADDR_BITS-4)-1:0] descriptor_idle_row3_bus,
    input wire [15:0] descriptor_port, descriptor_window, descriptor_payload,
    input wire [7:0] descriptor_flags, descriptor_tcp_header,
    input wire descriptor_sack_perm,
    input wire [1:0] descriptor_sack_count,
    input wire [31:0] descriptor_sack_l0, descriptor_sack_r0,
    input wire [31:0] descriptor_sack_l1, descriptor_sack_r1,
    input wire [31:0] descriptor_sack_l2, descriptor_sack_r2,
    output wire [4*(TX_ADDR_BITS-4)-1:0] store_read_row_bus,
    input wire [127:0] store_read_data,
    output wire [8:0] udp_read_addr,
    input wire [7:0] udp_read_data,
    output reg [15:0] write_en,
    output reg [FRAME_BITS-1:0] write_addr,
    output reg [127:0] write_data,
    output reg frame_start,
    output reg [FRAME_BITS-1:0] frame_length,
    input wire frame_busy,
    output reg published,
    output wire [1:0] frame_kind,
    output reg [1:0] published_kind,
    output reg [31:0] cancelled_count
);
    localparam [1:0] TCP = 2'd0, ARP = 2'd1, UDP = 2'd2;
    localparam [3:0] B_IDLE     = 4'd0,
                     B_SETUP    = 4'd1,
                     B_REQ1     = 4'd2,
                     B_WORD     = 4'd3,
                     B_UDP      = 4'd4,
                     B_DRAIN    = 4'd5,
                     B_LAST_SUM = 4'd6,
                     B_SUM      = 4'd7,
                     B_START    = 4'd8,
                     B_PUBLISH  = 4'd9;
    localparam integer ROW_BITS = TX_ADDR_BITS - 4;

    reg [3:0] state;
    reg [1:0] kind;
    reg [47:0] dst_mac;
    reg [31:0] dst_ip, seq, ack;
    reg [31:0] sack_l0, sack_r0, sack_l1, sack_r1, sack_l2, sack_r2;
    reg [15:0] dst_port, window_bytes, payload_bytes, ip_length, l4_length;
    reg [7:0] flags, tcp_header;
    reg sack_perm;
    reg [1:0] sack_count;
    reg [15:0] next_ip_id, ip_id;
    reg [6:0] payload_start;
    reg [FRAME_BITS-1:0] index;

    (* keep = "true", max_fanout = 16 *) reg [ROW_BITS-1:0] store_read_row_q [0:3];
    reg [ROW_BITS-1:0] start_row3, next_row;
    reg was_busy;
    reg [3:0] payload_rot;
    reg [127:0] prev_row;

    wire [7:0] idle_pay_start = 8'd34 + descriptor_tcp_header;
    wire [TX_ADDR_BITS-1:0] idle_base0 = descriptor_offset[TX_ADDR_BITS-1:0] -
        {{(TX_ADDR_BITS-8){1'b0}}, idle_pay_start};
    wire [ROW_BITS-1:0] idle_row3 = idle_base0[TX_ADDR_BITS-1:4] + {{(ROW_BITS-2){1'b0}}, 2'd3};

    wire [255:0] shifted_rows = {store_read_data, prev_row} >> {payload_rot, 3'b000};
    wire [127:0] aligned_payload = shifted_rows[127:0];

    reg [15:0] checksum_ip;
    wire [767:0] header;
    reg [127:0] built_word;
    reg [15:0] built_mask;
    wire [FRAME_BITS-1:0] beat_addr = {index[FRAME_BITS-1:4], 4'b0};
    wire [FRAME_BITS-5:0] word_row = index[FRAME_BITS-1:4];
    wire [127:0] header_word = (word_row < {{(FRAME_BITS-7){1'b0}}, 3'd6}) ?
        header[word_row[2:0]*128 +: 128] : 128'd0;

    reg [31:0] sum_l4;
    reg [18:0] partial_l4;
    reg partial_valid, pairs_valid;
    reg [16:0] registered_pair[0:3];

    assign descriptor_ready = (state == B_IDLE) && !(flush && (descriptor_kind == TCP));
    wire use_idle_row3 = (state == B_IDLE) && descriptor_valid && descriptor_ready;
    generate
        for (genvar qg = 0; qg < 4; qg = qg + 1) begin : rrow_quads
            assign store_read_row_bus[qg*ROW_BITS +: ROW_BITS] = use_idle_row3 ?
                descriptor_idle_row3_bus[qg*ROW_BITS +: ROW_BITS] : store_read_row_q[qg];
        end
    endgenerate
    assign frame_kind = kind;
    assign schedule_ready = descriptor_ready || ((state == B_SUM) && (kind == TCP) && !flush);
    wire cancel_owned = flush && (state != B_IDLE) && (kind == TCP);
    assign udp_read_addr = (index >= {{(FRAME_BITS-6){1'b0}}, 6'd42}) ?
        (index[8:0] - 9'd42) : 9'd0;

    function automatic [15:0] fold(input [31:0] v);
        reg [16:0] t;
        begin
            t = {1'b0, v[15:0]} + {1'b0, v[31:16]};
            fold = t[15:0] + t[16];
        end
    endfunction
    wire [15:0] final_tcp_checksum = ~fold(sum_l4);

    function automatic [7:0] header_byte(
        input integer pos,
        input [1:0] kind_v,
        input [47:0] dst_mac_v,
        input [31:0] dst_ip_v, seq_v, ack_v,
        input [31:0] sack_l0_v, sack_r0_v, sack_l1_v, sack_r1_v, sack_l2_v, sack_r2_v,
        input [15:0] ip_id_v, ip_length_v, l4_length_v, dst_port_v, window_bytes_v, csum_ip_v,
        input [7:0] tcp_header_v, flags_v,
        input sack_perm_v,
        input [1:0] sack_count_v);
    begin
        header_byte = 8'd0;
        if (pos < 6) header_byte = dst_mac_v[47-pos*8 -: 8];
        else if (pos < 12) header_byte = LOCAL_MAC[47-(pos-6)*8 -: 8];
        else if (pos == 12) header_byte = 8'h08;
        else if (pos == 13) header_byte = (kind_v == ARP) ? 8'h06 : 8'h00;
        else if (kind_v == ARP) begin
            case (pos)
                14: header_byte = 8'd0; 15: header_byte = 8'd1; 16: header_byte = 8'h08;
                17: header_byte = 8'd0; 18: header_byte = 8'd6; 19: header_byte = 8'd4;
                20: header_byte = 8'd0; 21: header_byte = 8'd2;
                default: begin
                    if (pos < 28) header_byte = LOCAL_MAC[47-(pos-22)*8 -: 8];
                    else if (pos < 32) header_byte = LOCAL_IP[31-(pos-28)*8 -: 8];
                    else if (pos < 38) header_byte = dst_mac_v[47-(pos-32)*8 -: 8];
                    else if (pos < 42) header_byte = dst_ip_v[31-(pos-38)*8 -: 8];
                end
            endcase
        end else if (pos < 34) begin
            case (pos)
                14: header_byte = 8'h45;
                16: header_byte = ip_length_v[15:8]; 17: header_byte = ip_length_v[7:0];
                18: header_byte = ip_id_v[15:8];     19: header_byte = ip_id_v[7:0];
                20: header_byte = 8'h40;             22: header_byte = 8'd64;
                23: header_byte = (kind_v == TCP) ? 8'd6 : 8'd17;
                24: header_byte = csum_ip_v[15:8];   25: header_byte = csum_ip_v[7:0];
                default: begin
                    if (pos >= 26 && pos < 30) header_byte = LOCAL_IP[31-(pos-26)*8 -: 8];
                    else if (pos >= 30) header_byte = dst_ip_v[31-(pos-30)*8 -: 8];
                end
            endcase
        end else if (kind_v == UDP) begin
            case (pos)
                34: header_byte = RBCP_PORT[15:8]; 35: header_byte = RBCP_PORT[7:0];
                36: header_byte = dst_port_v[15:8]; 37: header_byte = dst_port_v[7:0];
                38: header_byte = l4_length_v[15:8]; 39: header_byte = l4_length_v[7:0];
                default: header_byte = 8'd0;
            endcase
        end else begin
            case (pos)
                34: header_byte = TCP_PORT[15:8]; 35: header_byte = TCP_PORT[7:0];
                36: header_byte = dst_port_v[15:8]; 37: header_byte = dst_port_v[7:0];
                38: header_byte = seq_v[31:24]; 39: header_byte = seq_v[23:16];
                40: header_byte = seq_v[15:8];  41: header_byte = seq_v[7:0];
                42: header_byte = ack_v[31:24]; 43: header_byte = ack_v[23:16];
                44: header_byte = ack_v[15:8];  45: header_byte = ack_v[7:0];
                46: header_byte = {tcp_header_v[5:2], 4'b0}; 47: header_byte = flags_v;
                48: header_byte = window_bytes_v[15:8]; 49: header_byte = window_bytes_v[7:0];
                54: header_byte = flags_v[1] ? 8'd2 : ((sack_count_v != 2'd0) ? 8'd1 : 8'd0);
                55: header_byte = flags_v[1] ? 8'd4 : ((sack_count_v != 2'd0) ? 8'd1 : 8'd0);
                56: header_byte = flags_v[1] ? LOCAL_MSS[15:8] : ((sack_count_v != 2'd0) ? 8'd5 : 8'd0);
                57: header_byte = flags_v[1] ? LOCAL_MSS[7:0]  : ((sack_count_v == 2'd3) ? 8'd26 : ((sack_count_v == 2'd2) ? 8'd18 : ((sack_count_v == 2'd1) ? 8'd10 : 8'd0)));
                58: header_byte = flags_v[1] ? ((tcp_header_v >= 8'd28) ? 8'd1 : 8'd0) : ((sack_count_v != 2'd0) ? sack_l0_v[31:24] : 8'd0);
                59: header_byte = flags_v[1] ? ((tcp_header_v == 8'd32) ? 8'd3 : (sack_perm_v ? 8'd1 : 8'd3)) : ((sack_count_v != 2'd0) ? sack_l0_v[23:16] : 8'd0);
                60: header_byte = flags_v[1] ? ((tcp_header_v == 8'd32) ? 8'd3 : (sack_perm_v ? 8'd4 : 8'd3)) : ((sack_count_v != 2'd0) ? sack_l0_v[15:8]  : 8'd0);
                61: header_byte = flags_v[1] ? ((tcp_header_v == 8'd32) ? LOCAL_WINDOW_SHIFT[7:0] : (sack_perm_v ? 8'd2 : LOCAL_WINDOW_SHIFT[7:0])) : ((sack_count_v != 2'd0) ? sack_l0_v[7:0] : 8'd0);
                62: header_byte = flags_v[1] ? ((tcp_header_v == 8'd32) ? 8'd1 : 8'd0) : ((sack_count_v != 2'd0) ? sack_r0_v[31:24] : 8'd0);
                63: header_byte = flags_v[1] ? ((tcp_header_v == 8'd32) ? 8'd1 : 8'd0) : ((sack_count_v != 2'd0) ? sack_r0_v[23:16] : 8'd0);
                64: header_byte = flags_v[1] ? ((tcp_header_v == 8'd32) ? 8'd4 : 8'd0) : ((sack_count_v != 2'd0) ? sack_r0_v[15:8]  : 8'd0);
                65: header_byte = flags_v[1] ? ((tcp_header_v == 8'd32) ? 8'd2 : 8'd0) : ((sack_count_v != 2'd0) ? sack_r0_v[7:0]   : 8'd0);
                66: header_byte = (!flags_v[1] && (sack_count_v >= 2'd2)) ? sack_l1_v[31:24] : 8'd0;
                67: header_byte = (!flags_v[1] && (sack_count_v >= 2'd2)) ? sack_l1_v[23:16] : 8'd0;
                68: header_byte = (!flags_v[1] && (sack_count_v >= 2'd2)) ? sack_l1_v[15:8]  : 8'd0;
                69: header_byte = (!flags_v[1] && (sack_count_v >= 2'd2)) ? sack_l1_v[7:0]   : 8'd0;
                70: header_byte = (!flags_v[1] && (sack_count_v >= 2'd2)) ? sack_r1_v[31:24] : 8'd0;
                71: header_byte = (!flags_v[1] && (sack_count_v >= 2'd2)) ? sack_r1_v[23:16] : 8'd0;
                72: header_byte = (!flags_v[1] && (sack_count_v >= 2'd2)) ? sack_r1_v[15:8]  : 8'd0;
                73: header_byte = (!flags_v[1] && (sack_count_v >= 2'd2)) ? sack_r1_v[7:0]   : 8'd0;
                74: header_byte = (!flags_v[1] && (sack_count_v == 2'd3)) ? sack_l2_v[31:24] : 8'd0;
                75: header_byte = (!flags_v[1] && (sack_count_v == 2'd3)) ? sack_l2_v[23:16] : 8'd0;
                76: header_byte = (!flags_v[1] && (sack_count_v == 2'd3)) ? sack_l2_v[15:8]  : 8'd0;
                77: header_byte = (!flags_v[1] && (sack_count_v == 2'd3)) ? sack_l2_v[7:0]   : 8'd0;
                78: header_byte = (!flags_v[1] && (sack_count_v == 2'd3)) ? sack_r2_v[31:24] : 8'd0;
                79: header_byte = (!flags_v[1] && (sack_count_v == 2'd3)) ? sack_r2_v[23:16] : 8'd0;
                80: header_byte = (!flags_v[1] && (sack_count_v == 2'd3)) ? sack_r2_v[15:8]  : 8'd0;
                81: header_byte = (!flags_v[1] && (sack_count_v == 2'd3)) ? sack_r2_v[7:0]   : 8'd0;
                default: header_byte = 8'd0;
            endcase
        end
    end
    endfunction

    generate
        for (genvar hb = 0; hb < 96; hb = hb + 1) begin : header_template
            assign header[hb*8 +: 8] = header_byte(hb, kind, dst_mac, dst_ip, seq, ack,
                sack_l0, sack_r0, sack_l1, sack_r1, sack_l2, sack_r2,
                ip_id, ip_length, l4_length, dst_port, window_bytes, checksum_ip, tcp_header, flags,
                sack_perm, sack_count);
        end
    endgenerate

    wire frame_before = word_row < frame_length[FRAME_BITS-1:4];
    wire frame_boundary = (word_row == frame_length[FRAME_BITS-1:4]);
    wire header_before = (word_row < {{(FRAME_BITS-7){1'b0}}, payload_start[6:4]});
    wire header_boundary = (word_row == {{(FRAME_BITS-7){1'b0}}, payload_start[6:4]});

    wire [16:0] ip_length_id = {1'b0, ip_length} + {1'b0, ip_id};
    wire [16:0] ip_destination = {1'b0, dst_ip[31:16]} + {1'b0, dst_ip[15:0]};
    wire [17:0] ip_variable = {1'b0, ip_length_id} + {1'b0, ip_destination};
    localparam [18:0] IP_FIXED = 19'h4500 + 19'h4000 + 19'h4000 +
        {3'b0, LOCAL_IP[31:16]} + {3'b0, LOCAL_IP[15:0]};
    wire [18:0] ip_header_sum = {1'b0, ip_variable} + IP_FIXED + ((kind == UDP) ? 19'd17 : 19'd6);

    always @* begin
        built_word = 128'd0;
        built_mask = 16'd0;
        if (kind == UDP) begin
            built_mask[index[3:0]] = 1'b1;
            built_word[index[3:0]*8 +: 8] = (index < {{(FRAME_BITS-6){1'b0}}, 6'd42}) ?
                header_word[index[3:0]*8 +: 8] : udp_read_data;
        end else begin
            for (integer b = 0; b < 16; b = b + 1) begin
                if (frame_before || (frame_boundary && (b < frame_length[3:0]))) begin
                    built_mask[b] = 1'b1;
                    built_word[b*8 +: 8] = ((kind == ARP) || header_before || (header_boundary && (b < payload_start[3:0]))) ?
                        header_word[b*8 +: 8] : aligned_payload[b*8 +: 8];
                end
            end
        end
    end

    wire [15:0] l4_word[0:7];
    wire [16:0] l4_pair[0:3];
    wire [17:0] l4_quad[0:1];
    wire [18:0] beat_l4 = {1'b0, l4_quad[0]} + {1'b0, l4_quad[1]};
    generate
        for (genvar w = 0; w < 8; w = w + 1) begin : checksum_words
            wire l4_region = (word_row > 2) || ((word_row == 2) && (w >= 1));
            wire l4_hi = (kind == TCP) && built_mask[2*w] && l4_region;
            wire l4_lo = (kind == TCP) && built_mask[2*w+1] && l4_region;
            assign l4_word[w] = {l4_hi ? built_word[(2*w)*8 +: 8] : 8'd0,
                                 l4_lo ? built_word[(2*w+1)*8 +: 8] : 8'd0};
        end
        for (genvar w = 0; w < 4; w = w + 1) begin : checksum_pairs
            assign l4_pair[w] = {1'b0, l4_word[2*w]} + {1'b0, l4_word[2*w+1]};
        end
        for (genvar w = 0; w < 2; w = w + 1) begin : checksum_quads
            assign l4_quad[w] = {1'b0, registered_pair[2*w]} + {1'b0, registered_pair[2*w+1]};
        end
    endgenerate

    wire [16:0] pseudo_src = {1'b0, LOCAL_IP[31:16]} + {1'b0, LOCAL_IP[15:0]};
    wire [16:0] pseudo_dst = {1'b0, dst_ip[31:16]} + {1'b0, dst_ip[15:0]};
    wire [17:0] pseudo_addresses = {1'b0, pseudo_src} + {1'b0, pseudo_dst};

    always @(posedge clk) begin
        write_en <= 16'd0;
        frame_start <= 1'b0;
        published <= 1'b0;
        pairs_valid <= 1'b0;
        if (frame_start && (kind == TCP) && !rst) begin
            if (flush) begin
                cancelled_count <= cancelled_count + 1'b1;
            end else begin
                published <= 1'b1;
                published_kind <= TCP;
            end
        end
        partial_valid <= pairs_valid;
        if (pairs_valid) partial_l4 <= beat_l4;
        if (partial_valid) sum_l4 <= sum_l4 + {13'd0, partial_l4};

        if (rst) begin
            published_kind <= TCP;
            cancelled_count <= 32'd0;
            state <= B_IDLE;
            write_en <= 16'd0;
            frame_start <= 1'b0;
            published <= 1'b0;
            pairs_valid <= 1'b0;
            partial_valid <= 1'b0;
            partial_l4 <= 19'd0;
            sum_l4 <= 32'd0;
            for (integer q = 0; q < 4; q = q + 1) store_read_row_q[q] <= {ROW_BITS{1'b0}};
            start_row3 <= {ROW_BITS{1'b0}};
            next_row <= {ROW_BITS{1'b0}};
            was_busy <= 1'b0;
            payload_rot <= 4'd0;
            prev_row <= 128'd0;
            write_addr <= {FRAME_BITS{1'b0}};
            write_data <= 128'd0;
            frame_length <= {FRAME_BITS{1'b0}};
            next_ip_id <= 16'd0;
            ip_id <= 16'd0;
            kind <= TCP;
            dst_mac <= 48'd0;
            dst_ip <= 32'd0;
            seq <= 32'd0;
            ack <= 32'd0;
            sack_l0 <= 32'd0;
            sack_r0 <= 32'd0;
            sack_l1 <= 32'd0;
            sack_r1 <= 32'd0;
            sack_l2 <= 32'd0;
            sack_r2 <= 32'd0;
            dst_port <= 16'd0;
            window_bytes <= 16'd0;
            payload_bytes <= 16'd0;
            flags <= 8'd0;
            tcp_header <= 8'd20;
            sack_perm <= 1'b0;
            sack_count <= 2'd0;
            payload_start <= 7'd54;
            ip_length <= 16'd0;
            l4_length <= 16'd0;
            index <= {FRAME_BITS{1'b0}};
            checksum_ip <= 16'd0;
            for (integer p = 0; p < 4; p = p + 1) registered_pair[p] <= 17'd0;
        end else if (cancel_owned) begin
            state <= B_IDLE;
            write_en <= 16'd0;
            frame_start <= 1'b0;
            published <= 1'b0;
            pairs_valid <= 1'b0;
            partial_valid <= 1'b0;
            was_busy <= 1'b0;
            cancelled_count <= cancelled_count + 1'b1;
        end else case (state)
            B_IDLE: if (descriptor_valid && descriptor_ready) begin
                kind <= descriptor_kind;
                dst_mac <= descriptor_mac;
                ip_id <= next_ip_id;
                if (descriptor_kind != ARP) next_ip_id <= next_ip_id + 1'b1;
                dst_ip <= descriptor_ip;
                seq <= descriptor_seq;
                ack <= descriptor_ack;
                sack_l0 <= descriptor_sack_l0;
                sack_r0 <= descriptor_sack_r0;
                sack_l1 <= descriptor_sack_l1;
                sack_r1 <= descriptor_sack_r1;
                sack_l2 <= descriptor_sack_l2;
                sack_r2 <= descriptor_sack_r2;
                dst_port <= descriptor_port;
                window_bytes <= descriptor_window;
                payload_bytes <= descriptor_payload;
                flags <= descriptor_flags;
                tcp_header <= descriptor_tcp_header;
                sack_perm <= descriptor_sack_perm;
                sack_count <= descriptor_sack_count;
                payload_start <= 7'd34 + descriptor_tcp_header[6:0];
                frame_length <= (descriptor_kind == ARP) ? {{(FRAME_BITS-6){1'b0}}, 6'd42} :
                                (descriptor_kind == UDP) ? ({{(FRAME_BITS-6){1'b0}}, 6'd42} + descriptor_payload[FRAME_BITS-1:0]) :
                                ({{(FRAME_BITS-6){1'b0}}, 6'd34} + {{(FRAME_BITS-8){1'b0}}, descriptor_tcp_header} + descriptor_payload[FRAME_BITS-1:0]);
                ip_length <= (descriptor_kind == UDP) ? (16'd28 + descriptor_payload) :
                             (16'd20 + {8'd0, descriptor_tcp_header} + descriptor_payload);
                l4_length <= (descriptor_kind == UDP) ? (16'd8 + descriptor_payload) :
                             ({8'd0, descriptor_tcp_header} + descriptor_payload);
                payload_rot <= idle_base0[3:0];
                start_row3 <= idle_row3;
                // store_read_row_bus combinationally drove descriptor_idle_row3_bus on this edge; advance to idle_row3 + 1 for B_SETUP!
                for (integer q = 0; q < 4; q = q + 1) store_read_row_q[q] <= idle_row3 + 1'b1;
                next_row <= idle_row3 + 2'd2;
                was_busy <= 1'b0;
                state <= B_SETUP;
            end
            B_SETUP: begin
                if (frame_busy) begin
                    was_busy <= 1'b1;
                    for (integer q = 0; q < 4; q = q + 1) store_read_row_q[q] <= start_row3;
                    next_row <= start_row3 + 1'b1;
                end else begin
                    was_busy <= 1'b0;
                    checksum_ip <= ~fold({13'd0, ip_header_sum});
                    sum_l4 <= {14'd0, pseudo_addresses} + {16'd0, l4_length} + 32'd6;
                    if (kind == TCP) begin
                        write_en <= 16'hffff;
                        write_addr <= {FRAME_BITS{1'b0}};
                        write_data <= header[127:0];
                        if (was_busy) begin
                            for (integer q = 0; q < 4; q = q + 1) store_read_row_q[q] <= start_row3 + 1'b1;
                            next_row <= start_row3 + 2'd2;
                            state <= B_REQ1;
                        end else begin
                            // Steady-state fast path: mem[idle_row3] lands in DOA_REG on this edge; jump directly to B_WORD(32)!
                            for (integer q = 0; q < 4; q = q + 1) store_read_row_q[q] <= next_row;
                            next_row <= next_row + 1'b1;
                            index <= {{(FRAME_BITS-6){1'b0}}, 6'd32};
                            state <= B_WORD;
                        end
                    end else begin
                        index <= {FRAME_BITS{1'b0}};
                        state <= (kind == UDP) ? B_UDP : B_WORD;
                    end
                end
            end
            B_REQ1: begin
                write_en <= 16'hffff;
                write_addr <= {{(FRAME_BITS-5){1'b0}}, 5'd16};
                write_data <= header[255:128];
                for (integer q = 0; q < 4; q = q + 1) store_read_row_q[q] <= next_row;
                next_row <= next_row + 1'b1;
                index <= {{(FRAME_BITS-6){1'b0}}, 6'd32};
                state <= B_WORD;
            end
            B_WORD: begin
                write_en <= built_mask;
                write_addr <= beat_addr;
                write_data <= built_word;
                if (kind == TCP) begin
                    prev_row <= store_read_data;
                    for (integer p = 0; p < 4; p = p + 1) registered_pair[p] <= l4_pair[p];
                    pairs_valid <= 1'b1;
                end
                if ({1'b0, index} + {{(FRAME_BITS-4){1'b0}}, 5'd16} >= {1'b0, frame_length}) begin
                    state <= (kind == ARP) ? B_START : B_DRAIN;
                end else begin
                    index <= index + {{(FRAME_BITS-4){1'b0}}, 5'd16};
                    if (kind == TCP) begin
                        for (integer q = 0; q < 4; q = q + 1) store_read_row_q[q] <= next_row;
                        next_row <= next_row + 1'b1;
                    end
                end
            end
            B_UDP: begin
                write_en <= built_mask;
                write_addr <= beat_addr;
                write_data <= built_word;
                if (index + 1'b1 >= frame_length) state <= B_START;
                else index <= index + 1'b1;
            end
            B_DRAIN: begin
                if (kind == TCP) begin
                    // Backfill Row 16 (bytes 16..31 carrying pre-folded checksum_ip in bytes 24..25) with zero extra cycles!
                    write_en <= 16'hffff;
                    write_addr <= {{(FRAME_BITS-5){1'b0}}, 5'd16};
                    write_data <= header[255:128];
                end
                state <= B_LAST_SUM;
            end
            B_LAST_SUM: state <= B_SUM;
            B_SUM: begin
                write_en <= 16'h000c;
                write_addr <= {{(FRAME_BITS-6){1'b0}}, 6'd48};
                write_data <= 128'd0;
                write_data[23:16] <= final_tcp_checksum[15:8];
                write_data[31:24] <= final_tcp_checksum[7:0];
                frame_start <= 1'b1;
                state <= B_IDLE;
            end
            B_START: begin
                frame_start <= 1'b1;
                state <= B_PUBLISH;
            end
            B_PUBLISH: begin
                published <= 1'b1;
                published_kind <= kind;
                state <= B_IDLE;
            end
            default: state <= B_IDLE;
        endcase
    end
endmodule
