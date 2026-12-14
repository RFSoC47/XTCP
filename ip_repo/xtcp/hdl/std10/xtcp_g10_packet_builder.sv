// XTCP independent packet builder with FF-pipelined aligned-row TX store gearbox.
// BRAM outputs from xtcp_g10_tx_store are captured directly into prev_row/curr_row
// registers before the constant per-packet byte rotation and L4 checksum tree.
module xtcp_g10_packet_builder #(
    parameter [47:0] LOCAL_MAC = 48'h025100030001,
    parameter [31:0] LOCAL_IP = 32'hc0a80a0a,
    parameter [15:0] TCP_PORT = 16'd24, RBCP_PORT = 16'd4660,
    parameter integer LOCAL_WINDOW_SHIFT = 0,
    parameter integer TX_ADDR_BITS = 18,
    parameter integer ENABLE_DIAGNOSTICS = 0
)(
    input wire clk, rst, flush,
    input wire descriptor_valid,
    output wire descriptor_ready,
    input wire [1:0] descriptor_kind,
    input wire [47:0] descriptor_mac,
    input wire [31:0] descriptor_ip, descriptor_seq, descriptor_ack, descriptor_offset,
    input wire [15:0] descriptor_port, descriptor_window, descriptor_payload,
    input wire [7:0] descriptor_flags, descriptor_tcp_header,
    output reg [TX_ADDR_BITS-5:0] store_read_row,
    input wire [127:0] store_read_data,
    output wire [8:0] udp_read_addr,
    input wire [7:0] udp_read_data,
    output reg [15:0] write_en,
    output reg [10:0] write_addr,
    output reg [127:0] write_data,
    output reg frame_start,
    output reg [11:0] frame_length,
    input wire frame_busy,
    output reg published,
    output wire [1:0] frame_kind,
    output reg [1:0] published_kind,
    output reg [31:0] cancelled_count
);
    localparam TCP=0, ARP=1, UDP=2;
    localparam B_IDLE=0, B_SETUP=1, B_REQ0=2, B_REQ1=3, B_REQ2=4, B_WORD=5,
               B_UDP=6, B_DRAIN=7, B_SUM=8, B_IP=9, B_TCP=10, B_START=11, B_PUBLISH=12;
    localparam integer ROW_BITS = TX_ADDR_BITS - 4;

    reg [3:0] state;
    reg [1:0] kind;
    reg [47:0] dst_mac;
    reg [31:0] dst_ip, seq, ack, stream_offset;
    reg [15:0] dst_port, window_bytes, payload_bytes, ip_length, l4_length;
    reg [7:0] flags, tcp_header;
    reg [15:0] next_ip_id, ip_id;
    reg [10:0] payload_start, index;

    reg [ROW_BITS-1:0] next_row;
    reg [3:0] payload_rot;
    reg [127:0] prev_row, curr_row;
    wire [TX_ADDR_BITS-1:0] base_addr0 = stream_offset[TX_ADDR_BITS-1:0] - {{(TX_ADDR_BITS-11){1'b0}}, payload_start};
    wire [255:0] shifted_rows = {curr_row, prev_row} >> {payload_rot, 3'b000};
    wire [127:0] aligned_payload = shifted_rows[127:0];

    wire [511:0] header;
    reg [127:0] built_word;
    reg [15:0] built_mask;
    wire [10:0] beat_addr = {index[10:4], 4'b0};
    wire [127:0] header_word = header[index[5:4]*128 +: 128];
    reg [31:0] sum_ip, sum_l4;
    reg [18:0] partial_l4;
    reg partial_valid;
    reg [15:0] checksum_ip, checksum_l4;

    assign descriptor_ready = (state == B_IDLE) && !(flush && (descriptor_kind == TCP));
    assign frame_kind = kind;
    wire cancel_owned = flush && (state != B_IDLE) && (kind == TCP);
    assign udp_read_addr = (index >= 11'd42) ? (index[8:0] - 9'd42) : 9'd0;

    function automatic [15:0] fold(input [31:0] v);
        reg [16:0] t;
        begin
            t = {1'b0, v[15:0]} + {1'b0, v[31:16]};
            fold = t[15:0] + t[16];
        end
    endfunction

    function automatic [7:0] header_byte(
        input integer pos,
        input [1:0] kind_v,
        input [47:0] dst_mac_v,
        input [31:0] dst_ip_v, seq_v, ack_v,
        input [15:0] ip_id_v, ip_length_v, l4_length_v, dst_port_v, window_bytes_v,
        input [7:0] tcp_header_v, flags_v);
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
                18: header_byte = ip_id_v[15:8]; 19: header_byte = ip_id_v[7:0];
                20: header_byte = 8'h40; 22: header_byte = 8'd64;
                23: header_byte = (kind_v == TCP) ? 8'd6 : 8'd17;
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
                40: header_byte = seq_v[15:8]; 41: header_byte = seq_v[7:0];
                42: header_byte = ack_v[31:24]; 43: header_byte = ack_v[23:16];
                44: header_byte = ack_v[15:8]; 45: header_byte = ack_v[7:0];
                46: header_byte = {tcp_header_v[5:2], 4'b0}; 47: header_byte = flags_v;
                48: header_byte = window_bytes_v[15:8]; 49: header_byte = window_bytes_v[7:0];
                54: header_byte = 8'd2; 55: header_byte = 8'd4; 56: header_byte = 8'h05; 57: header_byte = 8'hb4;
                58: header_byte = 8'd1; 59: header_byte = 8'd3; 60: header_byte = 8'd3; 61: header_byte = LOCAL_WINDOW_SHIFT[7:0];
                default: header_byte = 8'd0;
            endcase
        end
    end
    endfunction

    generate
        for (genvar hb = 0; hb < 64; hb = hb + 1) begin : header_template
            assign header[hb*8 +: 8] = header_byte(hb, kind, dst_mac, dst_ip, seq, ack,
                ip_id, ip_length, l4_length, dst_port, window_bytes, tcp_header, flags);
        end
    endgenerate

    wire [7:0] word_row = {1'b0, index[10:4]};
    wire frame_before = word_row < frame_length[11:4];
    wire frame_boundary = word_row == frame_length[11:4];
    wire header_before = index[10:4] < payload_start[10:4];
    wire header_boundary = index[10:4] == payload_start[10:4];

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
            built_word[index[3:0]*8 +: 8] = (index < 11'd42) ? header_word[index[3:0]*8 +: 8] : udp_read_data;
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
            wire l4_region = (beat_addr[10:4] > 7'd2) || ((beat_addr[10:4] == 7'd2) && (w >= 1));
            wire l4_hi = (kind == TCP) && built_mask[2*w] && l4_region;
            wire l4_lo = (kind == TCP) && built_mask[2*w+1] && l4_region;
            assign l4_word[w] = {l4_hi ? built_word[(2*w)*8 +: 8] : 8'd0,
                                 l4_lo ? built_word[(2*w+1)*8 +: 8] : 8'd0};
        end
        for (genvar w = 0; w < 4; w = w + 1) begin : checksum_pairs
            assign l4_pair[w] = {1'b0, l4_word[2*w]} + {1'b0, l4_word[2*w+1]};
        end
        for (genvar w = 0; w < 2; w = w + 1) begin : checksum_quads
            assign l4_quad[w] = {1'b0, l4_pair[2*w]} + {1'b0, l4_pair[2*w+1]};
        end
    endgenerate

    wire [16:0] pseudo_src = {1'b0, LOCAL_IP[31:16]} + {1'b0, LOCAL_IP[15:0]};
    wire [16:0] pseudo_dst = {1'b0, dst_ip[31:16]} + {1'b0, dst_ip[15:0]};
    wire [17:0] pseudo_addresses = {1'b0, pseudo_src} + {1'b0, pseudo_dst};

    always @(posedge clk) begin
        write_en <= 16'd0;
        frame_start <= 1'b0;
        published <= 1'b0;
        partial_valid <= 1'b0;
        if (partial_valid)
            sum_l4 <= sum_l4 + {13'd0, partial_l4};
        if (rst) begin
            published_kind <= TCP;
            cancelled_count <= 32'd0;
            state <= B_IDLE;
            write_en <= 16'd0;
            frame_start <= 1'b0;
            published <= 1'b0;
            partial_valid <= 1'b0;
            partial_l4 <= 19'd0;
            sum_ip <= 32'd0;
            sum_l4 <= 32'd0;
            store_read_row <= {ROW_BITS{1'b0}};
            next_row <= {ROW_BITS{1'b0}};
            payload_rot <= 4'd0;
            prev_row <= 128'd0;
            curr_row <= 128'd0;
            write_addr <= 11'd0;
            write_data <= 128'd0;
            frame_length <= 12'd0;
            next_ip_id <= 16'd0;
            ip_id <= 16'd0;
            kind <= TCP;
            dst_mac <= 48'd0;
            dst_ip <= 32'd0;
            seq <= 32'd0;
            ack <= 32'd0;
            stream_offset <= 32'd0;
            dst_port <= 16'd0;
            window_bytes <= 16'd0;
            payload_bytes <= 16'd0;
            flags <= 8'd0;
            tcp_header <= 8'd20;
            payload_start <= 11'd54;
            ip_length <= 16'd0;
            l4_length <= 16'd0;
            index <= 11'd0;
            checksum_ip <= 16'd0;
            checksum_l4 <= 16'd0;
        end else if (cancel_owned) begin
            state <= B_IDLE;
            write_en <= 16'd0;
            frame_start <= 1'b0;
            published <= 1'b0;
            partial_valid <= 1'b0;
            if (ENABLE_DIAGNOSTICS != 0)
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
                stream_offset <= descriptor_offset;
                dst_port <= descriptor_port;
                window_bytes <= descriptor_window;
                payload_bytes <= descriptor_payload;
                flags <= descriptor_flags;
                tcp_header <= descriptor_tcp_header;
                payload_start <= 11'd34 + {3'd0, descriptor_tcp_header};
                frame_length <= (descriptor_kind == ARP) ? 12'd42 :
                                (descriptor_kind == UDP) ? (12'd42 + descriptor_payload[11:0]) :
                                (12'd34 + {4'd0, descriptor_tcp_header} + descriptor_payload[11:0]);
                ip_length <= (descriptor_kind == UDP) ? (16'd28 + descriptor_payload) :
                             (16'd20 + {8'd0, descriptor_tcp_header} + descriptor_payload);
                l4_length <= (descriptor_kind == UDP) ? (16'd8 + descriptor_payload) :
                             ({8'd0, descriptor_tcp_header} + descriptor_payload);
                state <= B_SETUP;
            end
            B_SETUP: if (!frame_busy) begin
                sum_ip <= {13'd0, ip_header_sum};
                sum_l4 <= {14'd0, pseudo_addresses} + {16'd0, l4_length} + 32'd6;
                index <= 11'd0;
                payload_rot <= base_addr0[3:0];
                store_read_row <= base_addr0[TX_ADDR_BITS-1:4];
                next_row <= base_addr0[TX_ADDR_BITS-1:4] + 1'b1;
                state <= (kind == UDP) ? B_REQ0 :
                         ((kind == ARP) || (payload_bytes == 16'd0)) ? B_WORD : B_REQ0;
            end
            B_REQ0: begin
                if (kind == UDP) begin
                    state <= B_UDP;
                end else begin
                    store_read_row <= next_row;
                    next_row <= next_row + 1'b1;
                    state <= B_REQ1;
                end
            end
            B_REQ1: begin
                prev_row <= store_read_data;
                store_read_row <= next_row;
                next_row <= next_row + 1'b1;
                state <= B_REQ2;
            end
            B_REQ2: begin
                curr_row <= store_read_data;
                store_read_row <= next_row;
                next_row <= next_row + 1'b1;
                state <= B_WORD;
            end
            B_WORD: begin
                write_en <= built_mask;
                write_addr <= beat_addr;
                write_data <= built_word;
                partial_l4 <= beat_l4;
                partial_valid <= 1'b1;
                if ({1'b0, index} + 12'd16 >= frame_length) begin
                    state <= B_DRAIN;
                end else begin
                    index <= index + 11'd16;
                    prev_row <= curr_row;
                    curr_row <= store_read_data;
                    store_read_row <= next_row;
                    next_row <= next_row + 1'b1;
                end
            end
            B_UDP: begin
                write_en <= built_mask;
                write_addr <= beat_addr;
                write_data <= built_word;
                partial_l4 <= 19'd0;
                partial_valid <= 1'b1;
                if ({1'b0, index} + 12'd1 >= frame_length) state <= B_DRAIN;
                else index <= index + 11'd1;
            end
            B_DRAIN: state <= B_SUM;
            B_SUM: begin
                checksum_ip <= ~fold(sum_ip);
                checksum_l4 <= ~fold(sum_l4);
                state <= (kind == ARP) ? B_START : B_IP;
            end
            B_IP: begin
                write_en <= 16'h0300;
                write_addr <= 11'd16;
                write_data <= 128'd0;
                write_data[71:64] <= checksum_ip[15:8];
                write_data[79:72] <= checksum_ip[7:0];
                state <= (kind == TCP) ? B_TCP : B_START;
            end
            B_TCP: begin
                write_en <= 16'h000c;
                write_addr <= 11'd48;
                write_data <= 128'd0;
                write_data[23:16] <= checksum_l4[15:8];
                write_data[31:24] <= checksum_l4[7:0];
                state <= B_START;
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
