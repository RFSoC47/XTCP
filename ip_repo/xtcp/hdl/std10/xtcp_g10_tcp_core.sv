module xtcp_g10_tcp_core #(
    parameter [47:0] LOCAL_MAC = 48'h025100030001,
    parameter [31:0] LOCAL_IP = 32'hc0a80a0a,
    parameter [15:0] TCP_PORT = 16'd24, RBCP_PORT = 16'd4660,
    parameter integer TICK_CYCLES = 156250,
    parameter [31:0] ISN_BASE = 32'h52440000,
    parameter integer RX_ADDR_BITS = 18,
    parameter integer TX_ADDR_BITS = 18,
    parameter integer RX_FRAME_WORD_BITS = 13,
    parameter integer ACK_POLICY_DEFAULT = 1,
    parameter integer REORDER_DEFAULT = 1,
    parameter integer RECOVERY_EXIT_DEFAULT = 1,
    parameter integer LOSS_GUARD_DEFAULT = 4,
    parameter integer REORDER_SLOT_BITS = 6,
    parameter integer ENABLE_DIAGNOSTICS = 0,
    parameter integer RX_WINDOW_CAP = (1 << RX_ADDR_BITS) - 16,
    parameter [31:0] INITIAL_STREAM_OFFSET = 0
)(
    input wire XGMII_CLOCK, RSTs,
    input wire [63:0] XGMII_RXD,
    input wire [7:0] XGMII_RXC,
    output wire [63:0] XGMII_TXD,
    output wire [7:0] XGMII_TXC,
    output wire APP_RESET_OUT,
    output wire RBCP_ACT,
    output wire [31:0] RBCP_ADDR,
    output wire RBCP_WE, RBCP_RE,
    output wire [7:0] RBCP_WD,
    input wire RBCP_ACK,
    input wire [7:0] RBCP_RD,
    input wire USER_SESSION_OPEN_REQ,
    output wire USER_SESSION_ESTABLISHED, USER_SESSION_CLOSE_REQ,
    input wire USER_SESSION_CLOSE_ACK,
    input wire [63:0] USER_TX_D,
    input wire [3:0] USER_TX_B,
    output wire USER_TX_AFULL,
    input wire [RX_ADDR_BITS-1:0] USER_RX_SIZE, USER_RX_RADR,
    output wire USER_RX_CLR_ENB,
    input wire USER_RX_CLR_REQ,
    (* keep = "true", max_fanout = 16 *) output reg [RX_ADDR_BITS-1:0] USER_RX_WADR,
    output reg [7:0] USER_RX_WENB,
    output reg [63:0] USER_RX_WDAT
);
    wire clk = XGMII_CLOCK, rst = RSTs;
    assign APP_RESET_OUT = rst;

    function automatic seq_lt(input [31:0] a, b);
        seq_lt = $signed(a - b) < 0;
    endfunction
    function automatic seq_le(input [31:0] a, b);
        seq_le = $signed(a - b) <= 0;
    endfunction
    function automatic [31:0] min32(input [31:0] a, b);
        min32 = (a < b) ? a : b;
    endfunction

    wire [63:0] mac_rx_data, mac_tx_data;
    wire [7:0] mac_rx_keep, mac_tx_keep;
    wire mac_rx_valid, mac_rx_last, mac_rx_bad, mac_tx_valid, mac_tx_last, mac_tx_ready;
    wire mac_underflow;
    axis_xgmii_rx_64 mac_rx(
        .clk(clk), .rst(rst), .xgmii_rxd(XGMII_RXD), .xgmii_rxc(XGMII_RXC),
        .m_axis_tdata(mac_rx_data), .m_axis_tkeep(mac_rx_keep), .m_axis_tvalid(mac_rx_valid),
        .m_axis_tlast(mac_rx_last), .m_axis_tuser(mac_rx_bad), .ptp_ts(96'd0),
        .cfg_rx_enable(1'b1), .start_packet(), .error_bad_frame(), .error_bad_fcs()
    );
    axis_xgmii_tx_64 mac_tx(
        .clk(clk), .rst(rst), .s_axis_tdata(mac_tx_data), .s_axis_tkeep(mac_tx_keep),
        .s_axis_tvalid(mac_tx_valid), .s_axis_tready(mac_tx_ready), .s_axis_tlast(mac_tx_last),
        .s_axis_tuser(1'b0), .xgmii_txd(XGMII_TXD), .xgmii_txc(XGMII_TXC), .ptp_ts(96'd0),
        .m_axis_ptp_ts(), .m_axis_ptp_ts_tag(), .m_axis_ptp_ts_valid(), .cfg_ifg(8'd12),
        .cfg_tx_enable(1'b1), .start_packet(), .error_underflow(mac_underflow)
    );

    wire rx_available;
    wire [11:0] rx_length;
    reg rx_pop;
    reg [10:0] rx_read_addr;
    localparam BG_IDLE=0, BG_REQUEST=1, BG_COPY=2, BG_COMMIT=3, BG_POP_WAIT=4;
    reg [2:0] bg_state;
    reg [10:0] bg_read_addr, bg_write_addr;
    reg [15:0] bg_left;
    wire bg_active = (bg_state != BG_IDLE);
    wire [63:0] rx_word;
    wire [127:0] rx_aligned128;
    wire [47:0] rx_src_mac;
    wire [31:0] rx_src_ip, rx_seg_seq, rx_seg_ack, rx_hdr46_49;
    wire [15:0] rx_ip_length, rx_src_port, rx_ip_id;
    wire rx_is_arp_req, rx_is_ipv4_dst, rx_ipv4_hdr_ok, rx_is_tcp_port, rx_is_rbcp_port;
    wire rx_ip_valid, rx_l4_valid;
    wire [31:0] rx_frames, rx_bad_frames, rx_dropped;
    reg rx_diagnostic_clear;
    wire [31:0] rx_full_drops, rx_format_drops;
    wire [6:0] rx_queue_used, rx_queue_highwater;
    wire [RX_FRAME_WORD_BITS:0] rx_words_highwater;
    wire [13:0] rx_words_hw14 = 14'd0 | rx_words_highwater;
    wire rx_full_start;
    reg [31:0] rx_first_full_context;

    xtcp_g10_frame_rx #(
        .SLOT_BITS(6),
        .DATA_WORD_BITS(RX_FRAME_WORD_BITS),
        .LOCAL_MAC(LOCAL_MAC),
        .LOCAL_IP(LOCAL_IP),
        .TCP_PORT(TCP_PORT),
        .RBCP_PORT(RBCP_PORT),
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) packets (
        .clk(clk), .rst(rst), .clear_statistics(rx_diagnostic_clear),
        .s_data(mac_rx_data), .s_keep(mac_rx_keep),
        .s_valid(mac_rx_valid), .s_last(mac_rx_last), .s_bad(mac_rx_bad),
        .available(rx_available), .frame_length(rx_length), .pop(rx_pop),
        .read_addr(bg_active ? bg_read_addr : rx_read_addr),
        .read_data(rx_word), .read_aligned128(rx_aligned128),
        .frame_src_mac(rx_src_mac), .frame_src_ip(rx_src_ip),
        .frame_ip_length(rx_ip_length), .frame_src_port(rx_src_port),
        .frame_seg_seq(rx_seg_seq), .frame_seg_ack(rx_seg_ack),
        .frame_hdr46_49(rx_hdr46_49),
        .frame_is_arp_req(rx_is_arp_req), .frame_is_ipv4_dst(rx_is_ipv4_dst),
        .frame_ipv4_hdr_ok(rx_ipv4_hdr_ok), .frame_is_tcp_port(rx_is_tcp_port),
        .frame_is_rbcp_port(rx_is_rbcp_port), .frame_ip_id(rx_ip_id),
        .frame_ip_valid(rx_ip_valid), .frame_l4_valid(rx_l4_valid),
        .frames(rx_frames), .bad_frames(rx_bad_frames), .dropped(rx_dropped),
        .full_drops(rx_full_drops), .format_drops(rx_format_drops),
        .queue_used(rx_queue_used), .queue_highwater(rx_queue_highwater),
        .words_highwater(rx_words_highwater), .full_start(rx_full_start)
    );

    wire [15:0] tx_write_en;
    wire tx_start;
    wire [1:0] tx_frame_kind, builder_published_kind;
    wire [31:0] builder_cancelled, queued_tcp_cancelled;
    reg tx_flush;
    wire [10:0] tx_write_addr;
    wire [127:0] tx_write_data;
    wire [11:0] tx_length;
    wire tx_busy, tx_done;
    xtcp_g10_frame_tx transmitter(
        .clk(clk), .rst(rst), .flush(tx_flush), .write_en(tx_write_en), .write_addr(tx_write_addr),
        .write_data(tx_write_data), .start(tx_start), .length(tx_length), .frame_kind(tx_frame_kind),
        .cancelled_count(queued_tcp_cancelled), .busy(tx_busy), .done(tx_done),
        .m_data(mac_tx_data), .m_keep(mac_tx_keep), .m_valid(mac_tx_valid),
        .m_last(mac_tx_last), .m_ready(mac_tx_ready)
    );

    localparam LISTEN=0, SYN_RCVD=1, ESTABLISHED=2, CLOSE_WAIT=3, LAST_ACK=4;
    reg [2:0] tcp_state;
    assign USER_SESSION_ESTABLISHED = (tcp_state >= ESTABLISHED);
    assign USER_SESSION_CLOSE_REQ = (tcp_state == CLOSE_WAIT) || (tcp_state == LAST_ACK);
    assign USER_RX_CLR_ENB = (tcp_state == LISTEN) || (tcp_state == SYN_RCVD);

    wire [31:0] tx_written, tx_overflows;
    reg [31:0] tx_acked;
    localparam [31:0] TX_FLIGHT_CAP = (32'd1 << TX_ADDR_BITS) - 32'd256;
    wire [TX_ADDR_BITS-5:0] store_read_row;
    wire [127:0] store_word;
    xtcp_g10_tx_store #(
        .ADDR_BITS(TX_ADDR_BITS),
        .INITIAL_OFFSET(INITIAL_STREAM_OFFSET),
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) retained (
        .clk(clk), .clear(rst || (tcp_state < ESTABLISHED)),
        .enabled(USER_SESSION_ESTABLISHED), .data(USER_TX_D), .bytes(USER_TX_B),
        .acknowledged(tx_acked), .written(tx_written), .afull(USER_TX_AFULL),
        .read_row(store_read_row), .read_data(store_word), .overflow_count(tx_overflows)
    );

    reg [31:0] tick_count, ms_now;
    always @(posedge clk) begin
        if (rst) begin
            tick_count <= 32'd0;
            ms_now <= 32'd0;
        end else if (tick_count == TICK_CYCLES - 1) begin
            tick_count <= 32'd0;
            ms_now <= ms_now + 1'b1;
        end else begin
            tick_count <= tick_count + 1'b1;
        end
    end
    wire [31:0] next_isn = ISN_BASE + {ms_now[23:0], 8'd0};

    reg [31:0] data_base, snd_una, snd_nxt, rcv_nxt, irs, fin_seq;
    reg [31:0] snd_wl1, snd_wl2;
    reg [47:0] peer_mac;
    reg [31:0] peer_ip;
    reg [15:0] peer_port, peer_window_raw, peer_mss;
    reg [31:0] peer_window;
    reg [3:0] peer_window_shift;
    reg window_scale_enabled;
    reg [31:0] cwnd, ssthresh, ca_credit;
    reg [2:0] dup_acks;
    reg in_recovery, partial_seen;
    reg recovery_exit_policy, burst_active;
    reg reorder_enable;
    reg [7:0] loss_guard_units;
    reg guard_clear_statistics;
    reg [639:0] guard_snapshot;
    reg [255:0] ownership_snapshot;

    reg rto_active;
    reg [31:0] rto_cursor, rto_replays;
    reg [31:0] burst_budget, recovery_exits, burst_wait_cycles;
    reg [31:0] recover_end;
    reg recovery_boundary_passed;

    reg [3:0] retries;
    reg [15:0] rto_ms, persist_ms;
    reg [31:0] retry_stamp, persist_stamp;
    reg [31:0] srtt8, rttvar4, rtt_start, rtt_end_seq;
    reg rtt_active, rtt_valid;
    reg [7:0] app_quiet;
    reg need_ack, need_syn, need_retx;
    reg ack_coalesce;
    reg ack_policy;
    reg [9:0] ack_delay_count;
    localparam [9:0] ACK_DELAY_CLOCKS = 625;
    reg [1:0] ack_segments;
    reg [15:0] last_advertised_window;
    reg [31:0] last_advertised_right;

    // Opt-1D Family #2: committed_wadr tracks the exact application write boundary
    // corresponding to rcv_nxt (replacing USER_RX_WADR - delivery_committed_pending),
    // and receive_window_q breaks the 25-level cross-module carry chain.
    localparam integer LOCAL_WINDOW_SHIFT = (RX_ADDR_BITS > 16) ? (RX_ADDR_BITS - 16) : 0;
    localparam [31:0] UNSCALED_RX_CAP = (RX_WINDOW_CAP < 65520) ? RX_WINDOW_CAP : 65520;
    wire [3:0] own_window_shift = window_scale_enabled ? LOCAL_WINDOW_SHIFT[3:0] : 4'd0;

    reg [RX_ADDR_BITS-1:0] wadr_local_reg;
    reg [RX_ADDR_BITS-1:0] rx_free;
    reg [15:0] cache_unacknowledged;
    reg [31:0] receive_window_q;
    wire [RX_ADDR_BITS-1:0] rx_occupied = wadr_local_reg - USER_RX_RADR;

    wire [31:0] receive_window = receive_window_q;
    wire [15:0] receive_wire_window = receive_window >> own_window_shift;
    wire [31:0] advertised_bytes = {16'd0, receive_wire_window} << own_window_shift;
    wire [15:0] syn_window = (receive_window < 32'd65520) ? receive_window[15:0] : 16'd65520;
    wire [RX_ADDR_BITS-1:0] half_rx_size = USER_RX_SIZE >> 1;
    wire [31:0] credit_threshold = ({{(32-RX_ADDR_BITS){1'b0}}, half_rx_size} < {16'd0, peer_mss}) ?
        ((half_rx_size != {RX_ADDR_BITS{1'b0}}) ? {{(32-RX_ADDR_BITS){1'b0}}, half_rx_size} : 32'd1) :
        {16'd0, peer_mss};
    wire [31:0] receive_right = rcv_nxt + advertised_bytes;

    // Opt-1D Family #1: remove redundant data_base+tx_written-snd_una from
    // replay_length and pipeline TX scheduler length budgets by 1 clock cycle.
    wire [31:0] flight = snd_nxt - snd_una;
    wire [31:0] flight_data = (tcp_state == LAST_ACK) ? 32'd0 : flight;
    wire [31:0] send_limit = min32(peer_window, cwnd);
    wire [31:0] unsent_comb = tx_written - (snd_nxt - data_base);
    wire [15:0] burst_length_limit = (burst_active && (burst_budget < {16'd0, peer_mss})) ?
        burst_budget[15:0] : peer_mss;
    wire [31:0] avail_win_comb = (send_limit > flight) ? (send_limit - flight) : 32'd0;
    wire [31:0] new_length_comb = min32({16'd0, burst_length_limit}, min32(unsent_comb, avail_win_comb));
    wire [31:0] replay_length_comb = min32({16'd0, peer_mss}, flight_data);
    wire [31:0] rto_pipe = rto_active ? (rto_cursor - snd_una) : 32'd0;
    wire [31:0] rto_avail_comb = (send_limit > rto_pipe) ? (send_limit - rto_pipe) : 32'd0;
    wire [31:0] rto_length_comb = min32({16'd0, peer_mss}, min32(snd_nxt - rto_cursor, rto_avail_comb));
    wire [31:0] rto_first_length_comb = min32(replay_length_comb, peer_window);

    reg [31:0] unsent_q, new_length_q, replay_length_q, rto_length_q, rto_first_length_q;
    reg sched_hold;

    reg [31:0] bad_ip, bad_transport, bad_sequence, bad_ack, retransmits, tx_frames, underflows;
    reg [639:0] core_header_snapshot;
    reg [1279:0] diagnostic_ext_snapshot;
    reg [31:0] rx_old_segments, rx_future_segments, rx_other_segments;
    reg first_bad_valid;
    reg [31:0] first_bad_seq, first_bad_nxt, first_bad_last, first_bad_meta, first_bad_ms, first_bad_id, first_bad_ack;
    reg [31:0] tx_timeout_events, tx_fast_events, tx_partial_events, pure_ack_descriptors, duplicate_ack_descriptors;
    reg last_ack_valid;
    reg [31:0] last_ack_value;
    reg [15:0] last_ack_window;
    reg [31:0] snapshot_id;
    reg [31:0] lite_snap_id, last_accepted_ack;
    reg [15:0] rx_zero_win_acks;
    reg [511:0] lite_snapshot;
    reg ack_only_mode;
    reg [7:0] diagnostic_byte;

    always @* begin
        diagnostic_byte = 8'd0;
        case (RBCP_ADDR[7:0])
            8'd0: diagnostic_byte = "R";
            8'd1: diagnostic_byte = "D";
            8'd2: diagnostic_byte = "X";
            8'd3: diagnostic_byte = "T";
            8'd4: diagnostic_byte = 8'd0;
            8'd5: diagnostic_byte = 8'd11;
            8'd6: diagnostic_byte = 8'd0;
            8'd7: diagnostic_byte = 8'd21;
            8'd9: diagnostic_byte = {7'd0, ack_policy};
            8'd11: diagnostic_byte = {7'd0, reorder_enable};
            8'd12: diagnostic_byte = {7'd0, recovery_exit_policy};
            8'd13: diagnostic_byte = loss_guard_units;
            default: if ((RBCP_ADDR[7:0] >= 8'd16) && (RBCP_ADDR[7:0] < 8'd96))
                diagnostic_byte = core_header_snapshot[639 - 8 * (RBCP_ADDR[7:0] - 8'd16) -: 8];
            else if ((ENABLE_DIAGNOSTICS != 0) && (RBCP_ADDR[7:0] >= 8'd96))
                diagnostic_byte = diagnostic_ext_snapshot[1279 - 8 * (RBCP_ADDR[7:0] - 8'd96) -: 8];
        endcase
    end

    // Latched pre-decoded header descriptor for the active ingress packet.
    reg [11:0] packet_length;
    reg packet_ip_valid, packet_l4_valid;
    reg packet_is_arp_req, packet_is_ipv4_dst, packet_ipv4_hdr_ok;
    reg packet_is_tcp_port, packet_is_rbcp_port;
    reg [47:0] src_mac;
    reg [31:0] src_ip, seg_seq, seg_ack, hdr46_49;
    reg [15:0] ip_length, src_port, packet_ip_id;

    wire [7:0] seg_flags = hdr46_49[23:16];
    wire [15:0] seg_window = hdr46_49[15:0];
    wire [7:0] tcp_header_length = {2'd0, hdr46_49[31:28], 2'd0};
    wire [15:0] payload_length = ip_length - 16'd20 - {8'd0, tcp_header_length};

    // UDP/RBCP aliases overlaid on bytes 38..49 ({seg_seq, seg_ack, hdr46_49}).
    wire [15:0] udp_wire_len = seg_seq[31:16];
    wire [15:0] udp_wire_csum = seg_seq[15:0];
    wire [7:0] rbcp_ver = seg_ack[31:24];
    wire [7:0] rbcp_cmd = seg_ack[23:16];
    wire [7:0] rbcp_id  = seg_ack[15:8];
    wire [7:0] rbcp_len = seg_ack[7:0];
    wire [31:0] rbcp_req_addr = hdr46_49;

    wire tuple_match = (src_ip == peer_ip) && (src_port == peer_port);
    wire [31:0] seg_span = {16'd0, payload_length} + {31'd0, seg_flags[0]};
    wire [31:0] seg_last = seg_seq + seg_span - 32'd1;
    wire seg_first_in_window = !seq_lt(seg_seq, rcv_nxt) && seq_lt(seg_seq, rcv_nxt + receive_window);
    wire seg_last_in_window = !seq_lt(seg_last, rcv_nxt) && seq_lt(seg_last, rcv_nxt + receive_window);
    wire segment_acceptable = (seg_span == 32'd0) ?
        ((receive_window == 32'd0) ? (seg_seq == rcv_nxt) : seg_first_in_window) :
        ((receive_window != 32'd0) && (seg_first_in_window || seg_last_in_window));
    wire zero_win_ack_ok = (tcp_state >= ESTABLISHED) && ((seg_flags & 8'h07) == 8'd0) &&
        !seq_lt(seg_ack, snd_una) && !seq_lt(snd_nxt, seg_ack) &&
        (((receive_window == 32'd0) && (payload_length == 16'd0) &&
          !seq_lt(seg_seq, rcv_nxt - 32'd1) && seq_le(seg_seq, rcv_nxt + RX_WINDOW_CAP)) ||
         ((seg_seq == (rcv_nxt - 32'd1)) && (payload_length <= 16'd1)));
    wire [31:0] skip_bytes = rcv_nxt - seg_seq;
    wire [31:0] following_bytes = {16'd0, payload_length} - skip_bytes;
    wire [31:0] accept_bytes = min32(following_bytes, receive_window);

    wire common_tcp = packet_is_ipv4_dst && (packet_length >= 12'd54) &&
        packet_ipv4_hdr_ok && (ip_length >= 16'd40) && (ip_length <= 16'd1500) &&
        ({4'd0, packet_length} >= 16'd14 + ip_length) && packet_ip_valid &&
        packet_is_tcp_port && (tcp_header_length == 8'd20) && packet_l4_valid &&
        ((seg_flags & 8'h36) == 8'h10) && tuple_match && (tcp_state == ESTABLISHED) &&
        segment_acceptable && !seq_lt(snd_nxt, seg_ack);

    task automatic sequence_event(input [1:0] category);
        begin
            bad_sequence <= bad_sequence + 1'b1;
            if (ENABLE_DIAGNOSTICS != 0) begin
                if (category == 2'd1) rx_old_segments <= rx_old_segments + 1'b1;
                else if (category == 2'd2) rx_future_segments <= rx_future_segments + 1'b1;
                else rx_other_segments <= rx_other_segments + 1'b1;
                if (!first_bad_valid) begin
                    first_bad_valid <= 1'b1;
                    first_bad_seq <= seg_seq;
                    first_bad_nxt <= rcv_nxt;
                    first_bad_last <= seg_last;
                    first_bad_meta <= {payload_length, seg_flags, 5'd0, 1'b1, category};
                    first_bad_ms <= ms_now;
                    first_bad_id <= {16'd0, packet_ip_id};
                    first_bad_ack <= seg_ack;
                end
            end
        end
    endtask

    wire [31:0] recovery_threshold = ((flight >> 1) > ({16'd0, peer_mss} << 1)) ?
        (flight >> 1) : ({16'd0, peer_mss} << 1);
    wire [31:0] ack_advanced = seg_ack - snd_una;
    wire [31:0] partial_deflated = (cwnd > ack_advanced) ? (cwnd - ack_advanced) : 32'd0;
    wire [31:0] partial_window = partial_deflated + ((ack_advanced >= {16'd0, peer_mss}) ? {16'd0, peer_mss} : 32'd0);
    wire [31:0] flight_after_ack = snd_nxt - seg_ack;
    wire [31:0] burst_refill = min32(TX_FLIGHT_CAP, burst_budget + ack_advanced + {16'd0, peer_mss});

    localparam integer REORDER_SLOTS = 1 << REORDER_SLOT_BITS;
    reg [REORDER_SLOTS-1:0] reorder_valid;
    reg [31:0] reorder_seq[0:REORDER_SLOTS-1];
    reg [15:0] reorder_length[0:REORDER_SLOTS-1];
    reg [2:0] reorder_offset[0:REORDER_SLOTS-1];
    reg reorder_fin[0:REORDER_SLOTS-1];
    reg [REORDER_SLOT_BITS:0] reorder_count, reorder_scan_steps;
    reg [REORDER_SLOT_BITS-1:0] reorder_alloc, reorder_store_slot, reorder_scan, reorder_checked_slot;
    reg reorder_scan_pending, reorder_checked_valid;
    reg reorder_scan_dirty;
    reg reorder_head_valid, reorder_scan_min_valid;
    reg [31:0] reorder_head_seq, reorder_scan_min_seq;
    reg [31:0] reorder_checked_seq;
    reg [15:0] reorder_checked_length;
    reg [2:0] reorder_checked_offset;
    reg reorder_checked_fin;
    reg [31:0] reorder_stored, reorder_full, reorder_replayed, reorder_retired, reorder_highwater;

    reg cache_write_en;
    reg [10:0] cache_write_addr, cache_read_addr;
    reg [127:0] cache_write_data;
    wire [63:0] cache_read_data;
    wire copy_to_cache = bg_active;

    localparam D_IDLE=0, D_SCAN=1, D_MATCH=2, D_REQ=3, D_COPY=4, D_COMMIT=5;
    reg [2:0] delivery_state;
    reg [15:0] delivery_left, delivery_total;
    reg delivery_fin, delivery_release;
    wire copy_from_cache = (delivery_state == D_REQ) || (delivery_state == D_COPY) || (delivery_state == D_COMMIT);
    reg [31:0] pending_cache_seq;
    reg [10:0] pending_cache_addr;

    wire [31:0] future_gap = seg_seq - rcv_nxt;
    wire [31:0] future_room = (receive_window > future_gap) ? (receive_window - future_gap) : 32'd0;
    wire [31:0] future_bytes = min32({16'd0, payload_length}, future_room);
    wire future_fin = seg_flags[0] && (future_room > {16'd0, payload_length});
    wire [31:0] cached_end = reorder_checked_seq + {16'd0, reorder_checked_length} + {31'd0, reorder_checked_fin};
    wire [31:0] cached_skip = rcv_nxt - reorder_checked_seq;
    wire [31:0] cached_remaining = {16'd0, reorder_checked_length} - cached_skip;
    wire [31:0] cached_accept = min32(cached_remaining, receive_window);
    wire cached_accept_fin = reorder_checked_fin && (receive_window > cached_remaining);

    xtcp_g10_rx_reorder_mem #(
        .SLOT_BITS(REORDER_SLOT_BITS),
        .WRITE_BYTES(16)
    ) reorder_payload (
        .clk(clk), .write_en(cache_write_en), .write_slot(reorder_store_slot),
        .write_addr(cache_write_addr), .write_data(cache_write_data), .write_keep(16'hffff),
        .read_slot(reorder_checked_slot), .read_addr(cache_read_addr), .read_data(cache_read_data)
    );

    // Streaming TCP option parser reads directly from frame_rx BRAM (rx_word[31:0])
    // only on the rare segments with tcp_header_length > 20.
    reg [7:0] option_index, option_end;
    wire [7:0] option_byte0 = rx_word[7:0];
    wire [7:0] option_byte1 = rx_word[15:8];
    wire [7:0] option_byte2 = rx_word[23:16];
    wire [7:0] option_byte3 = rx_word[31:24];
    wire [8:0] option_next = {1'b0, option_index} + {1'b0, option_byte1};

    reg [15:0] parsed_mss;
    reg parsed_window_scale;
    reg [3:0] parsed_window_shift;
    wire [31:0] segment_window_bytes = {16'd0, seg_window} << peer_window_shift;
    reg [15:0] copy_left, copy_total;
    reg copy_fin;

    localparam KIND_TCP=0, KIND_ARP=1, KIND_UDP=2;
    reg [1:0] tx_kind;
    reg [47:0] out_mac;
    reg [31:0] out_ip, out_seq, out_ack;
    reg [15:0] out_port, out_window, out_payload;
    reg [7:0] out_flags, out_tcp_header;
    reg [3:0] pending_write_bytes;
    wire [RX_ADDR_BITS-1:0] effective_wadr = wadr_local_reg + {{(RX_ADDR_BITS-4){1'b0}}, pending_write_bytes};
    wire [RX_ADDR_BITS-1:0] next_occupied = effective_wadr - USER_RX_RADR;
    wire [3:0] copy_room = 4'd8 - {1'b0, effective_wadr[2:0]};
    wire [15:0] app_copy_left = copy_from_cache ? delivery_left : copy_left;
    wire [3:0] copy_n = (app_copy_left < {12'd0, copy_room}) ? app_copy_left[3:0] : copy_room;
    wire [63:0] copy_input = copy_from_cache ? cache_read_data : rx_word;
    reg [63:0] copy_word;
    reg [7:0] copy_mask;
    always @* begin
        copy_word = 64'd0;
        copy_mask = 8'd0;
        for (integer k = 0; k < 8; k = k + 1) begin
            if (k < copy_n) begin
                copy_word[63 - (effective_wadr[2:0] + k) * 8 -: 8] = copy_input[k*8 +: 8];
                copy_mask[7 - (effective_wadr[2:0] + k)] = 1'b1;
            end
        end
    end

    reg control_request_valid, control_body_valid, control_request_reject;
    reg control_response_grant;
    reg [7:0] control_body_data;
    reg [7:0] control_fill_left;
    wire control_request_ready, control_response_valid;
    wire control_internal_commit, control_internal_write;
    wire [47:0] control_response_mac;
    wire [31:0] control_response_ip;
    wire [15:0] control_response_port;
    wire [8:0] control_response_length;
    wire [31:0] control_admitted, control_published, control_aborted, control_rejected;
    wire [1:0] control_occupied;
    wire control_input_error;
    wire [7:0] udp_builder_data;
    wire [7:0] control_internal_data = (RBCP_ADDR[31:8] == 24'h000002) ? diagnostic_byte :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] >= 8'ha0) && (RBCP_ADDR[7:0] < 8'he0)) ?
            lite_snapshot[511 - 8 * (RBCP_ADDR[7:0] - 8'ha0) -: 8] :
        (ENABLE_DIAGNOSTICS == 0) ? 8'd0 :
        (RBCP_ADDR[7:0] < 8'd80) ? guard_snapshot[639 - 8 * RBCP_ADDR[7:0] -: 8] :
        ((RBCP_ADDR[7:0] >= 8'd128) && (RBCP_ADDR[7:0] < 8'd160)) ?
            ownership_snapshot[255 - 8 * (RBCP_ADDR[7:0] - 8'd128) -: 8] : 8'd0;
    reg control_last_grant;
    reg builder_valid;
    reg udp_body_busy;
    wire builder_ready, builder_published;
    wire [8:0] builder_udp_addr;

    xtcp_g10_packet_builder #(
        .LOCAL_MAC(LOCAL_MAC),
        .LOCAL_IP(LOCAL_IP),
        .TCP_PORT(TCP_PORT),
        .RBCP_PORT(RBCP_PORT),
        .LOCAL_WINDOW_SHIFT(LOCAL_WINDOW_SHIFT),
        .TX_ADDR_BITS(TX_ADDR_BITS),
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) builder (
        .clk(clk), .rst(rst), .flush(tx_flush), .descriptor_valid(builder_valid), .descriptor_ready(builder_ready),
        .descriptor_kind(tx_kind), .descriptor_mac(out_mac), .descriptor_ip(out_ip), .descriptor_seq(out_seq),
        .descriptor_ack(out_ack), .descriptor_offset(out_seq - data_base), .descriptor_port(out_port),
        .descriptor_window(out_window), .descriptor_payload(out_payload), .descriptor_flags(out_flags),
        .descriptor_tcp_header(out_tcp_header), .store_read_row(store_read_row), .store_read_data(store_word),
        .udp_read_addr(builder_udp_addr), .udp_read_data(udp_builder_data),
        .write_en(tx_write_en), .write_addr(tx_write_addr), .write_data(tx_write_data),
        .frame_start(tx_start), .frame_length(tx_length), .frame_busy(tx_busy), .published(builder_published),
        .frame_kind(tx_frame_kind), .published_kind(builder_published_kind), .cancelled_count(builder_cancelled)
    );

    localparam IDLE=0, R_CHECK=3, R_IP=4, R_TCP=5, R_OPTIONS=6, R_DECIDE=7,
               R_ACK=8, R_DATA=9, R_COPY_REQ=10, R_COPY_WRITE=11, R_COPY_END=13,
               RELEASE=14, RELEASE_WAIT=15, R_UDP=16, T_SETUP=21, R_REORDER_ALLOC=22,
               R_CONTROL_REQ=25, R_CONTROL_COPY=26, R_OPT_REQ=27, T_WAIT=30;
    reg [5:0] state;
    wire [6:0] rx_reorder_count_low = 7'd0 | reorder_count;

    xtcp_g10_rbcp_engine #(
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) control_engine (
        .clk(clk), .rst(rst),
        .request_valid(control_request_valid), .request_ready(control_request_ready),
        .request_mac(src_mac), .request_ip(src_ip), .request_port(src_port),
        .request_address(rbcp_req_addr),
        .request_command(rbcp_cmd), .request_id(rbcp_id), .request_length(rbcp_len),
        .body_valid(control_body_valid), .body_data(control_body_data),
        .request_reject(control_request_reject), .response_valid(control_response_valid),
        .response_grant(control_response_grant),
        .response_published(builder_published && (builder_published_kind == KIND_UDP)),
        .response_abort(1'b0),
        .response_mac(control_response_mac), .response_ip(control_response_ip), .response_port(control_response_port),
        .response_length(control_response_length), .response_read_addr(builder_udp_addr), .response_read_data(udp_builder_data),
        .RBCP_ACT(RBCP_ACT), .RBCP_ADDR(RBCP_ADDR), .RBCP_WE(RBCP_WE), .RBCP_RE(RBCP_RE), .RBCP_WD(RBCP_WD),
        .RBCP_ACK(RBCP_ACK), .RBCP_RD(RBCP_RD), .internal_commit(control_internal_commit),
        .internal_write(control_internal_write), .internal_read_data(control_internal_data),
        .admitted_count(control_admitted), .published_count(control_published),
        .aborted_count(control_aborted), .rejected_count(control_rejected), .occupied(control_occupied),
        .input_contract_error(control_input_error)
    );

    wire direct_copy_owned = (state == R_COPY_REQ) || (state == R_COPY_WRITE) || (state == R_COPY_END);
    wire delivery_start_safe = 1'b1;
    wire delivery_waits_for_writer = (delivery_state == D_MATCH) && reorder_checked_valid &&
        seq_le(reorder_checked_seq, rcv_nxt) && !seq_le(cached_end, rcv_nxt) &&
        (direct_copy_owned || (state == R_DATA));

    wire schedule_safe = !sched_hold &&
        ((state == IDLE) || (state == R_COPY_REQ) || (state == RELEASE) || (state == RELEASE_WAIT));
    wire pure_ack_safe = (state == IDLE) || (state == RELEASE) || (state == RELEASE_WAIT);
    wire data_ready = !rto_active && ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT)) &&
        (new_length_q != 32'd0) && ((unsent_q >= {16'd0, peer_mss}) || (app_quiet >= 8'd64));
    wire rto_ready = rto_active && ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT)) &&
        seq_lt(rto_cursor, snd_nxt) && (rto_length_q != 32'd0);
    wire retx_ready = need_retx && (!rto_active || (peer_window != 32'd0));
    wire ack_ready = need_ack && pure_ack_safe && (!ack_coalesce || (ack_segments >= 2'd2) ||
        (ack_policy ? (ack_delay_count >= ACK_DELAY_CLOCKS) : !rx_available));

    reg [3:0] ack_wait;
    wire echo_pending = ((USER_TX_B != 4'd0) || (unsent_q != 32'd0)) && (app_quiet < 8'd8);
    wire send_timeout = (tcp_state != LISTEN) && (snd_una != snd_nxt) &&
        ((peer_window != 32'd0) || (tcp_state == SYN_RCVD) || (tcp_state == LAST_ACK)) &&
        ((ms_now - retry_stamp) >= {16'd0, rto_ms});
    wire probe_due = ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT)) &&
        (peer_window == 32'd0) && (tx_written != tx_acked) &&
        ((ms_now - persist_stamp) >= {16'd0, persist_ms});
    wire close_ready = (tcp_state == CLOSE_WAIT) && USER_SESSION_CLOSE_ACK && (app_quiet >= 8'd64) &&
        (tx_written == tx_acked) && (snd_nxt == snd_una) && (rx_occupied == {RX_ADDR_BITS{1'b0}});

    wire guard_pending, guard_ready;
    wire [15:0] guard_age;
    wire [31:0] guard_una, guard_armed, guard_cancelled, guard_confirmed, guard_aborted;
    wire [31:0] guard_max_age, guard_peak_duplicates;
    wire [31:0] guard_first_una, guard_first_nxt, guard_first_cwnd, guard_first_flight;
    wire duplicate_event = (state == R_ACK) && !ack_only_mode && (tcp_state != SYN_RCVD) &&
        (seg_ack == snd_una) && (snd_nxt != snd_una) && (payload_length == 16'd0) &&
        (seg_window == peer_window_raw) && (seg_window != 16'd0) && !seg_flags[0];
    wire guard_eligible = !rto_active && (loss_guard_units != 8'd0) && (peer_window != 32'd0) &&
        (snd_nxt != snd_una) && ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT));
    wire guard_arm = duplicate_event && !in_recovery && (dup_acks == 3'd2) &&
        recovery_boundary_passed && guard_eligible;
    wire guard_ack_advance = (state == R_ACK) && seq_lt(snd_una, seg_ack);
    wire guard_take = guard_ready && guard_pending && (snd_una == guard_una) &&
        guard_eligible && !in_recovery && !send_timeout && !guard_ack_advance &&
        schedule_safe && builder_ready && !builder_valid && !tx_flush;

    xtcp_g10_loss_guard #(
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) loss_confirmation (
        .clk(clk), .rst(rst),
        .clear(!guard_eligible || in_recovery || send_timeout),
        .clear_statistics(guard_clear_statistics),
        .units(loss_guard_units), .arm(guard_arm), .cancel_ack(guard_ack_advance), .confirm(guard_take),
        .duplicate_event(duplicate_event), .arm_una(snd_una), .arm_nxt(snd_nxt), .arm_cwnd(cwnd), .arm_flight(flight),
        .pending(guard_pending), .ready(guard_ready), .age(guard_age), .pending_una(guard_una),
        .armed_count(guard_armed), .cancelled_count(guard_cancelled),
        .confirmed_count(guard_confirmed), .aborted_count(guard_aborted),
        .max_age(guard_max_age), .peak_duplicates(guard_peak_duplicates),
        .first_una(guard_first_una), .first_nxt(guard_first_nxt),
        .first_cwnd(guard_first_cwnd), .first_flight(guard_first_flight)
    );

    wire connection_abort = ((state == R_DECIDE) && tuple_match && seg_flags[2] && (seg_seq == rcv_nxt)) ||
        (schedule_safe && builder_ready && !builder_valid && !tx_flush && send_timeout &&
         !need_syn && !need_retx && (retries == 4'd7));
    wire delivery_retire = (tcp_state == ESTABLISHED) && !connection_abort && !delivery_waits_for_writer &&
        (((delivery_state == D_MATCH) && reorder_checked_valid &&
          (seq_le(cached_end, rcv_nxt) || (seq_le(reorder_checked_seq, rcv_nxt) &&
           (cached_remaining == 32'd0) && reorder_checked_fin && (receive_window != 32'd0)))) ||
         ((delivery_state == D_COMMIT) && delivery_release));
    wire bg_commit = (bg_state == BG_COMMIT) && (tcp_state == ESTABLISHED) && !connection_abort && !delivery_retire;
    wire scan_restart_required = reorder_scan_dirty || bg_commit || (state == R_COPY_END);

    reg reorder_valid_we, reorder_valid_wdata;
    reg [REORDER_SLOT_BITS-1:0] reorder_valid_waddr;
    always @* begin
        reorder_valid_we = 1'b0;
        reorder_valid_wdata = 1'b0;
        reorder_valid_waddr = reorder_checked_slot;
        if (bg_commit) begin
            reorder_valid_we = 1'b1;
            reorder_valid_wdata = 1'b1;
            reorder_valid_waddr = reorder_store_slot;
        end else if (delivery_retire) begin
            reorder_valid_we = 1'b1;
        end
    end
    always @(posedge clk) begin
        if (rst) reorder_valid <= {REORDER_SLOTS{1'b0}};
        else begin
            if (tcp_state == LISTEN) reorder_valid <= {REORDER_SLOTS{1'b0}};
            if (reorder_valid_we) reorder_valid[reorder_valid_waddr] <= reorder_valid_wdata;
        end
    end

    // Fast 1-cycle valid-slot bitmap priority skip for D_SCAN (0 wasted cycles on empty slots).
    wire [2*REORDER_SLOTS-1:0] reorder_valid_dbl = {reorder_valid, reorder_valid};
    wire [REORDER_SLOTS-1:0] reorder_valid_rot = reorder_valid_dbl[reorder_scan +: REORDER_SLOTS];
    reg reorder_has_valid;
    reg [REORDER_SLOT_BITS:0] reorder_scan_skip;
    always @* begin
        reorder_has_valid = 1'b0;
        reorder_scan_skip = {(REORDER_SLOT_BITS+1){1'b0}};
        for (integer s = REORDER_SLOTS - 1; s >= 0; s = s - 1) begin
            if (reorder_valid_rot[s]) begin
                reorder_has_valid = 1'b1;
                reorder_scan_skip = s[REORDER_SLOT_BITS:0];
            end
        end
    end
    wire [REORDER_SLOT_BITS+1:0] next_scan_steps_ext = {1'b0, reorder_scan_steps} + {1'b0, reorder_scan_skip};
    wire scan_pass_exhausted = !reorder_has_valid || (next_scan_steps_ext >= REORDER_SLOTS);
    wire [REORDER_SLOT_BITS-1:0] target_scan_slot = reorder_scan + reorder_scan_skip[REORDER_SLOT_BITS-1:0];

    wire [RX_ADDR_BITS-1:0] next_rx_free = (next_occupied >= USER_RX_SIZE) ?
        {RX_ADDR_BITS{1'b0}} : (USER_RX_SIZE - next_occupied);
    wire [15:0] next_cache_unack =
        ((tcp_state != ESTABLISHED) || connection_abort || (delivery_state == D_COMMIT)) ? 16'd0 :
        (delivery_state == D_COPY) ? (cache_unacknowledged + {12'd0, pending_write_bytes}) :
        cache_unacknowledged;
    wire next_ws_en = ((state == R_DECIDE) && (tcp_state == LISTEN) && ((seg_flags & 8'h17) == 8'h02)) ?
        parsed_window_scale : window_scale_enabled;
    wire [31:0] next_rx_cap = next_ws_en ? RX_WINDOW_CAP : UNSCALED_RX_CAP;
    wire [31:0] next_receive_window = min32({{(32-RX_ADDR_BITS){1'b0}}, next_rx_free} + {16'd0, next_cache_unack},
                                            next_rx_cap);
    wire [15:0] next_receive_wire_window = next_receive_window >> own_window_shift;
    wire [31:0] next_advertised_bytes = {16'd0, next_receive_wire_window} << own_window_shift;
    wire [31:0] next_receive_right = rcv_nxt + next_advertised_bytes;

    always @(posedge clk) begin
        rx_pop <= 1'b0;
        builder_valid <= 1'b0;
        tx_flush <= 1'b0;
        cache_write_en <= 1'b0;
        guard_clear_statistics <= 1'b0;
        rx_diagnostic_clear <= 1'b0;
        sched_hold <= 1'b0;

        if ((ENABLE_DIAGNOSTICS != 0) && rx_full_start && !rx_first_full_context[31])
            rx_first_full_context <= {1'b1, 1'b0, state, tcp_state, copy_from_cache, copy_to_cache,
                udp_body_busy, rx_reorder_count_low, rx_queue_used, 4'd0};
        if (builder_published && (builder_published_kind == KIND_UDP))
            udp_body_busy <= 1'b0;
        USER_RX_WENB <= 8'd0;
        pending_write_bytes <= 4'd0;
        control_request_valid <= 1'b0;
        control_body_valid <= 1'b0;
        control_request_reject <= 1'b0;
        control_response_grant <= 1'b0;

        if (USER_TX_B != 4'd0) app_quiet <= 8'd0;
        else if (app_quiet != 8'd255) app_quiet <= app_quiet + 1'b1;

        if (mac_underflow) underflows <= underflows + 1'b1;
        if (tx_done) tx_frames <= tx_frames + 1'b1;
        wadr_local_reg <= effective_wadr;
        USER_RX_WADR <= effective_wadr;

        if ((tcp_state == ESTABLISHED) && (!ack_policy || !need_ack) &&
            (receive_window >= credit_threshold) &&
            seq_le(last_advertised_right + credit_threshold, receive_right)) begin
            need_ack <= 1'b1;
            ack_coalesce <= 1'b0;
        end
        if (!need_ack) ack_delay_count <= 10'd0;
        else if (ack_delay_count != 10'd1023) ack_delay_count <= ack_delay_count + 1'b1;

        if (reorder_valid[reorder_alloc]) reorder_alloc <= reorder_alloc + 1'b1;

        if (tcp_state == LISTEN) begin
            rto_active <= 1'b0;
            rto_cursor <= 32'd0;
            reorder_count <= {(REORDER_SLOT_BITS+1){1'b0}};
            reorder_alloc <= {REORDER_SLOT_BITS{1'b0}};
            reorder_scan <= {REORDER_SLOT_BITS{1'b0}};
            reorder_scan_pending <= 1'b0;
            reorder_head_valid <= 1'b0;
            burst_active <= 1'b0;
            burst_budget <= 32'd0;
        end

        if (rst) begin
            rx_diagnostic_clear <= 1'b0;
            rx_first_full_context <= 32'd0;
            rto_active <= 1'b0;
            rto_cursor <= 32'd0;
            rto_replays <= 32'd0;
            loss_guard_units <= LOSS_GUARD_DEFAULT[7:0];
            guard_clear_statistics <= 1'b0;
            guard_snapshot <= 640'd0;
            ownership_snapshot <= 256'd0;
            recovery_exit_policy <= (RECOVERY_EXIT_DEFAULT != 0);
            burst_active <= 1'b0;
            burst_budget <= 32'd0;
            recovery_exits <= 32'd0;
            burst_wait_cycles <= 32'd0;
            reorder_enable <= (REORDER_DEFAULT != 0);
            reorder_count <= {(REORDER_SLOT_BITS+1){1'b0}};
            reorder_alloc <= {REORDER_SLOT_BITS{1'b0}};
            reorder_store_slot <= {REORDER_SLOT_BITS{1'b0}};
            reorder_scan <= {REORDER_SLOT_BITS{1'b0}};
            reorder_checked_slot <= {REORDER_SLOT_BITS{1'b0}};
            reorder_scan_steps <= {(REORDER_SLOT_BITS+1){1'b0}};
            reorder_scan_pending <= 1'b0;
            reorder_checked_valid <= 1'b0;
            reorder_checked_seq <= 32'd0;
            reorder_scan_dirty <= 1'b0;
            reorder_head_valid <= 1'b0;
            reorder_head_seq <= 32'd0;
            reorder_scan_min_valid <= 1'b0;
            reorder_scan_min_seq <= 32'd0;
            reorder_checked_length <= 16'd0;
            reorder_checked_offset <= 3'd0;
            reorder_checked_fin <= 1'b0;
            reorder_stored <= 32'd0;
            reorder_full <= 32'd0;
            reorder_replayed <= 32'd0;
            reorder_retired <= 32'd0;
            reorder_highwater <= 32'd0;
            cache_write_en <= 1'b0;
            cache_write_addr <= 11'd0;
            cache_read_addr <= 11'd0;
            cache_write_data <= 128'd0;
            bg_state <= BG_IDLE;
            bg_read_addr <= 11'd0;
            bg_write_addr <= 11'd0;
            bg_left <= 16'd0;
            delivery_state <= D_IDLE;
            delivery_left <= 16'd0;
            delivery_total <= 16'd0;
            delivery_fin <= 1'b0;
            delivery_release <= 1'b0;
            pending_cache_seq <= 32'd0;
            pending_cache_addr <= 11'd0;
            ack_policy <= (ACK_POLICY_DEFAULT != 0);
            ack_delay_count <= 10'd0;
            rx_old_segments <= 32'd0;
            rx_future_segments <= 32'd0;
            rx_other_segments <= 32'd0;
            first_bad_valid <= 1'b0;
            first_bad_seq <= 32'd0;
            first_bad_nxt <= 32'd0;
            first_bad_last <= 32'd0;
            first_bad_meta <= 32'd0;
            first_bad_ms <= 32'd0;
            first_bad_id <= 32'd0;
            first_bad_ack <= 32'd0;
            tx_timeout_events <= 32'd0;
            tx_fast_events <= 32'd0;
            tx_partial_events <= 32'd0;
            pure_ack_descriptors <= 32'd0;
            duplicate_ack_descriptors <= 32'd0;
            last_ack_valid <= 1'b0;
            last_ack_value <= 32'd0;
            last_ack_window <= 16'd0;
            state <= IDLE;
            tcp_state <= LISTEN;
            wadr_local_reg <= {RX_ADDR_BITS{1'b0}};
            USER_RX_WADR <= {RX_ADDR_BITS{1'b0}};
            USER_RX_WDAT <= 64'd0;
            rx_free <= {RX_ADDR_BITS{1'b0}};
            cache_unacknowledged <= 16'd0;
            receive_window_q <= 32'd0;
            unsent_q <= 32'd0;
            new_length_q <= 32'd0;
            replay_length_q <= 32'd0;
            rto_length_q <= 32'd0;
            rto_first_length_q <= 32'd0;
            sched_hold <= 1'b0;
            rx_read_addr <= 11'd0;
            builder_valid <= 1'b0;
            udp_body_busy <= 1'b0;
            packet_length <= 12'd0;
            packet_ip_valid <= 1'b0;
            packet_l4_valid <= 1'b0;
            packet_is_arp_req <= 1'b0;
            packet_is_ipv4_dst <= 1'b0;
            packet_ipv4_hdr_ok <= 1'b0;
            packet_is_tcp_port <= 1'b0;
            packet_is_rbcp_port <= 1'b0;
            src_mac <= 48'd0;
            src_ip <= 32'd0;
            ip_length <= 16'd0;
            src_port <= 16'd0;
            seg_seq <= 32'd0;
            seg_ack <= 32'd0;
            hdr46_49 <= 32'd0;
            packet_ip_id <= 16'd0;
            snd_una <= 32'd0;
            snd_nxt <= 32'd0;
            rcv_nxt <= 32'd0;
            data_base <= 32'd0;
            irs <= 32'd0;
            fin_seq <= 32'd0;
            tx_acked <= INITIAL_STREAM_OFFSET;
            snd_wl1 <= 32'd0;
            snd_wl2 <= 32'd0;
            peer_mac <= 48'd0;
            peer_ip <= 32'd0;
            peer_port <= 16'd0;
            peer_window <= 32'd0;
            peer_window_raw <= 16'd0;
            peer_mss <= 16'd536;
            peer_window_shift <= 4'd0;
            window_scale_enabled <= 1'b0;
            parsed_window_scale <= 1'b0;
            parsed_window_shift <= 4'd0;
            cwnd <= 32'd536;
            ssthresh <= TX_FLIGHT_CAP;
            ca_credit <= 32'd0;
            dup_acks <= 3'd0;
            retries <= 4'd0;
            in_recovery <= 1'b0;
            partial_seen <= 1'b0;
            recover_end <= 32'd0;
            recovery_boundary_passed <= 1'b0;
            rto_ms <= 16'd1000;
            persist_ms <= 16'd1000;
            retry_stamp <= 32'd0;
            persist_stamp <= 32'd0;
            srtt8 <= 32'd0;
            rttvar4 <= 32'd0;
            rtt_start <= 32'd0;
            rtt_end_seq <= 32'd0;
            rtt_active <= 1'b0;
            rtt_valid <= 1'b0;
            need_ack <= 1'b0;
            need_syn <= 1'b0;
            need_retx <= 1'b0;
            last_advertised_window <= 16'd0;
            last_advertised_right <= 32'd0;
            app_quiet <= 8'd0;
            ack_coalesce <= 1'b0;
            ack_segments <= 2'd0;
            ack_wait <= 4'd0;
            bad_ip <= 32'd0;
            bad_transport <= 32'd0;
            bad_sequence <= 32'd0;
            bad_ack <= 32'd0;
            retransmits <= 32'd0;
            tx_frames <= 32'd0;
            underflows <= 32'd0;
            core_header_snapshot <= 640'd0;
            diagnostic_ext_snapshot <= 1280'd0;
            snapshot_id <= 32'd0;
            lite_snap_id <= 32'd0;
            last_accepted_ack <= 32'd0;
            rx_zero_win_acks <= 16'd0;
            lite_snapshot <= 512'd0;
            ack_only_mode <= 1'b0;
            parsed_mss <= 16'd536;
            option_index <= 8'd0;
            option_end <= 8'd0;
            copy_left <= 16'd0;
            copy_total <= 16'd0;
            copy_fin <= 1'b0;
            pending_write_bytes <= 4'd0;
            tx_kind <= KIND_TCP;
            out_mac <= 48'd0;
            out_ip <= 32'd0;
            out_port <= 16'd0;
            out_seq <= 32'd0;
            out_ack <= 32'd0;
            out_flags <= 8'd0;
            out_window <= 16'd0;
            out_payload <= 16'd0;
            out_tcp_header <= 8'd20;
            control_request_valid <= 1'b0;
            control_body_valid <= 1'b0;
            control_request_reject <= 1'b0;
            control_response_grant <= 1'b0;
            control_body_data <= 8'd0;
            control_fill_left <= 8'd0;
            control_last_grant <= 1'b0;
        end else begin
            rx_free <= next_rx_free;
            cache_unacknowledged <= next_cache_unack;
            receive_window_q <= next_receive_window;

            unsent_q <= unsent_comb;
            new_length_q <= new_length_comb;
            replay_length_q <= replay_length_comb;
            rto_length_q <= rto_length_comb;
            rto_first_length_q <= rto_first_length_comb;

            if ((ENABLE_DIAGNOSTICS != 0) && burst_active && (burst_budget == 32'd0) &&
                (unsent_q != 32'd0) && (tcp_state == ESTABLISHED))
                burst_wait_cycles <= burst_wait_cycles + 1'b1;

            if (!need_ack) ack_wait <= 4'd0;
            else if (ack_wait != 4'd15) ack_wait <= ack_wait + 1'b1;

            if (schedule_safe && builder_ready && !builder_valid && !tx_flush) begin
                if (send_timeout && !need_syn && !need_retx) begin
                    sched_hold <= 1'b1;
                    if (ENABLE_DIAGNOSTICS != 0) tx_timeout_events <= tx_timeout_events + 1'b1;
                    retry_stamp <= ms_now;
                    retries <= retries + 1'b1;
                    rtt_active <= 1'b0;
                    rto_ms <= (rto_ms >= 16'd30000) ? 16'd60000 : (rto_ms << 1);
                    if (retries == 4'd0)
                        ssthresh <= ((flight >> 1) > ({16'd0, peer_mss} << 1)) ? (flight >> 1) : ({16'd0, peer_mss} << 1);
                    cwnd <= {16'd0, peer_mss};
                    ca_credit <= 32'd0;
                    dup_acks <= 3'd0;
                    in_recovery <= 1'b0;
                    partial_seen <= 1'b0;
                    recover_end <= snd_nxt;
                    recovery_boundary_passed <= 1'b0;
                    rto_active <= ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT));
                    rto_cursor <= snd_una;
                    burst_active <= 1'b0;
                    burst_budget <= 32'd0;
                    if (retries == 4'd7) begin
                        tcp_state <= LISTEN;
                        need_ack <= 1'b0;
                        need_syn <= 1'b0;
                        need_retx <= 1'b0;
                        tx_flush <= 1'b1;
                    end else if (tcp_state == SYN_RCVD) begin
                        need_syn <= 1'b1;
                        retransmits <= retransmits + 1'b1;
                    end else begin
                        need_retx <= 1'b1;
                    end
                end else if (guard_take) begin
                    sched_hold <= 1'b1;
                    if (ENABLE_DIAGNOSTICS != 0) tx_fast_events <= tx_fast_events + 1'b1;
                    need_retx <= 1'b1;
                    retry_stamp <= ms_now;
                    rtt_active <= 1'b0;
                    recover_end <= snd_nxt;
                    in_recovery <= 1'b1;
                    partial_seen <= 1'b0;
                    recovery_boundary_passed <= 1'b0;
                    burst_active <= 1'b0;
                    burst_budget <= 32'd0;
                    ssthresh <= recovery_threshold;
                    cwnd <= min32(TX_FLIGHT_CAP, recovery_threshold + ({16'd0, peer_mss} * 3));
                    ca_credit <= 32'd0;
                end else if (control_response_valid && (!control_last_grant ||
                    !(need_syn || retx_ready || probe_due || rto_ready || data_ready || ack_ready || close_ready))) begin
                    sched_hold <= 1'b1;
                    builder_valid <= 1'b1;
                    tx_kind <= KIND_UDP;
                    out_mac <= control_response_mac;
                    out_ip <= control_response_ip;
                    out_port <= control_response_port;
                    out_payload <= {7'd0, control_response_length};
                    control_response_grant <= 1'b1;
                    udp_body_busy <= 1'b1;
                    control_last_grant <= 1'b1;
                end else if (need_syn || retx_ready || probe_due || rto_ready || data_ready ||
                    (ack_ready && (!echo_pending || (ack_wait >= 4'd8))) || close_ready) begin
                    sched_hold <= 1'b1;
                    if (ENABLE_DIAGNOSTICS != 0) begin
                        if (!need_syn && !retx_ready && !probe_due && !rto_ready && !data_ready && !close_ready) begin
                            pure_ack_descriptors <= pure_ack_descriptors + 1'b1;
                            if (last_ack_valid && (last_ack_value == rcv_nxt) && (last_ack_window == next_receive_wire_window))
                                duplicate_ack_descriptors <= duplicate_ack_descriptors + 1'b1;
                        end
                        last_ack_valid <= 1'b1;
                        last_ack_value <= rcv_nxt;
                        last_ack_window <= next_receive_wire_window;
                    end
                    ack_delay_count <= 10'd0;
                    control_last_grant <= 1'b0;
                    builder_valid <= 1'b1;
                    tx_kind <= KIND_TCP;
                    out_mac <= peer_mac;
                    out_ip <= peer_ip;
                    out_port <= peer_port;
                    out_ack <= rcv_nxt;
                    out_window <= next_receive_wire_window;
                    out_tcp_header <= 8'd20;
                    out_payload <= 16'd0;
                    out_seq <= snd_nxt;
                    out_flags <= 8'h10;
                    last_advertised_window <= next_receive_wire_window;
                    last_advertised_right <= next_receive_right;
                    need_ack <= 1'b0;
                    ack_coalesce <= 1'b0;
                    ack_segments <= 2'd0;
                    ack_wait <= 4'd0;
                    if (need_syn) begin
                        need_syn <= 1'b0;
                        out_seq <= data_base + INITIAL_STREAM_OFFSET - 32'd1;
                        out_flags <= 8'h12;
                        out_tcp_header <= window_scale_enabled ? 8'd28 : 8'd24;
                        out_window <= syn_window;
                        last_advertised_window <= syn_window;
                        if (ENABLE_DIAGNOSTICS != 0) last_ack_window <= syn_window;
                        last_advertised_right <= rcv_nxt + {16'd0, syn_window};
                    end else if (retx_ready) begin
                        need_retx <= 1'b0;
                        out_seq <= snd_una;
                        out_payload <= replay_length_q[15:0];
                        if (rto_active) begin
                            out_payload <= rto_first_length_q[15:0];
                            if (seq_lt(rto_cursor, snd_una + rto_first_length_q))
                                rto_cursor <= snd_una + rto_first_length_q;
                            if (ENABLE_DIAGNOSTICS != 0) rto_replays <= rto_replays + 1'b1;
                        end
                        if ((tcp_state == LAST_ACK) && (snd_una == fin_seq)) begin
                            out_payload <= 16'd0;
                            out_flags <= 8'h11;
                        end
                        retransmits <= retransmits + 1'b1;
                        rtt_active <= 1'b0;
                    end else if (probe_due) begin
                        out_seq <= snd_una;
                        out_payload <= 16'd1;
                        if (snd_una == snd_nxt) snd_nxt <= snd_nxt + 1'b1;
                        persist_stamp <= ms_now;
                        persist_ms <= (persist_ms >= 16'd30000) ? 16'd60000 : (persist_ms << 1);
                        rtt_active <= 1'b0;
                    end else if (rto_ready) begin
                        out_seq <= rto_cursor;
                        out_payload <= rto_length_q[15:0];
                        rto_cursor <= rto_cursor + rto_length_q;
                        retransmits <= retransmits + 1'b1;
                        if (ENABLE_DIAGNOSTICS != 0)
                            rto_replays <= rto_replays + 1'b1;
                        rtt_active <= 1'b0;
                    end else if (data_ready) begin
                        out_payload <= new_length_q[15:0];
                        snd_nxt <= snd_nxt + new_length_q;
                        if (burst_active) burst_budget <= burst_budget - new_length_q;
                        if (snd_nxt == snd_una) begin
                            retry_stamp <= ms_now;
                            rtt_start <= ms_now;
                            rtt_end_seq <= snd_nxt + new_length_q;
                            rtt_active <= 1'b1;
                        end
                    end else if (close_ready) begin
                        tcp_state <= LAST_ACK;
                        fin_seq <= snd_nxt;
                        out_flags <= 8'h11;
                        snd_nxt <= snd_nxt + 1'b1;
                        retry_stamp <= ms_now;
                        retries <= 4'd0;
                    end
                end
            end

            if (control_internal_commit && (RBCP_ADDR[31:8] == 24'h000002)) begin
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h09))
                    ack_policy <= RBCP_WD[0];
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0b))
                    reorder_enable <= RBCP_WD[0];
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0c))
                    recovery_exit_policy <= RBCP_WD[0];
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0d) && (RBCP_WD <= 8'd32))
                    loss_guard_units <= RBCP_WD;
                if (control_internal_write && (RBCP_ADDR[7:0] == 8'h08) && RBCP_WD[0]) begin
                    snapshot_id <= snapshot_id + 32'd1;
                    core_header_snapshot <= {
                        rx_frames, rx_bad_frames, rx_dropped, bad_ip, bad_transport,
                        bad_sequence, bad_ack, retransmits, tx_frames, tx_overflows,
                        snd_una, snd_nxt, rcv_nxt, tx_written, tx_acked,
                        {5'd0, tcp_state, 5'd0, dup_acks, peer_window_raw},
                        cwnd, {rto_ms, wadr_local_reg[15:0]}, underflows, snapshot_id + 32'd1
                    };
                    lite_snap_id <= lite_snap_id + 32'd1;
                    lite_snapshot <= {
                        32'h5232_534e,
                        lite_snap_id + 32'd1,
                        {4'd0, window_scale_enabled, in_recovery, rto_active, USER_TX_AFULL, 2'd0, state, 5'd0, tcp_state, 4'd0, own_window_shift},
                        {need_syn, retx_ready, probe_due, rto_ready, data_ready, ack_ready, need_ack, ack_coalesce, 4'd0, retries, peer_window_raw},
                        snd_una,
                        snd_nxt,
                        tx_written,
                        tx_acked,
                        peer_window,
                        cwnd,
                        rcv_nxt,
                        receive_window,
                        {{(32-RX_ADDR_BITS){1'b0}}, wadr_local_reg},
                        {{(32-RX_ADDR_BITS){1'b0}}, USER_RX_RADR},
                        last_accepted_ack,
                        {rx_zero_win_acks, rto_ms}
                    };
                end
                if (ENABLE_DIAGNOSTICS != 0) begin
                    if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0a) && RBCP_WD[0]) begin
                        rx_old_segments <= 32'd0;
                        rx_future_segments <= 32'd0;
                        rx_other_segments <= 32'd0;
                        first_bad_valid <= 1'b0;
                        first_bad_seq <= 32'd0;
                        first_bad_nxt <= 32'd0;
                        first_bad_last <= 32'd0;
                        first_bad_meta <= 32'd0;
                        first_bad_ms <= 32'd0;
                        first_bad_id <= 32'd0;
                        first_bad_ack <= 32'd0;
                        tx_timeout_events <= 32'd0;
                        tx_fast_events <= 32'd0;
                        tx_partial_events <= 32'd0;
                        pure_ack_descriptors <= 32'd0;
                        duplicate_ack_descriptors <= 32'd0;
                        last_ack_valid <= 1'b0;
                        last_ack_value <= 32'd0;
                        last_ack_window <= 16'd0;
                        reorder_stored <= 32'd0;
                        reorder_full <= 32'd0;
                        reorder_replayed <= 32'd0;
                        reorder_retired <= 32'd0;
                        reorder_highwater <= 32'd0;
                        recovery_exits <= 32'd0;
                        burst_wait_cycles <= 32'd0;
                        rto_replays <= 32'd0;
                        guard_clear_statistics <= 1'b1;
                        rx_diagnostic_clear <= 1'b1;
                        rx_first_full_context <= 32'd0;
                    end
                    if (control_internal_write && (RBCP_ADDR[7:0] == 8'h08) && RBCP_WD[0]) begin
                        ownership_snapshot <= {32'h41335631, control_admitted, control_published, control_aborted,
                            control_rejected, builder_cancelled, queued_tcp_cancelled, 29'd0, control_input_error, control_occupied};
                        guard_snapshot <= {24'd0, loss_guard_units, 15'd0, guard_pending, guard_age,
                            guard_armed, guard_cancelled, guard_confirmed, guard_max_age,
                            guard_first_una, guard_first_nxt, guard_first_cwnd, guard_first_flight,
                            guard_peak_duplicates, guard_aborted,
                            rto_cursor, rto_pipe, rto_replays, 31'd0, rto_active,
                            rx_full_drops, rx_format_drops, {2'd0, rx_words_hw14, 9'd0, rx_queue_highwater}, rx_first_full_context};
                        diagnostic_ext_snapshot <= {srtt8, rttvar4,
                            peer_window, {27'd0, window_scale_enabled, peer_window_shift}, flight, TX_FLIGHT_CAP,
                            {{(32-RX_ADDR_BITS){1'b0}}, rx_occupied}, receive_window,
                            {{(32-RX_ADDR_BITS){1'b0}}, wadr_local_reg}, {{(32-RX_ADDR_BITS){1'b0}}, USER_RX_RADR},
                            last_advertised_right, {12'd0, own_window_shift, receive_wire_window},
                            rx_old_segments, rx_future_segments, rx_other_segments, first_bad_seq, first_bad_nxt, first_bad_last,
                            first_bad_meta, first_bad_ms, tx_timeout_events, tx_fast_events, tx_partial_events,
                            pure_ack_descriptors, duplicate_ack_descriptors, {31'd0, ack_policy}, first_bad_id, first_bad_ack,
                            reorder_stored, reorder_full, reorder_replayed, reorder_retired, reorder_highwater,
                            {{(31-REORDER_SLOT_BITS){1'b0}}, reorder_count}, {31'd0, reorder_enable},
                            {31'd0, recovery_exit_policy}, {31'd0, burst_active}, burst_budget, recovery_exits, burst_wait_cycles};
                    end
                end
            end

            if ((tcp_state != ESTABLISHED) || connection_abort) begin
                delivery_state <= D_IDLE;
            end else case (delivery_state)
                D_IDLE: if (delivery_start_safe && reorder_enable && reorder_scan_pending && (reorder_count != 0) &&
                            (!reorder_head_valid || seq_le(reorder_head_seq, rcv_nxt)) && (receive_window != 32'd0)) begin
                    reorder_scan_steps <= {(REORDER_SLOT_BITS+1){1'b0}};
                    reorder_scan_min_valid <= 1'b0;
                    reorder_scan_dirty <= 1'b0;
                    delivery_state <= D_SCAN;
                end
                D_SCAN: if (scan_pass_exhausted) begin
                    reorder_scan <= {REORDER_SLOT_BITS{1'b0}};
                    reorder_scan_pending <= scan_restart_required;
                    reorder_head_valid <= !scan_restart_required && reorder_scan_min_valid;
                    reorder_head_seq <= reorder_scan_min_seq;
                    delivery_state <= D_IDLE;
                end else begin
                    reorder_scan <= target_scan_slot;
                    reorder_scan_steps <= next_scan_steps_ext[REORDER_SLOT_BITS:0];
                    reorder_checked_slot <= target_scan_slot;
                    reorder_checked_valid <= 1'b1;
                    reorder_checked_seq <= reorder_seq[target_scan_slot];
                    reorder_checked_length <= reorder_length[target_scan_slot];
                    reorder_checked_offset <= reorder_offset[target_scan_slot];
                    reorder_checked_fin <= reorder_fin[target_scan_slot];
                    delivery_state <= D_MATCH;
                end
                D_MATCH: if (delivery_waits_for_writer) begin
                    // Hold selected slot until direct application copy releases the writer.
                end else begin
                    reorder_scan <= reorder_scan + 1'b1;
                    reorder_scan_steps <= reorder_scan_steps + 1'b1;
                    delivery_state <= D_SCAN;
                    if (reorder_checked_valid && seq_lt(rcv_nxt, reorder_checked_seq) &&
                        (!reorder_scan_min_valid || seq_lt(reorder_checked_seq, reorder_scan_min_seq))) begin
                        reorder_scan_min_seq <= reorder_checked_seq;
                        reorder_scan_min_valid <= 1'b1;
                    end
                    if (reorder_scan_steps == REORDER_SLOTS - 1) begin
                        reorder_scan_pending <= scan_restart_required;
                        delivery_state <= D_IDLE;
                        reorder_head_valid <= !scan_restart_required && reorder_scan_min_valid;
                        reorder_head_seq <= reorder_scan_min_seq;
                        if (!scan_restart_required && reorder_checked_valid && seq_lt(rcv_nxt, reorder_checked_seq) &&
                            (!reorder_scan_min_valid || seq_lt(reorder_checked_seq, reorder_scan_min_seq))) begin
                            reorder_head_seq <= reorder_checked_seq;
                            reorder_head_valid <= 1'b1;
                        end
                    end
                    if (reorder_checked_valid && seq_le(cached_end, rcv_nxt)) begin
                        reorder_count <= reorder_count - 1'b1;
                        reorder_head_valid <= 1'b0;
                        if (ENABLE_DIAGNOSTICS != 0) reorder_retired <= reorder_retired + 1'b1;
                        if (reorder_count == 1) begin
                            reorder_scan_pending <= 1'b0;
                            delivery_state <= D_IDLE;
                        end
                    end else if (reorder_checked_valid && seq_le(reorder_checked_seq, rcv_nxt)) begin
                        if ((cached_remaining == 32'd0) && reorder_checked_fin && (receive_window != 32'd0)) begin
                            rcv_nxt <= rcv_nxt + 1'b1;
                            tcp_state <= CLOSE_WAIT;
                            need_ack <= 1'b1;
                            ack_coalesce <= 1'b0;
                            app_quiet <= 8'd0;
                            reorder_count <= reorder_count - 1'b1;
                            reorder_head_valid <= 1'b0;
                            if (ENABLE_DIAGNOSTICS != 0) reorder_replayed <= reorder_replayed + 1'b1;
                            reorder_scan_pending <= 1'b0;
                            delivery_state <= D_IDLE;
                        end else if (cached_accept != 32'd0) begin
                            delivery_left <= cached_accept[15:0];
                            delivery_total <= cached_accept[15:0];
                            delivery_fin <= cached_accept_fin && (cached_accept == cached_remaining);
                            delivery_release <= (cached_accept == cached_remaining) && (!reorder_checked_fin || cached_accept_fin);
                            cache_read_addr <= {8'd0, reorder_checked_offset} + cached_skip[10:0];
                            delivery_state <= D_REQ;
                        end else begin
                            reorder_scan <= reorder_checked_slot;
                            reorder_scan_pending <= 1'b1;
                            delivery_state <= D_IDLE;
                        end
                    end
                end
                D_REQ: begin
                    cache_read_addr <= cache_read_addr + {7'd0, copy_n};
                    delivery_state <= D_COPY;
                end
                D_COPY: begin
                    USER_RX_WENB <= copy_mask;
                    USER_RX_WDAT <= copy_word;
                    pending_write_bytes <= copy_n;
                    delivery_left <= delivery_left - {12'd0, copy_n};
                    cache_read_addr <= cache_read_addr +
                        (((delivery_left - {12'd0, copy_n}) > 16'd8) ? 11'd8 : (delivery_left[10:0] - {7'd0, copy_n}));
                    if (delivery_left == {12'd0, copy_n})
                        delivery_state <= D_COMMIT;
                end
                D_COMMIT: begin
                    rcv_nxt <= rcv_nxt + {16'd0, delivery_total} + {31'd0, delivery_fin};
                    need_ack <= 1'b1;
                    ack_segments <= (ack_segments < 2'd2) ? (ack_segments + 1'b1) : 2'd2;
                    ack_coalesce <= (delivery_total == peer_mss) && !delivery_fin &&
                        (next_receive_window >= {16'd0, peer_mss});
                    if (delivery_fin) begin
                        tcp_state <= CLOSE_WAIT;
                        app_quiet <= 8'd0;
                    end
                    reorder_scan_pending <= (reorder_count != 0);
                    delivery_state <= D_IDLE;
                    if (delivery_release) begin
                        reorder_count <= reorder_count - 1'b1;
                        reorder_head_valid <= 1'b0;
                        if (ENABLE_DIAGNOSTICS != 0) reorder_replayed <= reorder_replayed + 1'b1;
                        if (reorder_count == 1) reorder_scan_pending <= 1'b0;
                    end else begin
                        reorder_scan <= reorder_checked_slot;
                    end
                end
                default: delivery_state <= D_IDLE;
            endcase

            case (state)
                IDLE: if (rx_available && !bg_active) begin
                    packet_length <= rx_length;
                    packet_ip_valid <= rx_ip_valid;
                    packet_l4_valid <= rx_l4_valid;
                    packet_is_arp_req <= rx_is_arp_req;
                    packet_is_ipv4_dst <= rx_is_ipv4_dst;
                    packet_ipv4_hdr_ok <= rx_ipv4_hdr_ok;
                    packet_is_tcp_port <= rx_is_tcp_port;
                    packet_is_rbcp_port <= rx_is_rbcp_port;
                    src_mac <= rx_src_mac;
                    src_ip <= rx_src_ip;
                    ip_length <= rx_ip_length;
                    src_port <= rx_src_port;
                    seg_seq <= rx_seg_seq;
                    seg_ack <= rx_seg_ack;
                    hdr46_49 <= rx_hdr46_49;
                    if (ENABLE_DIAGNOSTICS != 0) packet_ip_id <= rx_ip_id;
                    rx_read_addr <= 11'd50;
                    if (!ack_policy) ack_coalesce <= 1'b0;
                    state <= R_CHECK;
                end
                R_CHECK: begin
                    state <= RELEASE;
                    if (common_tcp) begin
                        ack_only_mode <= 1'b0;
                        state <= R_ACK;
                    end else if (packet_is_arp_req && (packet_length >= 12'd42)) begin
                        tx_kind <= KIND_ARP;
                        out_mac <= src_mac;
                        out_ip <= src_ip;
                        out_payload <= 16'd0;
                        state <= T_SETUP;
                        rx_pop <= 1'b1;
                    end else if (packet_is_ipv4_dst) begin
                        state <= R_IP;
                    end
                end
                R_IP: begin
                    if ((packet_length < 12'd34) || !packet_ipv4_hdr_ok ||
                        (ip_length < 16'd20) || (ip_length > 16'd1500) ||
                        ({4'd0, packet_length} < 16'd14 + ip_length) || !packet_ip_valid) begin
                        bad_ip <= bad_ip + 1'b1;
                        state <= RELEASE;
                    end else if (packet_is_tcp_port && (ip_length >= 16'd40)) begin
                        state <= R_TCP;
                    end else if (packet_is_rbcp_port && (ip_length >= 16'd36)) begin
                        state <= R_UDP;
                    end else begin
                        state <= RELEASE;
                    end
                end
                R_TCP: begin
                    if ((tcp_header_length < 8'd20) || (tcp_header_length > 8'd60) ||
                        (ip_length < 16'd20 + {8'd0, tcp_header_length}) ||
                        !packet_l4_valid || seg_flags[5]) begin
                        bad_transport <= bad_transport + 1'b1;
                        state <= RELEASE;
                    end else begin
                        parsed_mss <= 16'd536;
                        parsed_window_scale <= 1'b0;
                        parsed_window_shift <= 4'd0;
                        option_index <= 8'd54;
                        option_end <= 8'd34 + tcp_header_length;
                        if (tcp_header_length == 8'd20) begin
                            state <= R_DECIDE;
                        end else begin
                            rx_read_addr <= 11'd54;
                            state <= R_OPT_REQ;
                        end
                    end
                end
                R_OPT_REQ: state <= R_OPTIONS;
                R_OPTIONS: begin
                    if ((option_index >= option_end) || (option_byte0 == 8'd0)) begin
                        state <= R_DECIDE;
                    end else if (option_byte0 == 8'd1) begin
                        if (option_index + 8'd1 >= option_end) begin
                            state <= R_DECIDE;
                        end else begin
                            option_index <= option_index + 8'd1;
                            rx_read_addr <= {3'd0, option_index + 8'd1};
                            state <= R_OPT_REQ;
                        end
                    end else if ((option_index + 8'd1 >= option_end) || (option_byte1 < 8'd2) ||
                                 (option_next > {1'b0, option_end})) begin
                        bad_transport <= bad_transport + 1'b1;
                        state <= RELEASE;
                    end else begin
                        if ((option_byte0 == 8'd2) && (option_byte1 == 8'd4) &&
                            ({option_byte2, option_byte3} == 16'd0)) begin
                            bad_transport <= bad_transport + 1'b1;
                            state <= RELEASE;
                        end else if ((option_byte0 == 8'd3) && seg_flags[1] && (option_byte1 != 8'd3)) begin
                            bad_transport <= bad_transport + 1'b1;
                            state <= RELEASE;
                        end else begin
                            if ((option_byte0 == 8'd2) && (option_byte1 == 8'd4))
                                parsed_mss <= ({option_byte2, option_byte3} < 16'd1460) ? {option_byte2, option_byte3} : 16'd1460;
                            if ((option_byte0 == 8'd3) && seg_flags[1]) begin
                                parsed_window_scale <= 1'b1;
                                parsed_window_shift <= (option_byte2 > 8'd14) ? 4'd14 : option_byte2[3:0];
                            end
                            if (option_next[7:0] >= option_end) begin
                                state <= R_DECIDE;
                            end else begin
                                option_index <= option_next[7:0];
                                rx_read_addr <= {3'd0, option_next[7:0]};
                                state <= R_OPT_REQ;
                            end
                        end
                    end
                end
                R_DECIDE: begin
                    sched_hold <= 1'b1;
                    state <= RELEASE;
                    if (tcp_state == LISTEN) begin
                        if ((seg_flags & 8'h17) == 8'h02) begin
                            peer_mac <= src_mac;
                            peer_ip <= src_ip;
                            peer_port <= src_port;
                            peer_window <= {16'd0, seg_window};
                            peer_window_raw <= seg_window;
                            window_scale_enabled <= parsed_window_scale;
                            peer_window_shift <= parsed_window_shift;
                            peer_mss <= parsed_mss;
                            cwnd <= {16'd0, parsed_mss};
                            ssthresh <= TX_FLIGHT_CAP;
                            ca_credit <= 32'd0;
                            in_recovery <= 1'b0;
                            partial_seen <= 1'b0;
                            recover_end <= next_isn + 1'b1;
                            recovery_boundary_passed <= 1'b0;
                            rto_active <= 1'b0;
                            rto_cursor <= next_isn + 1'b1;
                            burst_active <= 1'b0;
                            burst_budget <= 32'd0;
                            irs <= seg_seq;
                            rcv_nxt <= seg_seq + 1'b1;
                            data_base <= next_isn + 1'b1 - INITIAL_STREAM_OFFSET;
                            snd_una <= next_isn;
                            snd_nxt <= next_isn + 1'b1;
                            tx_acked <= INITIAL_STREAM_OFFSET;
                            snd_wl1 <= seg_seq;
                            snd_wl2 <= 32'd0;
                            tcp_state <= SYN_RCVD;
                            need_syn <= 1'b1;
                            need_ack <= 1'b0;
                            need_retx <= 1'b0;
                            ack_coalesce <= 1'b0;
                            ack_segments <= 2'd0;
                            dup_acks <= 3'd0;
                            retries <= 4'd0;
                            rto_ms <= 16'd1000;
                            persist_ms <= 16'd1000;
                            persist_stamp <= ms_now;
                            retry_stamp <= ms_now;
                            rtt_start <= ms_now;
                            rtt_end_seq <= next_isn + 1'b1;
                            rtt_active <= 1'b1;
                            rtt_valid <= 1'b0;
                            app_quiet <= 8'd0;
                            rx_zero_win_acks <= 16'd0;
                            ack_only_mode <= 1'b0;
                        end
                    end else if (tuple_match) begin
                        if (seg_flags[2]) begin
                            if (seg_seq == rcv_nxt) begin
                                tcp_state <= LISTEN;
                                need_ack <= 1'b0;
                                need_syn <= 1'b0;
                                need_retx <= 1'b0;
                                tx_flush <= 1'b1;
                            end else if (!seq_lt(seg_seq, rcv_nxt) && seq_lt(seg_seq, rcv_nxt + receive_window)) begin
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
                            end
                        end else if ((tcp_state == SYN_RCVD) && seg_flags[1] && (seg_seq == irs)) begin
                            need_syn <= 1'b1;
                        end else if (seg_flags[1]) begin
                            need_ack <= 1'b1;
                            ack_coalesce <= 1'b0;
                            sequence_event(2'd3);
                        end else if (seg_flags[4]) begin
                            if (seq_lt(snd_nxt, seg_ack) || ((tcp_state == SYN_RCVD) && (seg_ack != snd_nxt))) begin
                                bad_ack <= bad_ack + 1'b1;
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
                            end else if (!segment_acceptable) begin
                                sequence_event(((seg_span != 32'd0) && seq_lt(seg_last, rcv_nxt)) ? 2'd1 : 2'd3);
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
                                if (zero_win_ack_ok) begin
                                    ack_only_mode <= 1'b1;
                                    rx_zero_win_acks <= (rx_zero_win_acks == 16'hffff) ? 16'hffff : (rx_zero_win_acks + 16'd1);
                                    state <= R_ACK;
                                end
                            end else begin
                                ack_only_mode <= 1'b0;
                                state <= R_ACK;
                            end
                        end
                    end
                end
                R_ACK: begin
                    sched_hold <= 1'b1;
                    ack_only_mode <= 1'b0;
                    last_accepted_ack <= seg_ack;
                    state <= ack_only_mode ? RELEASE : R_DATA;
                    if (!seq_lt(seg_ack, snd_una) && !seq_lt(snd_nxt, seg_ack) &&
                        !seq_lt(seg_seq, snd_wl1) && ((seg_seq != snd_wl1) || !seq_lt(seg_ack, snd_wl2))) begin
                        peer_window <= segment_window_bytes;
                        peer_window_raw <= seg_window;
                        snd_wl1 <= (ack_only_mode && seq_lt(rcv_nxt, seg_seq)) ? rcv_nxt : seg_seq;
                        snd_wl2 <= seg_ack;
                        if (seg_window != 16'd0) begin
                            persist_ms <= 16'd1000;
                            persist_stamp <= ms_now;
                            if ((peer_window == 32'd0) && (snd_una != snd_nxt) && (seg_ack == snd_una)) begin
                                need_retx <= 1'b1;
                                retry_stamp <= ms_now;
                                rtt_active <= 1'b0;
                            end
                        end
                    end
                    if (tcp_state == SYN_RCVD) begin
                        tcp_state <= ESTABLISHED;
                        snd_una <= seg_ack;
                        tx_acked <= INITIAL_STREAM_OFFSET;
                        retries <= 4'd0;
                        dup_acks <= 3'd0;
                    end else if (seq_lt(snd_una, seg_ack)) begin
                        snd_una <= seg_ack;
                        if (seq_lt(recover_end, seg_ack)) recovery_boundary_passed <= 1'b1;
                        tx_acked <= ((tcp_state == LAST_ACK) && (seg_ack == snd_nxt)) ? tx_written : (seg_ack - data_base);
                        retry_stamp <= ms_now;
                        retries <= 4'd0;
                        dup_acks <= 3'd0;
                        need_retx <= 1'b0;
                        if (rto_active) begin
                            if (seq_lt(rto_cursor, seg_ack)) rto_cursor <= seg_ack;
                            if (seg_ack == snd_nxt) rto_active <= 1'b0;
                        end
                        rto_ms <= min32(32'd60000, (((srtt8 >> 3) + rttvar4) > 32'd1000) ? ((srtt8 >> 3) + rttvar4) : 32'd1000);
                        if (in_recovery) begin
                            ca_credit <= 32'd0;
                            if (seq_lt(seg_ack, recover_end)) begin
                                need_retx <= 1'b1;
                                rtt_active <= 1'b0;
                                partial_seen <= 1'b1;
                                if (ENABLE_DIAGNOSTICS != 0) tx_partial_events <= tx_partial_events + 1'b1;
                                cwnd <= min32(TX_FLIGHT_CAP, (partial_window < {16'd0, peer_mss}) ? {16'd0, peer_mss} : partial_window);
                                if (partial_seen) retry_stamp <= retry_stamp;
                            end else begin
                                in_recovery <= 1'b0;
                                partial_seen <= 1'b0;
                                if (ENABLE_DIAGNOSTICS != 0) recovery_exits <= recovery_exits + 1'b1;
                                if (recovery_exit_policy) begin
                                    cwnd <= ssthresh;
                                    burst_budget <= {16'd0, peer_mss} << 1;
                                    burst_active <= (flight_after_ack + ({16'd0, peer_mss} << 1)) < ssthresh;
                                end else begin
                                    cwnd <= min32(ssthresh, ((flight_after_ack > {16'd0, peer_mss}) ? flight_after_ack : {16'd0, peer_mss}) + {16'd0, peer_mss});
                                    burst_active <= 1'b0;
                                    burst_budget <= 32'd0;
                                end
                            end
                        end else if (cwnd < ssthresh) begin
                            cwnd <= min32(TX_FLIGHT_CAP, cwnd + min32(seg_ack - snd_una, {16'd0, peer_mss}));
                        end else if (ca_credit + (seg_ack - snd_una) >= cwnd) begin
                            cwnd <= min32(TX_FLIGHT_CAP, cwnd + {16'd0, peer_mss});
                            ca_credit <= 32'd0;
                        end else begin
                            ca_credit <= ca_credit + (seg_ack - snd_una);
                        end
                        if (!in_recovery && burst_active) begin
                            if (flight_after_ack + burst_refill >= cwnd) begin
                                burst_active <= 1'b0;
                                burst_budget <= 32'd0;
                            end else begin
                                burst_budget <= burst_refill;
                            end
                        end
                        if ((tcp_state == LAST_ACK) && (seg_ack == snd_nxt)) begin
                            tcp_state <= LISTEN;
                            state <= RELEASE;
                            need_ack <= 1'b0;
                        end
                    end else if (!ack_only_mode && (seg_ack == snd_una) && (snd_nxt != snd_una) && (payload_length == 16'd0) &&
                                 (seg_window == peer_window_raw) && (seg_window != 16'd0) && !seg_flags[0]) begin
                        if (dup_acks < 3'd3) dup_acks <= dup_acks + 1'b1;
                        if (in_recovery) begin
                            cwnd <= min32(TX_FLIGHT_CAP, cwnd + {16'd0, peer_mss});
                        end else if (!rto_active && (dup_acks == 3'd2) && recovery_boundary_passed && !guard_eligible) begin
                            if (ENABLE_DIAGNOSTICS != 0) tx_fast_events <= tx_fast_events + 1'b1;
                            need_retx <= 1'b1;
                            retry_stamp <= ms_now;
                            rtt_active <= 1'b0;
                            recover_end <= snd_nxt;
                            in_recovery <= 1'b1;
                            partial_seen <= 1'b0;
                            recovery_boundary_passed <= 1'b0;
                            burst_active <= 1'b0;
                            burst_budget <= 32'd0;
                            ssthresh <= recovery_threshold;
                            cwnd <= min32(TX_FLIGHT_CAP, recovery_threshold + ({16'd0, peer_mss} * 3));
                            ca_credit <= 32'd0;
                        end
                    end
                    if (rtt_active && seq_le(rtt_end_seq, seg_ack)) begin
                        rtt_active <= 1'b0;
                        rtt_valid <= 1'b1;
                        if (!rtt_valid) begin
                            srtt8 <= (ms_now - rtt_start + 32'd1) << 3;
                            rttvar4 <= (ms_now - rtt_start + 32'd1) << 1;
                        end else begin
                            srtt8 <= srtt8 - (srtt8 >> 3) + (ms_now - rtt_start + 32'd1);
                            rttvar4 <= rttvar4 - (rttvar4 >> 2) +
                                (((srtt8 >> 3) > (ms_now - rtt_start + 32'd1)) ?
                                 ((srtt8 >> 3) - (ms_now - rtt_start + 32'd1)) :
                                 ((ms_now - rtt_start + 32'd1) - (srtt8 >> 3)));
                        end
                    end
                end
                R_DATA: begin
                    state <= RELEASE;
                    if (tcp_state == ESTABLISHED) begin
                        if (seq_lt(rcv_nxt, seg_seq)) begin
                            if ((payload_length != 16'd0) || seg_flags[0]) begin
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
                                sequence_event(2'd2);
                                if (reorder_enable && ((future_bytes != 32'd0) || future_fin)) begin
                                    pending_cache_seq <= seg_seq;
                                    pending_cache_addr <= 11'd34 + {3'd0, tcp_header_length};
                                    copy_left <= future_bytes[15:0];
                                    copy_total <= future_bytes[15:0];
                                    copy_fin <= future_fin;
                                    state <= R_REORDER_ALLOC;
                                end
                            end
                        end else if (copy_from_cache && ((payload_length != 16'd0) || seg_flags[0])) begin
                            need_ack <= 1'b1;
                            ack_coalesce <= 1'b0;
                            if ((accept_bytes != 32'd0) || ((following_bytes == 32'd0) && seg_flags[0] && (receive_window != 32'd0))) begin
                                pending_cache_seq <= rcv_nxt;
                                pending_cache_addr <= 11'd34 + {3'd0, tcp_header_length} + skip_bytes[10:0];
                                copy_left <= accept_bytes[15:0];
                                copy_total <= accept_bytes[15:0];
                                copy_fin <= seg_flags[0] && (accept_bytes == following_bytes) && (receive_window > following_bytes);
                                state <= R_REORDER_ALLOC;
                            end
                        end else if (following_bytes != 32'd0) begin
                            need_ack <= 1'b1;
                            ack_coalesce <= 1'b0;
                            if (accept_bytes != 32'd0) begin
                                copy_left <= accept_bytes[15:0];
                                copy_total <= accept_bytes[15:0];
                                copy_fin <= seg_flags[0] && (accept_bytes == following_bytes);
                                rx_read_addr <= 11'd34 + {3'd0, tcp_header_length} + skip_bytes[10:0];
                                state <= R_COPY_REQ;
                            end
                        end else if (seg_flags[0]) begin
                            rcv_nxt <= rcv_nxt + 1'b1;
                            tcp_state <= CLOSE_WAIT;
                            need_ack <= 1'b1;
                            ack_coalesce <= 1'b0;
                            app_quiet <= 8'd0;
                        end
                    end else if ((payload_length != 16'd0) || seg_flags[0]) begin
                        need_ack <= 1'b1;
                        ack_coalesce <= 1'b0;
                    end
                end
                R_REORDER_ALLOC: begin
                    if (reorder_count == REORDER_SLOTS) begin
                        if (ENABLE_DIAGNOSTICS != 0) reorder_full <= reorder_full + 1'b1;
                        state <= RELEASE;
                    end else if (!reorder_valid[reorder_alloc]) begin
                        reorder_store_slot <= reorder_alloc;
                        reorder_alloc <= reorder_alloc + 1'b1;
                        reorder_seq[reorder_alloc] <= pending_cache_seq;
                        reorder_length[reorder_alloc] <= copy_total;
                        reorder_offset[reorder_alloc] <= pending_cache_addr[2:0];
                        reorder_fin[reorder_alloc] <= copy_fin;
                        bg_read_addr <= {pending_cache_addr[10:3], 3'b000};
                        bg_write_addr <= 11'd0;
                        bg_left <= copy_total + {13'd0, pending_cache_addr[2:0]};
                        bg_state <= (copy_total == 16'd0) ? BG_COMMIT : BG_REQUEST;
                        state <= IDLE;
                    end
                end
                R_COPY_REQ: begin
                    rx_read_addr <= rx_read_addr + {7'd0, copy_n};
                    state <= R_COPY_WRITE;
                end
                R_COPY_WRITE: begin
                    USER_RX_WENB <= copy_mask;
                    USER_RX_WDAT <= copy_word;
                    pending_write_bytes <= copy_n;
                    copy_left <= copy_left - {12'd0, copy_n};
                    rx_read_addr <= rx_read_addr +
                        (((copy_left - {12'd0, copy_n}) > 16'd8) ? 11'd8 : (copy_left[10:0] - {7'd0, copy_n}));
                    if (copy_left == {12'd0, copy_n})
                        state <= R_COPY_END;
                end
                R_COPY_END: begin
                    rcv_nxt <= rcv_nxt + {16'd0, copy_total} + {31'd0, copy_fin};
                    need_ack <= 1'b1;
                    ack_segments <= (ack_segments < 2'd2) ? (ack_segments + 1'b1) : 2'd2;
                    ack_coalesce <= (copy_total == peer_mss) && !copy_fin &&
                        (next_receive_window >= {16'd0, peer_mss});
                    if (copy_fin) begin
                        tcp_state <= CLOSE_WAIT;
                        app_quiet <= 8'd0;
                    end
                    reorder_scan_pending <= (reorder_count != 0);
                    rx_pop <= 1'b1;
                    state <= RELEASE_WAIT;
                end
                RELEASE: begin
                    rx_pop <= 1'b1;
                    state <= RELEASE_WAIT;
                end
                RELEASE_WAIT: state <= IDLE;
                R_UDP: begin
                    if ((udp_wire_len != ip_length - 16'd20) || (ip_length > 16'd291) ||
                        ((udp_wire_csum != 16'd0) && !packet_l4_valid) ||
                        (rbcp_ver != 8'hff) || ((rbcp_cmd != 8'h80) && (rbcp_cmd != 8'hc0)) ||
                        ((rbcp_cmd == 8'h80) ? (ip_length != 16'd36 + {8'd0, rbcp_len}) : (ip_length != 16'd36))) begin
                        bad_transport <= bad_transport + 1'b1;
                        state <= RELEASE;
                    end else if (!control_request_ready) begin
                        control_request_reject <= 1'b1;
                        state <= RELEASE;
                    end else begin
                        control_request_valid <= 1'b1;
                        state <= RELEASE;
                        if ((rbcp_cmd == 8'h80) && (rbcp_len != 8'd0)) begin
                            control_fill_left <= rbcp_len;
                            rx_read_addr <= 11'd50;
                            state <= R_CONTROL_REQ;
                        end
                    end
                end
                R_CONTROL_REQ: begin
                    rx_read_addr <= rx_read_addr + 11'd1;
                    state <= R_CONTROL_COPY;
                end
                R_CONTROL_COPY: begin
                    control_body_valid <= 1'b1;
                    control_body_data <= rx_word[7:0];
                    control_fill_left <= control_fill_left - 8'd1;
                    rx_read_addr <= rx_read_addr + 11'd1;
                    if (control_fill_left == 8'd1)
                        state <= RELEASE;
                end
                T_SETUP: if (builder_ready && !builder_valid && !tx_flush) begin
                    sched_hold <= 1'b1;
                    builder_valid <= 1'b1;
                    state <= T_WAIT;
                    control_last_grant <= 1'b0;
                end
                T_WAIT: state <= IDLE;
                default: state <= IDLE;
            endcase

            if (bg_active && (tcp_state != ESTABLISHED) && (bg_state != BG_POP_WAIT)) begin
                rx_pop <= 1'b1;
                bg_state <= BG_POP_WAIT;
                cache_write_en <= 1'b0;
            end else case (bg_state)
                BG_REQUEST: begin
                    if (bg_left > 16'd16)
                        bg_read_addr <= bg_read_addr + 11'd16;
                    bg_state <= BG_COPY;
                end
                BG_COPY: begin
                    cache_write_en <= 1'b1;
                    cache_write_addr <= bg_write_addr;
                    cache_write_data <= rx_aligned128;
                    bg_write_addr <= bg_write_addr + 11'd16;
                    if (bg_left <= 16'd16) begin
                        bg_left <= 16'd0;
                        bg_state <= BG_COMMIT;
                    end else begin
                        bg_left <= bg_left - 16'd16;
                        if (bg_left > 16'd32)
                            bg_read_addr <= bg_read_addr + 11'd16;
                    end
                end
                BG_COMMIT: if (bg_commit) begin
                    reorder_count <= reorder_count + 1'b1;
                    reorder_scan_pending <= 1'b1;
                    reorder_head_valid <= 1'b0;
                    if (ENABLE_DIAGNOSTICS != 0) begin
                        reorder_stored <= reorder_stored + 1'b1;
                        if (reorder_count + 1'b1 > reorder_highwater)
                            reorder_highwater <= {{(31-REORDER_SLOT_BITS){1'b0}}, reorder_count + 1'b1};
                    end
                    rx_pop <= 1'b1;
                    bg_state <= BG_POP_WAIT;
                end
                BG_POP_WAIT: bg_state <= BG_IDLE;
                default: begin end
            endcase

            if (((delivery_state == D_SCAN) || (delivery_state == D_MATCH)) &&
                (bg_commit || (state == R_COPY_END)))
                reorder_scan_dirty <= 1'b1;
        end
    end
endmodule
