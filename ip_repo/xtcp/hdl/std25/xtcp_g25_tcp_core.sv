// Unified Parameterized 25G XTCP Transport Engine (XTCP-25G-STD R6 Edition, Rev 36 / 28).
//   1. Upgrade default TX_ADDR_BITS 19 -> 20 (Hybrid 1 MiB tx_store: 128 RAMB36E2 + 16 URAM288, TX_FLIGHT_CAP = 1,048,320 B = 116 Jumbo MSS)
//      + LISTEN-writable 0x0260 tx_flight_mss_cfg knob (0 DSP): eliminates the 5.96% cwnd_short BDP ceiling under E810 126 us Bulk ITR + Linux sk_backlog;
//   2. Raise credit_threshold to min(half_rx_size, 2 * peer_mss) per RFC 1122 §4.2.3.3: eliminates commit_win_step 1-cycle rebound duplicate window-update ACKs;
//   3. Upgrade OOO reorder buffer REORDER_SLOT_BITS 7 -> 8 (512 KiB / 16 URAM288, 256-slot 4-way 64-cycle LUTRAM, 255 usable slots & 255 usable 2-KiB pages)
//      + multi-hole (>=4 holes) remerge_active first-island SACK reporting whenever pre_rem_seq is uncovered by sack_b[0..2];
//   4. Add 0x03E0..0x03EF 32-bit non-wrapping data_psh_frames & pure_ack_frames extension block while preserving 0x0340..0x039F 100% byte-for-byte compatibility
//      + pre-register R_DATA -> pre_target_rcv arithmetic for clean >195.3125 MHz timing closure.
module xtcp_g25_tcp_core #(
    parameter [47:0] LOCAL_MAC = 48'h025100030001,
    parameter [31:0] LOCAL_IP = 32'hc0a80a0a,
    parameter [15:0] TCP_PORT = 16'd24, RBCP_PORT = 16'd4660,
    parameter integer CLOCK_HZ = 195312500,
    parameter integer IP_MTU = 1500,
    parameter [7:0] CORE_REVISION = 8'd28,
    parameter integer TICK_CYCLES = CLOCK_HZ / 1000,
    parameter [31:0] ISN_BASE = 32'h52440000,
    parameter integer RX_ADDR_BITS = 19,
    parameter integer TX_ADDR_BITS = 20,
    parameter integer FRONT_DESC_BITS = 8,
    parameter integer FRONT_WORD_BITS = 13,
    parameter integer ACK_POLICY_DEFAULT = 1,
    parameter integer REORDER_DEFAULT = 1,
    parameter integer RECOVERY_EXIT_DEFAULT = 1,
    parameter integer LOSS_GUARD_DEFAULT = 24,
    parameter integer REORDER_SLOT_BITS = 8,
    parameter integer ENABLE_DIAGNOSTICS = 0,
    parameter integer RX_WINDOW_CAP = (RX_ADDR_BITS >= 19) ? 491520 : ((1 << RX_ADDR_BITS) - 16),
    parameter [31:0] INITIAL_STREAM_OFFSET = 0
)(
    input wire XGMII_CLOCK, RSTs, LINE_CLOCK, LINE_RST,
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
    input wire [127:0] USER_TX_D,
    input wire [4:0] USER_TX_B,
    output wire USER_TX_AFULL,
    input wire [RX_ADDR_BITS-1:0] USER_RX_SIZE, USER_RX_RADR,
    output wire USER_RX_CLR_ENB,
    input wire USER_RX_CLR_REQ,
    (* keep = "true", max_fanout = 16 *) output reg [RX_ADDR_BITS-1:0] USER_RX_WADR,
    output reg [15:0] USER_RX_WENB,
    output reg [127:0] USER_RX_WDAT
);
    wire clk = XGMII_CLOCK;
    (* max_fanout = 128 *) reg rst = 1'b1;
    always @(posedge clk) rst <= RSTs;
    assign APP_RESET_OUT = rst;

    localparam integer FRAME_BYTES = IP_MTU + 14;
    localparam integer FRAME_BITS = $clog2(FRAME_BYTES + 1);
    localparam integer REORDER_OFFSET_BITS = (IP_MTU > 1500) ? 14 : 11;
    localparam [15:0] LOCAL_MSS = IP_MTU - 40;
    localparam integer US4_CYCLES = (CLOCK_HZ >= 250000) ? (CLOCK_HZ / 250000) : 1;
    localparam integer US4_SUB_BITS = $clog2(US4_CYCLES + 1);

    function automatic seq_lt(input [31:0] a, b);
        seq_lt = $signed(a - b) < 0;
    endfunction
    function automatic seq_le(input [31:0] a, b);
        seq_le = $signed(a - b) <= 0;
    endfunction
    function automatic [31:0] min32(input [31:0] a, b);
        min32 = (a < b) ? a : b;
    endfunction
    function automatic [31:0] net32(input [31:0] w);
        net32 = {w[7:0], w[15:8], w[23:16], w[31:24]};
    endfunction

    wire [127:0] mac_rx_data, mac_tx_data;
    wire [15:0] mac_rx_keep, mac_tx_keep;
    wire mac_rx_valid, mac_rx_last, mac_rx_bad, mac_tx_valid, mac_tx_last, mac_tx_ready;
    wire mac_underflow, rx_bridge_overflow;

    xtcp_g25_wide_mac_bridge #(
        .IP_MTU(IP_MTU)
    ) line_mac (
        .line_clk(LINE_CLOCK), .line_rst(LINE_RST), .core_clk(clk), .core_rst(RSTs),
        .rxd(XGMII_RXD), .rxc(XGMII_RXC), .txd(XGMII_TXD), .txc(XGMII_TXC),
        .rx_data(mac_rx_data), .rx_keep(mac_rx_keep), .rx_valid(mac_rx_valid),
        .rx_last(mac_rx_last), .rx_bad(mac_rx_bad),
        .tx_data(mac_tx_data), .tx_keep(mac_tx_keep), .tx_valid(mac_tx_valid),
        .tx_last(mac_tx_last), .tx_ready(mac_tx_ready),
        .rx_overflow_event(rx_bridge_overflow), .tx_underflow_event(mac_underflow)
    );

    reg rx_bridge_drop_seen;
    always @(posedge clk) begin
        if (rst) rx_bridge_drop_seen <= 1'b0;
        else if (rx_bridge_overflow) rx_bridge_drop_seen <= 1'b1;
    end

    localparam [2:0] LISTEN=3'd0, SYN_RCVD=3'd1, ESTABLISHED=3'd2, CLOSE_WAIT=3'd3, LAST_ACK=3'd4;
    reg [2:0] tcp_state;
    assign USER_SESSION_ESTABLISHED = (tcp_state >= ESTABLISHED);
    assign USER_SESSION_CLOSE_REQ = (tcp_state == CLOSE_WAIT) || (tcp_state == LAST_ACK);
    assign USER_RX_CLR_ENB = (tcp_state == LISTEN) || (tcp_state == SYN_RCVD);

    localparam [5:0] IDLE=6'd0, R_CHECK=6'd1, R_IP=6'd2, R_TCP=6'd3, R_OPT_REQ0=6'd4, R_OPT_REQ1=6'd5,
                     R_OPTIONS=6'd6, R_DECIDE=6'd7, R_ACK=6'd8, R_DATA=6'd9,
                     R_COPY_REQ0=6'd10, R_COPY_REQ1=6'd11, R_COPY_WRITE=6'd12, R_COPY_END=6'd13,
                     RELEASE=6'd14, RELEASE_WAIT=6'd15, R_UDP=6'd16,
                     R_CONTROL_REQ0=6'd17, R_CONTROL_REQ1=6'd18, R_CONTROL_COPY=6'd19,
                     T_SETUP=6'd20, R_REORDER_ALLOC=6'd21, T_WAIT=6'd22,
                     R_FAST_SACK_WAIT=6'd23, R_FAST_SACK=6'd24,
                     R_OPT_SACK_REQ0=6'd25, R_OPT_SACK_REQ1=6'd26, R_OPT_SACK=6'd27,
                     R_DATA_PREP=6'd28;
    reg [5:0] state;

    localparam [2:0] BG_IDLE=3'd0, BG_REQ0=3'd1, BG_REQ1=3'd2, BG_COPY=3'd3, BG_COMMIT=3'd4, BG_POP_WAIT=3'd5;
    reg [2:0] bg_state;
    reg [FRAME_BITS-1:0] bg_read_addr;
    reg [15:0] bg_left, bg_total;
    wire bg_active = (bg_state != BG_IDLE);
    wire bg_owns_ingress = (bg_state == BG_REQ0) || (bg_state == BG_REQ1) ||
                           (bg_state == BG_COPY) || (bg_state == BG_POP_WAIT);
    wire [4:0] bg_n = (bg_left > 16'd16) ? 5'd16 : bg_left[4:0];

    wire rx_available;
    wire [FRAME_BITS-1:0] rx_length;
    reg rx_pop;
    reg [FRAME_BITS-1:0] rx_read_addr;
    reg [15:0] copy_left, copy_total;
    reg copy_fin;
    wire [4:0] copy_n;

    wire direct_early_pop = (state == R_COPY_WRITE) && (copy_left == {11'd0, copy_n});
    wire bg_early_pop = (bg_state == BG_COPY) && (bg_left == {11'd0, bg_n}) && (tcp_state == ESTABLISHED);
    wire rx_pop_comb = rx_pop || direct_early_pop || bg_early_pop;

    wire [63:0] rx_word;
    wire [127:0] rx_word128;
    wire [47:0] rx_src_mac;
    wire [31:0] rx_src_ip, rx_seg_seq, rx_seg_ack, rx_hdr46_49;
    wire [15:0] rx_ip_length, rx_src_port, rx_ip_id;
    wire rx_is_arp_req, rx_is_ipv4_dst, rx_ipv4_hdr_ok, rx_is_tcp_port, rx_is_rbcp_port;
    wire rx_ip_valid, rx_l4_valid;
    wire [31:0] rx_frames, rx_bad_frames, rx_dropped, rx_full_drops, rx_format_drops;
    reg rx_diagnostic_clear;
    wire [FRONT_DESC_BITS:0] rx_queue_used, rx_queue_highwater;
    wire [FRONT_WORD_BITS:0] rx_words_highwater;
    wire rx_full_start;
    reg [31:0] rx_first_full_context;

    wire [FRAME_BITS-1:0] mux_rx_read_addr = bg_owns_ingress ? bg_read_addr :
        (((state == IDLE) || (state == R_COPY_END)) ? {{(FRAME_BITS-6){1'b0}}, 6'd54} : rx_read_addr);

    xtcp_g25_wide_frame_rx #(
        .SLOT_BITS(FRONT_DESC_BITS),
        .DATA_WORD_BITS(FRONT_WORD_BITS),
        .MAX_FRAME_BYTES(FRAME_BYTES),
        .LOCAL_MAC(LOCAL_MAC),
        .LOCAL_IP(LOCAL_IP),
        .TCP_PORT(TCP_PORT),
        .RBCP_PORT(RBCP_PORT),
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) packets (
        .clk(clk), .rst(rst), .clear_statistics(rx_diagnostic_clear),
        .s_data(mac_rx_data), .s_keep(mac_rx_keep),
        .s_valid(mac_rx_valid), .s_last(mac_rx_last), .s_bad(mac_rx_bad),
        .available(rx_available), .frame_length(rx_length), .pop(rx_pop_comb),
        .read_addr(mux_rx_read_addr),
        .read_data(rx_word), .read_data128(rx_word128),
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
    wire [FRAME_BITS-1:0] tx_write_addr;
    wire [127:0] tx_write_data;
    wire [FRAME_BITS-1:0] tx_length;
    wire tx_busy, tx_done;

    xtcp_g25_frame_tx #(
        .FRAME_BITS(FRAME_BITS),
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) transmitter (
        .clk(clk), .rst(rst), .flush(tx_flush), .write_en(tx_write_en), .write_addr(tx_write_addr),
        .write_data(tx_write_data), .start(tx_start), .length(tx_length), .frame_kind(tx_frame_kind),
        .cancelled_count(queued_tcp_cancelled), .busy(tx_busy), .done(tx_done),
        .m_data(mac_tx_data), .m_keep(mac_tx_keep), .m_valid(mac_tx_valid),
        .m_last(mac_tx_last), .m_ready(mac_tx_ready)
    );

    wire [31:0] tx_written, tx_overflows;
    reg [31:0] tx_acked;
    localparam [31:0] TX_FLIGHT_CAP_MAX = (32'd1 << TX_ADDR_BITS) - 32'd256;
    reg [7:0] tx_flight_mss_cfg;
    reg [31:0] eff_tx_flight_cap_q;
    reg cap_calc_busy;
    reg [7:0] cap_calc_k;
    reg [31:0] cap_calc_m, cap_calc_acc;
    wire [31:0] TX_FLIGHT_CAP = eff_tx_flight_cap_q;
    localparam integer TX_ROW_BITS = TX_ADDR_BITS - 4;
    wire [4*TX_ROW_BITS-1:0] store_read_row_bus;
    wire [127:0] store_word;

    function automatic [TX_ROW_BITS-1:0] calc_row3_hdr20(input [31:0] seq_v, base_v);
        reg [TX_ADDR_BITS-1:0] off_m6;
        begin
            off_m6 = seq_v[TX_ADDR_BITS-1:0] - base_v[TX_ADDR_BITS-1:0] - {{(TX_ADDR_BITS-3){1'b0}}, 3'd6};
            calc_row3_hdr20 = off_m6[TX_ADDR_BITS-1:4];
        end
    endfunction

    xtcp_g25_tx_store #(
        .ADDR_BITS(TX_ADDR_BITS),
        .INITIAL_OFFSET(INITIAL_STREAM_OFFSET),
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) retained (
        .clk(clk), .clear(rst || (tcp_state < ESTABLISHED)),
        .enabled(USER_SESSION_ESTABLISHED), .data(USER_TX_D), .bytes(USER_TX_B),
        .acknowledged(tx_acked), .written(tx_written), .afull(USER_TX_AFULL),
        .read_row_bus(store_read_row_bus), .read_data(store_word), .overflow_count(tx_overflows)
    );

    // Exact 1 ms wall clock + 4 us microsecond clock (0 DSP)
    localparam integer TICK_REMAINDER = (TICK_CYCLES == CLOCK_HZ / 1000) ? (CLOCK_HZ % 1000) : 0;
    localparam integer TICK_WIDTH = $clog2(TICK_CYCLES + 2);
    reg [TICK_WIDTH-1:0] tick_count;
    reg [9:0] tick_fraction;
    wire [10:0] next_fraction = {1'b0, tick_fraction} + TICK_REMAINDER[10:0];
    wire long_tick = (next_fraction >= 11'd1000);
    reg [31:0] ms_now;
    reg [US4_SUB_BITS-1:0] us4_sub;
    reg [15:0] us4_now;
    always @(posedge clk) begin
        if (rst) begin
            tick_count <= {TICK_WIDTH{1'b0}};
            ms_now <= 32'd0;
            tick_fraction <= 10'd0;
            us4_sub <= {US4_SUB_BITS{1'b0}};
            us4_now <= 16'd0;
        end else begin
            if (tick_count == (TICK_CYCLES - 1) + long_tick) begin
                tick_count <= {TICK_WIDTH{1'b0}};
                ms_now <= ms_now + 1'b1;
                tick_fraction <= long_tick ? (next_fraction - 11'd1000) : next_fraction[9:0];
            end else begin
                tick_count <= tick_count + 1'b1;
            end
            if (us4_sub == (US4_CYCLES - 1)) begin
                us4_sub <= {US4_SUB_BITS{1'b0}};
                us4_now <= us4_now + 16'd1;
            end else begin
                us4_sub <= us4_sub + 1'b1;
            end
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

    reg rto_active, window_replay_only;
    reg [31:0] rto_cursor, rto_replays;
    reg [31:0] burst_budget, recovery_exits;
    reg [31:0] recover_end;
    reg recovery_boundary_passed;

    reg [3:0] retries;
    reg [15:0] rto_ms, persist_ms;
    reg [31:0] retry_stamp, persist_stamp;
    reg [31:0] srtt8, rttvar4, rtt_start, rtt_end_seq;
    reg [15:0] rtt_start_u4;
    reg [18:0] srtt_u4_x8;
    reg [17:0] rttvar_u4_x4;
    reg rtt_active, rtt_valid;
    reg [7:0] app_quiet;
    reg need_ack, need_syn, need_retx;
    reg ack_coalesce;
    reg ack_policy;
    localparam integer ACK_DELAY_CLOCKS = (CLOCK_HZ + 249999) / 250000;
    reg [$clog2(ACK_DELAY_CLOCKS+2)-1:0] ack_delay_count;
    reg [1:0] ack_segments;
    reg [15:0] last_advertised_window;
    reg [31:0] last_advertised_right;

    // Bidirectional RFC 2018 3-block MRU SACK + RFC 2883 one-shot D-SACK + 16-bit adaptive SRTT+RTTVAR loss_guard
    reg sack_enabled, parsed_sack_ok;
    reg [2:0] sack_b_valid;
    reg [31:0] sack_b_left[0:2];
    reg [31:0] sack_b_right[0:2];
    reg sack_ack_pending;
    reg [31:0] sack_cand_left, sack_cand_right;
    reg dsack_pending;
    reg [31:0] dsack_left, dsack_right;
    reg [2:0] psh_seg_cnt;
    reg stall_credit_psh_q, stall_supply_psh_q;

    reg pkt_sack_seen;
    reg [31:0] pkt_min_sack_left, pkt_min_sack_right, pkt_sacked_raw;
    reg [2:0] fast_sack_rem;
    reg fast_sack_first;
    reg [7:0] opt_sack_after;

    reg rx_sack_valid, sack_retx_active;
    reg [31:0] rx_sack_left, rx_sack_right, rx_sacked_bytes, sack_retx_cursor;

    reg guard_pending;
    reg [31:0] guard_una;
    reg [15:0] guard_timer;
    reg [US4_SUB_BITS-1:0] guard_sub;

    wire [15:0] srtt_u4 = srtt_u4_x8[18:3];
    wire [15:0] rttvar_u4 = rttvar_u4_x4[17:2];
    wire [15:0] rtt_guard_u4 = rtt_valid ? (srtt_u4 + rttvar_u4) : 16'd0;
    wire [15:0] eff_guard_u4 = ({8'd0, loss_guard_units} > rtt_guard_u4) ? {8'd0, loss_guard_units} : rtt_guard_u4;
    reg [15:0] eff_guard_u4_q;
    wire [15:0] rtt_sample_u4_raw = us4_now - rtt_start_u4;
    wire [15:0] rtt_sample_u4 = (rtt_sample_u4_raw == 16'd0) ? 16'd1 : rtt_sample_u4_raw;
    wire [15:0] rtt_err_u4 = (srtt_u4 > rtt_sample_u4) ? (srtt_u4 - rtt_sample_u4) : (rtt_sample_u4 - srtt_u4);

    // Physical decoupling between internal wadr_local_reg and external USER_RX_WADR (max_fanout=16)
    localparam integer LOCAL_WINDOW_SHIFT = (RX_ADDR_BITS > 16) ? (RX_ADDR_BITS - 16) : 0;
    localparam [31:0] UNSCALED_RX_CAP = (RX_WINDOW_CAP < 65520) ? RX_WINDOW_CAP : 65520;
    wire [3:0] own_window_shift = window_scale_enabled ? LOCAL_WINDOW_SHIFT[3:0] : 4'd0;

    reg [RX_ADDR_BITS-1:0] wadr_local_reg;
    reg [RX_ADDR_BITS-1:0] user_rx_radr_q, user_rx_size_q;
    reg [RX_ADDR_BITS-1:0] rx_free;
    reg large_rx_window, extended_rx_window;
    reg [4:0] pending_write_bytes;
    reg [15:0] uncommitted_written_q;

    wire [RX_ADDR_BITS-1:0] rx_occupied = wadr_local_reg - user_rx_radr_q;
    wire [RX_ADDR_BITS-1:0] effective_wadr = wadr_local_reg + {{(RX_ADDR_BITS-5){1'b0}}, pending_write_bytes};
    wire [RX_ADDR_BITS-1:0] raw_occupied = effective_wadr - user_rx_radr_q;

    wire [31:0] selected_large_cap = extended_rx_window ? RX_WINDOW_CAP : min32(RX_WINDOW_CAP, 32'd458752);
    wire [31:0] selected_rx_cap = (RX_ADDR_BITS >= 19) ?
        (large_rx_window ? selected_large_cap : min32(RX_WINDOW_CAP, 32'd229376)) : RX_WINDOW_CAP;
    wire [31:0] receive_capacity = window_scale_enabled ? selected_rx_cap : UNSCALED_RX_CAP;
    localparam [31:0] WIN_QUANT_MASK = (32'd1 << LOCAL_WINDOW_SHIFT) - 32'd1;
    reg [RX_ADDR_BITS-1:0] adv_size_cap_q;
    reg [31:0] receive_window_q, promised_ceil_q;
    reg [31:0] accept_window_q, advertised_bytes_q;
    reg [15:0] syn_window_q;
    reg [31:0] max_wire_right, max_wire_right_p7;
    wire [31:0] receive_window = receive_window_q;
    wire [31:0] raw_wire_bytes_s2 = window_scale_enabled ? (receive_window_q & ~WIN_QUANT_MASK) : receive_window_q;
    wire [31:0] target_win_bytes_s2 = (raw_wire_bytes_s2 >= promised_ceil_q) ? raw_wire_bytes_s2 : promised_ceil_q;
    wire [31:0] rx_free32 = {{(32-RX_ADDR_BITS){1'b0}}, rx_free};
    wire [31:0] phys_wire_cap_s2 = window_scale_enabled ?
        min32(rx_free32 & ~WIN_QUANT_MASK, 32'h0000_ffff << LOCAL_WINDOW_SHIFT) :
        min32(rx_free32, 32'd65535);
    wire [31:0] advertised_bytes_s2 = (target_win_bytes_s2 <= phys_wire_cap_s2) ? target_win_bytes_s2 : phys_wire_cap_s2;
    wire [31:0] accept_window_s2 = (target_win_bytes_s2 <= rx_free32) ? target_win_bytes_s2 : rx_free32;
    wire [31:0] advertised_bytes = advertised_bytes_q;
    wire [15:0] receive_wire_window = window_scale_enabled ?
        (advertised_bytes_q >> LOCAL_WINDOW_SHIFT) : advertised_bytes_q[15:0];
    wire [31:0] accept_window = accept_window_q;
    wire [15:0] syn_window = syn_window_q;
    wire [RX_ADDR_BITS-1:0] half_rx_size = user_rx_size_q >> 1;
    wire [31:0] peer_mss_x2 = {15'd0, peer_mss, 1'b0};
    wire [31:0] credit_threshold = ({{(32-RX_ADDR_BITS){1'b0}}, half_rx_size} < peer_mss_x2) ?
        ((half_rx_size != {RX_ADDR_BITS{1'b0}}) ? {{(32-RX_ADDR_BITS){1'b0}}, half_rx_size} : 32'd1) :
        peer_mss_x2;
    wire [31:0] receive_right = rcv_nxt + advertised_bytes_q;
    wire [31:0] accept_right = rcv_nxt + accept_window_q;

    // 2-stage pipelined TX scheduler credit & SACK effective pipe (Timing-clean at 195.3125 MHz)
    wire [31:0] flight = snd_nxt - snd_una;
    wire [31:0] flight_data = (tcp_state == LAST_ACK) ? 32'd0 : flight;
    wire [31:0] send_limit = min32(peer_window, cwnd);
    reg [31:0] tx_end_seq;
    always @(posedge clk) tx_end_seq <= data_base + tx_written;
    wire [31:0] unsent = tx_end_seq - snd_nxt;

    wire [31:0] sack_hole_rem_comb = (sack_retx_active && rx_sack_valid && seq_lt(sack_retx_cursor, rx_sack_left)) ?
        (rx_sack_left - sack_retx_cursor) : 32'd0;
    wire [31:0] flight_less_sack_comb = (flight > rx_sacked_bytes) ? (flight - rx_sacked_bytes) : 32'd0;
    wire [31:0] peer_win_end_comb = snd_una + peer_window;
    wire [31:0] sack_win_avail_comb = seq_lt(sack_retx_cursor, peer_win_end_comb) ?
        (peer_win_end_comb - sack_retx_cursor) : 32'd0;
    wire [31:0] sack_win_cap_w = min32({16'd0, peer_mss}, min32(sack_hole_rem_comb, sack_win_avail_comb));
    reg [31:0] eff_pipe_sack_q, unsent_q;
    reg [15:0] sack_win_cap_q;
    reg sack_pipe_hold;

    wire [31:0] eff_pipe = rx_sack_valid ? eff_pipe_sack_q : flight;
    wire [31:0] avail_rwin_comb = (peer_window > flight) ? (peer_window - flight) : 32'd0;
    wire [31:0] avail_cwnd_comb = (cwnd > eff_pipe) ? (cwnd - eff_pipe) : 32'd0;
    wire [15:0] avail_rwin16 = (|avail_rwin_comb[31:16]) ? 16'hffff : avail_rwin_comb[15:0];
    wire [15:0] avail_cwnd16 = (|avail_cwnd_comb[31:16]) ? 16'hffff : avail_cwnd_comb[15:0];
    wire [15:0] avail_win16 = (avail_rwin16 < avail_cwnd16) ? avail_rwin16 : avail_cwnd16;
    // Do not slice full MSS packets into sub-MSS runts during burst_active pacing
    wire burst_allow = !burst_active || (burst_budget >= {16'd0, peer_mss}) || (unsent < {16'd0, peer_mss});
    wire [15:0] burst_cap_mss = burst_allow ? peer_mss : 16'd0;
    wire [15:0] cap_unsent16 = (unsent < {16'd0, burst_cap_mss}) ? unsent[15:0] : burst_cap_mss;
    wire [15:0] new_length16_w = (cap_unsent16 < avail_win16) ? cap_unsent16 : avail_win16;
    wire [15:0] sack_cwnd16 = (avail_cwnd_comb != 32'd0) ? avail_cwnd16 :
        ((sack_retx_cursor == snd_una) ? peer_mss : 16'd0);
    wire [15:0] sack_retx_len16_w = (sack_win_cap_q < sack_cwnd16) ? sack_win_cap_q : sack_cwnd16;
    wire [31:0] replay_credit = min32({16'd0, peer_mss}, flight_data);
    wire [31:0] rto_pipe = rto_active ? (rto_cursor - snd_una) : 32'd0;
    wire [31:0] rto_credit = (send_limit > rto_pipe) ? (send_limit - rto_pipe) : 32'd0;

    reg [15:0] new_length_q, replay_length_q, rto_length_q, rto_first_length_q, sack_retx_len_q;
    reg sched_hold;

    // 2-cycle R_ACK -> cwnd/recovery & dup-ACK update pipeline (preserves 195.3125 MHz WNS margin)
    reg cwnd_upd_pending, dup_upd_pending, dup_pkt_sack_q, dup_pure_ok_q, dup_sack_hint_q;
    reg [31:0] peer_mss_x3_q;
    reg [31:0] ack_adv_q, flight_after_q, partial_def_q, ack_seg_q, ack_min_sack_left_q, ack_rec_thresh_q;
    reg ack_ge_mss_q, ack_is_partial_q, ack_was_rec_q, ack_pkt_sack_q, ack_sack_hint_q;
    wire [31:0] partial_win_q = partial_def_q + (ack_ge_mss_q ? {16'd0, peer_mss} : 32'd0);
    wire [31:0] burst_refill_q = min32(TX_FLIGHT_CAP, burst_budget + ack_adv_q + {16'd0, peer_mss});

    // Always-on lifetime telemetry counters & atomic RBCP snapshots
    reg [31:0] bad_ip, bad_transport, bad_sequence, bad_ack, retransmits, tx_frames, underflows;
    reg [639:0] core_header_snapshot;
    reg [191:0] guard_short_snapshot;
    reg [127:0] reorder_snapshot;
    reg [127:0] ext_reorder_snapshot;
    reg [127:0] page_reorder_snapshot;
    reg [255:0] cycle_telemetry_snapshot;
    reg [127:0] ext_cycle_snapshot;
    reg [511:0] lite_snapshot;
    reg [31:0] snapshot_id, lite_snap_id, last_accepted_ack;
    reg [15:0] rx_zero_win_acks, sack_multi_frames;
    reg [35:0] cyc_est_acc, cyc_rx_unread_acc, cyc_tx_afull_acc, cyc_not_ready_room_acc;
    reg [35:0] cyc_cwnd_short_acc, cyc_rwin_short_acc, cyc_tx_wait_acc;
    reg [15:0] cur_tx_gap_us4, max_tx_gap_us4;
    reg [31:0] data_psh_frames, pure_ack_frames;
    reg [US4_SUB_BITS-1:0] cur_tx_gap_sub;
    reg cyc_est_q, cyc_rx_ge_mss_q, cyc_afull_q, cyc_not_ready_room_q;
    reg cyc_cwnd_lt_mss_q, cyc_rwin_lt_mss_q, cyc_tx_wait_q, cyc_gap_act_q, cyc_data_fire_q;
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
            8'd5: diagnostic_byte = 8'd12;
            8'd6: diagnostic_byte = 8'd0;
            8'd7: diagnostic_byte = CORE_REVISION;
            8'd9: diagnostic_byte = {7'd0, ack_policy};
            8'd11: diagnostic_byte = {7'd0, reorder_enable};
            8'd12: diagnostic_byte = {7'd0, recovery_exit_policy};
            8'd13: diagnostic_byte = loss_guard_units;
            8'd14: diagnostic_byte = {7'd0, rx_bridge_drop_seen};
            8'd15: diagnostic_byte = {5'd0, extended_rx_window, 1'b0, large_rx_window};
            8'd96: diagnostic_byte = tx_flight_mss_cfg;
            default: if ((RBCP_ADDR[7:0] >= 8'd16) && (RBCP_ADDR[7:0] < 8'd96))
                diagnostic_byte = core_header_snapshot[639 - 8 * (RBCP_ADDR[7:0] - 8'd16) -: 8];
        endcase
    end

    // Pre-decoded header registers & R_DATA timing pre-registers
    reg [FRAME_BITS-1:0] packet_length, r_hdr_off_q;
    reg packet_ip_valid, packet_l4_valid;
    reg packet_is_arp_req, packet_is_ipv4_dst, packet_ipv4_hdr_ok;
    reg packet_is_tcp_port, packet_is_rbcp_port;
    reg [47:0] src_mac;
    reg [31:0] src_ip, seg_seq, seg_ack, hdr46_49;
    reg [31:0] r_skip_bytes_q, r_following_bytes_q, r_future_gap_q, r_seg_end_q;
    reg [15:0] ip_length, src_port, fast_bg_len_ub_q, payload_len_fast_q;
    reg [31:0] future_gap_fast_q;
    reg fast_prefetch_ok, bg_prefetch_ok, seg_gt_rcv_fast_q;

    wire [7:0] seg_flags = hdr46_49[23:16];
    wire [15:0] seg_window = hdr46_49[15:0];
    wire [7:0] tcp_header_length = {2'd0, hdr46_49[31:28], 2'd0};
    wire [15:0] payload_length = ip_length - 16'd20 - {8'd0, tcp_header_length};
    wire [31:0] seg_end_seq = seg_seq + {16'd0, payload_length};

    // UDP/RBCP header aliases on bytes 38..49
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
    // Monotonic promised/wire-window acceptance boundary (accept_window / accept_right)
    wire seg_first_in_window = !seq_lt(seg_seq, rcv_nxt) && seq_lt(seg_seq, accept_right);
    wire seg_last_in_window = !seq_lt(seg_last, rcv_nxt) && seq_lt(seg_last, accept_right);
    wire segment_acceptable = (seg_span == 32'd0) ?
        ((accept_window == 32'd0) ? (seg_seq == rcv_nxt) : seg_first_in_window) :
        ((accept_window != 32'd0) && (seg_first_in_window || seg_last_in_window));
    wire zero_win_ack_ok = (tcp_state >= ESTABLISHED) && ((seg_flags & 8'h07) == 8'd0) &&
        !seq_lt(seg_ack, snd_una) && !seq_lt(snd_nxt, seg_ack) &&
        (((accept_window == 32'd0) && (payload_length == 16'd0) &&
          !seq_lt(seg_seq, rcv_nxt - 32'd1) && seq_le(seg_seq, rcv_nxt + RX_WINDOW_CAP)) ||
         ((seg_seq == (rcv_nxt - 32'd1)) && (payload_length <= 16'd1)));

    wire common_tcp_base = packet_is_ipv4_dst && ({2'd0, packet_length} >= 16'd54) &&
        packet_ipv4_hdr_ok && (ip_length >= 16'd40) && (ip_length <= IP_MTU[15:0]) &&
        ({{(16-FRAME_BITS){1'b0}}, packet_length} >= (16'd14 + ip_length)) && packet_ip_valid &&
        packet_is_tcp_port && packet_l4_valid &&
        ((seg_flags & 8'h36) == 8'h10) && tuple_match && (tcp_state == ESTABLISHED) &&
        segment_acceptable && !seq_lt(snd_nxt, seg_ack);
    wire common_tcp = common_tcp_base && (tcp_header_length == 8'd20);
    wire common_tcp_sack = common_tcp_base && sack_enabled &&
        (ip_length >= (16'd20 + {8'd0, tcp_header_length})) &&
        ((tcp_header_length == 8'd32) || (tcp_header_length == 8'd40) ||
         (tcp_header_length == 8'd48) || (tcp_header_length == 8'd56));

    wire [31:0] recovery_threshold = ((flight >> 1) > ({16'd0, peer_mss} << 1)) ?
        (flight >> 1) : ({16'd0, peer_mss} << 1);
    wire [31:0] peer_mss_x3 = ({16'd0, peer_mss} << 1) + {16'd0, peer_mss};
    wire [31:0] ack_advanced = seg_ack - snd_una;
    wire [31:0] partial_deflated = (cwnd > ack_advanced) ? (cwnd - ack_advanced) : 32'd0;
    wire [31:0] flight_after_ack = snd_nxt - seg_ack;
    wire [31:0] eff_wl1_seq = seq_lt(rcv_nxt, seg_seq) ? rcv_nxt : seg_seq;

    // 256-slot (default REORDER_SLOT_BITS=8, 255 usable) Out-of-Order Metadata in 4-Banked 4-Slot/Cycle Distributed LUTRAM
    // (64-cycle full sweep = 0.33 us!) backed by 16-URAM288 (512 KiB, 255 usable 2-KiB pages) Dynamic Page Pool.
    localparam integer REORDER_SLOTS = 1 << REORDER_SLOT_BITS;
    localparam integer REORDER_MAX_OCC = (REORDER_SLOTS >= 256) ? 255 : REORDER_SLOTS;
    localparam integer REORDER_MAX_PAGES = (REORDER_SLOTS >= 256) ? 255 : 128;
    localparam integer QUAD_BITS = REORDER_SLOT_BITS - 2;
    localparam integer REORDER_QUADS = 1 << QUAD_BITS;
    (* ram_style = "distributed" *) reg [80:0] reorder_tag_mem_b0[0:REORDER_QUADS-1];
    (* ram_style = "distributed" *) reg [80:0] reorder_tag_mem_b1[0:REORDER_QUADS-1];
    (* ram_style = "distributed" *) reg [80:0] reorder_tag_mem_b2[0:REORDER_QUADS-1];
    (* ram_style = "distributed" *) reg [80:0] reorder_tag_mem_b3[0:REORDER_QUADS-1];
    initial begin
        for (integer ti = 0; ti < REORDER_QUADS; ti = ti + 1) begin
            reorder_tag_mem_b0[ti] = 81'd0;
            reorder_tag_mem_b1[ti] = 81'd0;
            reorder_tag_mem_b2[ti] = 81'd0;
            reorder_tag_mem_b3[ti] = 81'd0;
        end
    end
    reg [REORDER_SLOTS-1:0] reorder_valid;
    reg [REORDER_SLOT_BITS:0] reorder_count;
    reg [REORDER_SLOT_BITS-1:0] reorder_alloc, reorder_store_slot;
    reg reorder_tag_we;
    reg [REORDER_SLOT_BITS-1:0] reorder_tag_wslot;
    reg [80:0] reorder_tag_wdata;
    reg [31:0] reorder_stored, reorder_full, reorder_slot_full, reorder_page_full;
    reg [31:0] reorder_replayed, reorder_retired, reorder_highwater;
    reg [31:0] reorder_both_full, reorder_pages_alloc_total, reorder_reject_free_pages_sum;
    reg [7:0]  reorder_pages_highwater, max_reject_free_pages, last_reject_free_pages;
    reg [3:0]  last_alloc_req_pages, last_reject_req_pages;

    // Port A Read: 4-slot/cycle Background SACK island merger & duplicate OOO detector (64 cycles for 256 slots!)
    reg [QUAD_BITS-1:0] bg_scan_idx6;
    reg [QUAD_BITS:0] bg_scan_cnt;
    reg bg_b0_valid_q, bg_b1_valid_q, bg_b2_valid_q, bg_b3_valid_q;
    reg bg_scan_expanded, bg_pass1_done, bg_scan_done, ooo_dup_found, remerge_active;
    reg [31:0] bg_b0_seq_q, bg_b0_end_q, bg_b1_seq_q, bg_b1_end_q, bg_b2_seq_q, bg_b2_end_q, bg_b3_seq_q, bg_b3_end_q;
    reg [15:0] bg_b0_len_q, bg_b1_len_q, bg_b2_len_q, bg_b3_len_q;
    reg bg_b0_fin_q, bg_b1_fin_q, bg_b2_fin_q, bg_b3_fin_q;
    reg [31:0] pending_cache_seq, pending_cache_end, bg_seq, bg_end;
    reg [15:0] pending_cache_len;
    reg pending_cache_fin, bg_fin;
    reg [FRAME_BITS-1:0] pending_cache_addr;

    wire bg_b0_is_dup = bg_b0_valid_q && (bg_state != BG_IDLE) && (bg_end != bg_seq) &&
        seq_le(bg_b0_seq_q, bg_seq) && seq_le(bg_end, bg_b0_end_q) && !bg_b0_fin_q;
    wire bg_b1_is_dup = bg_b1_valid_q && (bg_state != BG_IDLE) && (bg_end != bg_seq) &&
        seq_le(bg_b1_seq_q, bg_seq) && seq_le(bg_end, bg_b1_end_q) && !bg_b1_fin_q;
    wire bg_b2_is_dup = bg_b2_valid_q && (bg_state != BG_IDLE) && (bg_end != bg_seq) &&
        seq_le(bg_b2_seq_q, bg_seq) && seq_le(bg_end, bg_b2_end_q) && !bg_b2_fin_q;
    wire bg_b3_is_dup = bg_b3_valid_q && (bg_state != BG_IDLE) && (bg_end != bg_seq) &&
        seq_le(bg_b3_seq_q, bg_seq) && seq_le(bg_end, bg_b3_end_q) && !bg_b3_fin_q;
    wire bg_b0_touch_l = bg_b0_valid_q && (bg_b0_end_q != bg_b0_seq_q) &&
        seq_lt(bg_b0_seq_q, sack_cand_left) && !seq_lt(bg_b0_end_q, sack_cand_left);
    wire bg_b1_touch_l = bg_b1_valid_q && (bg_b1_end_q != bg_b1_seq_q) &&
        seq_lt(bg_b1_seq_q, sack_cand_left) && !seq_lt(bg_b1_end_q, sack_cand_left);
    wire bg_b2_touch_l = bg_b2_valid_q && (bg_b2_end_q != bg_b2_seq_q) &&
        seq_lt(bg_b2_seq_q, sack_cand_left) && !seq_lt(bg_b2_end_q, sack_cand_left);
    wire bg_b3_touch_l = bg_b3_valid_q && (bg_b3_end_q != bg_b3_seq_q) &&
        seq_lt(bg_b3_seq_q, sack_cand_left) && !seq_lt(bg_b3_end_q, sack_cand_left);
    wire bg_b0_touch_r = bg_b0_valid_q && (bg_b0_end_q != bg_b0_seq_q) &&
        !seq_lt(sack_cand_right, bg_b0_seq_q) && seq_lt(sack_cand_right, bg_b0_end_q);
    wire bg_b1_touch_r = bg_b1_valid_q && (bg_b1_end_q != bg_b1_seq_q) &&
        !seq_lt(sack_cand_right, bg_b1_seq_q) && seq_lt(sack_cand_right, bg_b1_end_q);
    wire bg_b2_touch_r = bg_b2_valid_q && (bg_b2_end_q != bg_b2_seq_q) &&
        !seq_lt(sack_cand_right, bg_b2_seq_q) && seq_lt(sack_cand_right, bg_b2_end_q);
    wire bg_b3_touch_r = bg_b3_valid_q && (bg_b3_end_q != bg_b3_seq_q) &&
        !seq_lt(sack_cand_right, bg_b3_seq_q) && seq_lt(sack_cand_right, bg_b3_end_q);
    wire bg_any_touch = bg_b0_touch_l || bg_b1_touch_l || bg_b2_touch_l || bg_b3_touch_l ||
                        bg_b0_touch_r || bg_b1_touch_r || bg_b2_touch_r || bg_b3_touch_r;

    // Port B Read: 4-slot/cycle Delivery prefix/stale scanner + overlapped next-slot pre-finder (64 cycles for 256 slots!)
    localparam [2:0] D_IDLE=3'd0, D_SCAN=3'd1, D_HOLD=3'd2, D_REQ0=3'd3, D_REQ1=3'd4, D_COPY=3'd5, D_COMMIT=3'd6, D_RETIRE=3'd7;
    reg [2:0] delivery_state;
    reg [15:0] delivery_left, delivery_total;
    reg delivery_fin, delivery_release;
    reg [QUAD_BITS-1:0] d_scan_idx6, d_tag_idx6_q;
    reg [REORDER_SLOT_BITS-1:0] d_checked_slot;
    reg [QUAD_BITS:0] d_scan_steps;
    reg d_b0_valid_q, d_b1_valid_q, d_b2_valid_q, d_b3_valid_q;
    reg d_b0_fin_q, d_b1_fin_q, d_b2_fin_q, d_b3_fin_q, d_checked_fin;
    reg [31:0] d_b0_seq_q, d_b0_end_q, d_b1_seq_q, d_b1_end_q, d_b2_seq_q, d_b2_end_q, d_b3_seq_q, d_b3_end_q;
    reg [31:0] d_checked_seq, d_checked_end;
    reg [15:0] d_b0_len_q, d_b1_len_q, d_b2_len_q, d_b3_len_q, d_checked_len;
    reg [31:0] d_cached_skip_q, d_cached_rem_q;
    reg reorder_scan_pending, reorder_scan_dirty;
    reg reorder_head_valid, d_scan_min_valid;
    reg [31:0] reorder_head_seq, d_scan_min_seq, d_scan_min_end;

    // Overlapped next-contiguous-slot pre-finder + 1-cycle bg_commit snoop running during D_COPY & R_COPY_WRITE
    reg pre_scan_active, pre_hit_valid, pre_rem_valid, pre_hit_fin, d_fast_armed, d_fast_prefetched;
    reg [4:0] d_fast_first_n;
    reg [REORDER_SLOT_BITS-1:0] pre_hit_slot, cache_read_slot;
    reg [31:0] pre_target_rcv, pre_rem_seq, pre_rem_end, pre_hit_seq, pre_hit_end;
    reg [15:0] pre_hit_len, pre_hit_rem;
    reg [REORDER_OFFSET_BITS-1:0] pre_hit_skip;

    reg cache_alloc_req;
    reg [2:0] bg_req_pages_q;
    wire cache_alloc_can_fit, cache_alloc_busy, cache_retire_busy;
    wire [7:0] cache_free_pages;
    wire [7:0] eff_free_pages = (IP_MTU <= 1500) ? (REORDER_MAX_PAGES[7:0] - reorder_count[7:0]) : cache_free_pages;
    wire [7:0] eff_used_pages = REORDER_MAX_PAGES[7:0] - eff_free_pages;
    reg cache_write_en;
    reg [REORDER_OFFSET_BITS-1:0] cache_write_addr, cache_read_addr;
    reg [127:0] cache_write_data;
    reg [15:0] cache_write_keep;
    wire [127:0] cache_read_data;

    wire copy_from_cache = (delivery_state == D_REQ0) || (delivery_state == D_REQ1) ||
                           (delivery_state == D_COPY) || (delivery_state == D_COMMIT);

    // Pre-registered fast-path R_ACK wires (cuts 3 cascaded 32-bit carry chains from rcv_nxt_reg / hdr46_49_reg!)
    wire [31:0] fast_future_room = (accept_window > future_gap_fast_q) ? (accept_window - future_gap_fast_q) : 32'd0;
    wire [31:0] fast_future_bytes = min32({16'd0, payload_len_fast_q}, fast_future_room);
    wire [31:0] fast_inorder_accept = min32({16'd0, payload_len_fast_q}, accept_window);

    wire [31:0] d_full_end = d_checked_end + {31'd0, d_checked_fin};
    // Pre-registered D_HOLD skip/remaining (cuts 2 cascaded 32-bit subtractors off the +0.027 ns worst path!)
    wire [31:0] cached_skip = d_cached_skip_q;
    wire [31:0] cached_remaining = d_cached_rem_q;
    wire [31:0] cached_accept = min32(cached_remaining, accept_window);
    wire cached_accept_fin = d_checked_fin && (accept_window > cached_remaining);

    // Streaming TCP option & SACK block parser
    reg [7:0] option_index, option_end;
    wire [7:0] option_byte0 = rx_word[7:0];
    wire [7:0] option_byte1 = rx_word[15:8];
    wire [7:0] option_byte2 = rx_word[23:16];
    wire [7:0] option_byte3 = rx_word[31:24];
    wire [8:0] option_next = {1'b0, option_index} + {1'b0, option_byte1};

    wire [63:0] cur_sack_64 = ((state == R_FAST_SACK) && fast_sack_first) ? rx_word128[95:32] : rx_word[63:0];
    wire [31:0] in_sack_l = net32(cur_sack_64[31:0]);
    wire [31:0] in_sack_r = net32(cur_sack_64[63:32]);
    wire in_sack_blk_ok = seq_lt(seg_ack, in_sack_l) && seq_lt(in_sack_l, in_sack_r) && seq_le(in_sack_r, snd_nxt);
    wire [31:0] in_sack_blk_len = in_sack_r - in_sack_l;
    reg sack_blk_v_q, sack_blk_ok_q;
    reg [31:0] sack_blk_l_q, sack_blk_r_q, sack_blk_len_q;
    wire pipe_sack_hit = sack_blk_v_q && sack_blk_ok_q;
    wire eff_pkt_sack_seen = pkt_sack_seen || pipe_sack_hit;
    wire pipe_sack_better = pipe_sack_hit && (!pkt_sack_seen ||
        seq_lt(sack_blk_l_q, pkt_min_sack_left) ||
        ((sack_blk_l_q == pkt_min_sack_left) && seq_lt(pkt_min_sack_right, sack_blk_r_q)));
    wire [31:0] eff_pkt_min_l = pipe_sack_better ? sack_blk_l_q : pkt_min_sack_left;
    wire [31:0] eff_pkt_min_r = pipe_sack_better ? sack_blk_r_q : pkt_min_sack_right;
    wire [31:0] eff_pkt_sacked_raw = pkt_sacked_raw + (pipe_sack_hit ? sack_blk_len_q : 32'd0);
    wire [31:0] pkt_sacked_max = eff_pkt_sack_seen ? (snd_nxt - eff_pkt_min_l) : 32'd0;
    wire [31:0] pkt_sacked_clamped = min32(eff_pkt_sacked_raw, pkt_sacked_max);
    wire pkt_sack_3mss = (eff_pkt_sacked_raw >= peer_mss_x3_q) && (pkt_sacked_max >= peer_mss_x3_q);
    wire pkt_sack_loss_hint = eff_pkt_sack_seen &&
        (pkt_sack_3mss || ((eff_pkt_min_r == snd_nxt) && (unsent_q == 32'd0)));
    wire rx_sack_loss_hint = rx_sack_valid && seq_lt(snd_una, rx_sack_left) &&
        ((rx_sacked_bytes >= peer_mss_x3_q) ||
         ((rx_sack_right == snd_nxt) && (unsent_q == 32'd0)));

    reg [15:0] parsed_mss;
    reg parsed_window_scale;
    reg [3:0] parsed_window_shift;
    wire [31:0] segment_window_bytes = {16'd0, seg_window} << peer_window_shift;

    localparam [1:0] KIND_TCP=2'd0, KIND_ARP=2'd1, KIND_UDP=2'd2;
    reg [1:0] tx_kind;
    reg [47:0] out_mac;
    reg [31:0] out_ip, out_seq, out_ack;
    reg [TX_ADDR_BITS-1:0] out_offset_q;
    (* keep = "true", max_fanout = 16 *) reg [TX_ROW_BITS-1:0] out_idle_row3_q [0:3];
    wire [4*TX_ROW_BITS-1:0] out_idle_row3_bus = {out_idle_row3_q[3], out_idle_row3_q[2], out_idle_row3_q[1], out_idle_row3_q[0]};
    reg [31:0] out_sack_l0, out_sack_r0, out_sack_l1, out_sack_r1, out_sack_l2, out_sack_r2;
    reg [15:0] out_port, out_window, out_payload;
    reg [7:0] out_flags, out_tcp_header;
    reg out_sack_perm;
    reg [1:0] out_sack_count;

    wire [4:0] bytes_to_boundary = 5'd16 - {1'b0, effective_wadr[3:0]};
    wire [4:0] copy_room = bytes_to_boundary;
    wire [15:0] app_copy_left = copy_from_cache ? delivery_left : copy_left;
    assign copy_n = (app_copy_left < {11'd0, copy_room}) ? app_copy_left[4:0] : copy_room;
    wire [127:0] copy_input = copy_from_cache ? cache_read_data : rx_word128;

    wire [127:0] copy_ordered;
    generate
        for (genvar k = 0; k < 16; k = k + 1) begin : application_byte_order
            assign copy_ordered[127-k*8 -: 8] = copy_input[8*k +: 8];
        end
    endgenerate
    wire [127:0] copy_word = copy_ordered >> {effective_wadr[3:0], 3'b000};
    wire [15:0] copy_mask = (16'hffff << (5'd16 - copy_n)) >> effective_wadr[3:0];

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

    wire [7:0] control_internal_data =
        (RBCP_ADDR[31:8] == 24'h000002) ? diagnostic_byte :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] < 8'h08)) ?
            guard_short_snapshot[191 - 8 * RBCP_ADDR[7:0] -: 8] :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] >= 8'h40) && (RBCP_ADDR[7:0] < 8'h50)) ?
            guard_short_snapshot[127 - 8 * (RBCP_ADDR[7:0] - 8'h40) -: 8] :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] >= 8'h50) && (RBCP_ADDR[7:0] < 8'h60)) ?
            reorder_snapshot[127 - 8 * (RBCP_ADDR[7:0] - 8'h50) -: 8] :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] >= 8'h60) && (RBCP_ADDR[7:0] < 8'h70)) ?
            ext_reorder_snapshot[127 - 8 * (RBCP_ADDR[7:0] - 8'h60) -: 8] :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] >= 8'h70) && (RBCP_ADDR[7:0] < 8'h80)) ?
            page_reorder_snapshot[127 - 8 * (RBCP_ADDR[7:0] - 8'h70) -: 8] :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] >= 8'h80) && (RBCP_ADDR[7:0] < 8'ha0)) ?
            cycle_telemetry_snapshot[255 - 8 * (RBCP_ADDR[7:0] - 8'h80) -: 8] :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] >= 8'ha0) && (RBCP_ADDR[7:0] < 8'he0)) ?
            lite_snapshot[511 - 8 * (RBCP_ADDR[7:0] - 8'ha0) -: 8] :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] >= 8'he0) && (RBCP_ADDR[7:0] < 8'hf0)) ?
            ext_cycle_snapshot[127 - 8 * (RBCP_ADDR[7:0] - 8'he0) -: 8] : 8'd0;

    reg control_last_grant;
    reg builder_valid;
    reg udp_body_busy;
    wire builder_ready, builder_schedule_ready, builder_published;
    wire [8:0] builder_udp_addr;

    xtcp_g25_packet_builder #(
        .LOCAL_MAC(LOCAL_MAC),
        .LOCAL_IP(LOCAL_IP),
        .TCP_PORT(TCP_PORT),
        .RBCP_PORT(RBCP_PORT),
        .LOCAL_WINDOW_SHIFT(LOCAL_WINDOW_SHIFT),
        .LOCAL_MSS(LOCAL_MSS),
        .FRAME_BITS(FRAME_BITS),
        .TX_ADDR_BITS(TX_ADDR_BITS),
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) builder (
        .clk(clk), .rst(rst), .flush(tx_flush),
        .descriptor_valid(builder_valid), .descriptor_ready(builder_ready), .schedule_ready(builder_schedule_ready),
        .descriptor_kind(tx_kind), .descriptor_mac(out_mac), .descriptor_ip(out_ip),
        .descriptor_seq(out_seq), .descriptor_ack(out_ack), .descriptor_offset({{(32-TX_ADDR_BITS){1'b0}}, out_offset_q}),
        .descriptor_idle_row3_bus(out_idle_row3_bus),
        .descriptor_port(out_port), .descriptor_window(out_window), .descriptor_payload(out_payload),
        .descriptor_flags(out_flags), .descriptor_tcp_header(out_tcp_header),
        .descriptor_sack_perm(out_sack_perm), .descriptor_sack_count(out_sack_count),
        .descriptor_sack_l0(out_sack_l0), .descriptor_sack_r0(out_sack_r0),
        .descriptor_sack_l1(out_sack_l1), .descriptor_sack_r1(out_sack_r1),
        .descriptor_sack_l2(out_sack_l2), .descriptor_sack_r2(out_sack_r2),
        .store_read_row_bus(store_read_row_bus), .store_read_data(store_word),
        .udp_read_addr(builder_udp_addr), .udp_read_data(udp_builder_data),
        .write_en(tx_write_en), .write_addr(tx_write_addr), .write_data(tx_write_data),
        .frame_start(tx_start), .frame_length(tx_length), .frame_busy(tx_busy),
        .published(builder_published), .frame_kind(tx_frame_kind),
        .published_kind(builder_published_kind), .cancelled_count(builder_cancelled)
    );

    xtcp_g25_rbcp_engine #(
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
        .response_length(control_response_length),
        .response_read_addr(builder_udp_addr), .response_read_data(udp_builder_data),
        .RBCP_ACT(RBCP_ACT), .RBCP_ADDR(RBCP_ADDR), .RBCP_WE(RBCP_WE), .RBCP_RE(RBCP_RE), .RBCP_WD(RBCP_WD),
        .RBCP_ACK(RBCP_ACK), .RBCP_RD(RBCP_RD),
        .internal_commit(control_internal_commit), .internal_write(control_internal_write),
        .internal_read_data(control_internal_data),
        .admitted_count(control_admitted), .published_count(control_published),
        .aborted_count(control_aborted), .rejected_count(control_rejected),
        .occupied(control_occupied), .input_contract_error(control_input_error)
    );

    wire direct_copy_owned = (state == R_COPY_REQ0) || (state == R_COPY_REQ1) ||
                             (state == R_COPY_WRITE) || (state == R_COPY_END);
    wire writer_busy_for_delivery = direct_copy_owned || (state == R_CHECK) ||
        (state == R_FAST_SACK_WAIT) || (state == R_FAST_SACK) || (state == R_ACK) ||
        (state == R_DATA_PREP) || (state == R_DATA);

    wire sack_b0_act = reorder_enable && sack_b_valid[0] &&
        seq_lt(rcv_nxt, sack_b_left[0]) && seq_lt(sack_b_left[0], sack_b_right[0]);
    wire sack_b1_act = sack_b0_act && sack_b_valid[1] &&
        seq_lt(rcv_nxt, sack_b_left[1]) && seq_lt(sack_b_left[1], sack_b_right[1]);
    wire sack_b2_act = sack_b1_act && sack_b_valid[2] &&
        seq_lt(rcv_nxt, sack_b_left[2]) && seq_lt(sack_b_left[2], sack_b_right[2]);
    wire sack_report_active = sack_b0_act;
    wire dsack_active = dsack_pending && sack_enabled && seq_le(dsack_right, rcv_nxt);

    wire schedule_safe = !sched_hold && !cwnd_upd_pending && !dup_upd_pending && !sack_pipe_hold &&
        (delivery_state != D_COMMIT) &&
        ((state == IDLE) || (state == R_DATA_PREP) || (state == R_DATA) || (state == R_COPY_REQ0) ||
         (state == R_COPY_REQ1) || (state == R_COPY_WRITE) || (state == R_REORDER_ALLOC) ||
         (state == RELEASE) || (state == RELEASE_WAIT));
    wire pure_ack_safe = ((state == IDLE) || (state == R_COPY_WRITE) || (state == R_REORDER_ALLOC) ||
                          (state == RELEASE) || (state == RELEASE_WAIT)) &&
                         (delivery_state != D_COMMIT) && (bg_state != BG_COMMIT) && !remerge_active;

    // Zero-runt Jumbo & 1500-MTU full-MSS SWS/Nagle sender gating
    wire small_win_kick = (flight == 32'd0) && (send_limit < {16'd0, peer_mss});
    wire idle_flush = (flight == 32'd0) ? (app_quiet >= 8'd16) : (app_quiet >= 8'd64);
    wire data_ready = !rto_active && ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT)) &&
        (new_length_q != 16'd0) &&
        ((new_length_q >= peer_mss) || idle_flush || small_win_kick);
    wire rto_ready = rto_active && ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT)) &&
        seq_lt(rto_cursor, snd_nxt) && (rto_length_q != 16'd0);
    wire sack_retx_ready = !rto_active && sack_retx_active && rx_sack_valid &&
        ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT)) &&
        seq_lt(sack_retx_cursor, rx_sack_left) && (sack_retx_len_q != 16'd0);
    wire retx_ready = need_retx && (!rto_active || (peer_window != 32'd0));
    wire sack_imm_ack_ready = ((sack_ack_pending && sack_report_active) || dsack_active) &&
        pure_ack_safe && sack_enabled;
    wire ack_ready = need_ack && pure_ack_safe && (!ack_coalesce || (ack_segments >= 2'd2) ||
        (ack_policy ? (ack_delay_count >= ACK_DELAY_CLOCKS) : !rx_available));

    reg [3:0] ack_wait;
    reg send_timeout_q, probe_due_q;
    wire echo_pending = ((USER_TX_B != 5'd0) || (unsent_q != 32'd0)) && (app_quiet < 8'd8);
    wire send_timeout_raw = (tcp_state != LISTEN) && (snd_una != snd_nxt) &&
        ((peer_window != 32'd0) || (tcp_state == SYN_RCVD) || (tcp_state == LAST_ACK)) &&
        ((ms_now - retry_stamp) >= {16'd0, rto_ms});
    wire probe_due_raw = ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT)) &&
        (peer_window == 32'd0) && (tx_written != tx_acked) &&
        ((ms_now - persist_stamp) >= {16'd0, persist_ms});
    wire send_timeout = send_timeout_q && (tcp_state != LISTEN) && (snd_una != snd_nxt) &&
        ((peer_window != 32'd0) || (tcp_state == SYN_RCVD) || (tcp_state == LAST_ACK));
    wire probe_due = probe_due_q && ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT)) &&
        (peer_window == 32'd0) && (tx_written != tx_acked);
    wire close_ready = (tcp_state == CLOSE_WAIT) && USER_SESSION_CLOSE_ACK && (app_quiet >= 8'd64) &&
        (tx_written == tx_acked) && (snd_nxt == snd_una) && (rx_occupied == {RX_ADDR_BITS{1'b0}});

    wire guard_ack_advance = (state == R_ACK) && seq_lt(snd_una, seg_ack);
    wire guard_cancel = ((tcp_state != ESTABLISHED) && (tcp_state != CLOSE_WAIT)) ||
        rto_active || send_timeout || (snd_una != guard_una) ||
        (peer_window == 32'd0) || guard_ack_advance;
    wire guard_take = guard_pending && !guard_cancel && (guard_timer >= eff_guard_u4_q) &&
        (in_recovery || rx_sack_loss_hint || !rx_sack_valid) &&
        (snd_nxt != snd_una) && schedule_safe && builder_schedule_ready && !builder_valid && !tx_flush;

    wire tail_drain_psh = (unsent_q <= {16'd0, new_length_q}) && (USER_TX_B == 5'd0) && !USER_TX_AFULL;
    wire periodic_gro_psh = (new_length_q >= peer_mss) && (peer_mss > 16'd2048) && (psh_seg_cnt == 3'd7);
    wire stall_imminent_psh = (new_length_q >= peer_mss) &&
        (stall_credit_psh_q || (stall_supply_psh_q && (USER_TX_B == 5'd0) && !USER_TX_AFULL));
    wire data_set_psh = tail_drain_psh || periodic_gro_psh || stall_imminent_psh;
    wire rx_occ_ge_mss = ({{(32-RX_ADDR_BITS){1'b0}}, rx_occupied} >= {16'd0, peer_mss});

    function automatic any_sack_after_rcv(
        input [31:0] target_rcv,
        input [2:0] bv,
        input [31:0] bl0, br0, bl1, br1, bl2, br2);
    begin
        any_sack_after_rcv =
            (bv[0] && seq_lt(target_rcv, bl0) && seq_lt(bl0, br0)) ||
            (bv[1] && seq_lt(target_rcv, bl1) && seq_lt(bl1, br1)) ||
            (bv[2] && seq_lt(target_rcv, bl2) && seq_lt(bl2, br2));
    end
    endfunction

    function automatic sack_covers_seq(
        input [31:0] cur_rcv,
        input [31:0] target_seq,
        input [2:0] bv,
        input [31:0] bl0, br0, bl1, br1, bl2, br2);
    begin
        sack_covers_seq =
            (bv[0] && seq_lt(cur_rcv, bl0) && seq_le(bl0, target_seq) && seq_lt(target_seq, br0)) ||
            (bv[1] && seq_lt(cur_rcv, bl1) && seq_le(bl1, target_seq) && seq_lt(target_seq, br1)) ||
            (bv[2] && seq_lt(cur_rcv, bl2) && seq_le(bl2, target_seq) && seq_lt(target_seq, br2));
    end
    endfunction

    task automatic push_sack_island(
        input [31:0] cur_rcv,
        input [31:0] cand_l,
        input [31:0] cand_r);
        reg k0, k1, k2;
    begin
        k0 = sack_b_valid[0] && seq_lt(cur_rcv, sack_b_left[0]) && seq_lt(sack_b_left[0], sack_b_right[0]) &&
             (seq_lt(sack_b_right[0], cand_l) || seq_lt(cand_r, sack_b_left[0]));
        k1 = sack_b_valid[1] && seq_lt(cur_rcv, sack_b_left[1]) && seq_lt(sack_b_left[1], sack_b_right[1]) &&
             (seq_lt(sack_b_right[1], cand_l) || seq_lt(cand_r, sack_b_left[1]));
        k2 = sack_b_valid[2] && seq_lt(cur_rcv, sack_b_left[2]) && seq_lt(sack_b_left[2], sack_b_right[2]) &&
             (seq_lt(sack_b_right[2], cand_l) || seq_lt(cand_r, sack_b_left[2]));

        sack_b_valid[0] <= 1'b1;
        sack_b_left[0]  <= cand_l;
        sack_b_right[0] <= cand_r;

        if (k0) begin
            sack_b_valid[1] <= 1'b1;
            sack_b_left[1]  <= sack_b_left[0];
            sack_b_right[1] <= sack_b_right[0];
            if (k1) begin
                sack_b_valid[2] <= 1'b1;
                sack_b_left[2]  <= sack_b_left[1];
                sack_b_right[2] <= sack_b_right[1];
            end else if (k2) begin
                sack_b_valid[2] <= 1'b1;
                sack_b_left[2]  <= sack_b_left[2];
                sack_b_right[2] <= sack_b_right[2];
            end else begin
                sack_b_valid[2] <= 1'b0;
            end
        end else if (k1) begin
            sack_b_valid[1] <= 1'b1;
            sack_b_left[1]  <= sack_b_left[1];
            sack_b_right[1] <= sack_b_right[1];
            if (k2) begin
                sack_b_valid[2] <= 1'b1;
                sack_b_left[2]  <= sack_b_left[2];
                sack_b_right[2] <= sack_b_right[2];
            end else begin
                sack_b_valid[2] <= 1'b0;
            end
        end else if (k2) begin
            sack_b_valid[1] <= 1'b1;
            sack_b_left[1]  <= sack_b_left[2];
            sack_b_right[1] <= sack_b_right[2];
            sack_b_valid[2] <= 1'b0;
        end else begin
            sack_b_valid[1] <= 1'b0;
            sack_b_valid[2] <= 1'b0;
        end
    end
    endtask

    task automatic advance_sack_rcv(input [31:0] next_rcv);
        reg s0, s1, s2;
    begin
        s0 = sack_b_valid[0] && seq_lt(next_rcv, sack_b_left[0]) && seq_lt(sack_b_left[0], sack_b_right[0]);
        s1 = sack_b_valid[1] && seq_lt(next_rcv, sack_b_left[1]) && seq_lt(sack_b_left[1], sack_b_right[1]);
        s2 = sack_b_valid[2] && seq_lt(next_rcv, sack_b_left[2]) && seq_lt(sack_b_left[2], sack_b_right[2]);
        if (s0) begin
            sack_b_valid[0] <= 1'b1;
            sack_b_left[0]  <= sack_b_left[0];
            sack_b_right[0] <= sack_b_right[0];
            if (s1) begin
                sack_b_valid[1] <= 1'b1;
                sack_b_left[1]  <= sack_b_left[1];
                sack_b_right[1] <= sack_b_right[1];
                sack_b_valid[2] <= s2;
            end else if (s2) begin
                sack_b_valid[1] <= 1'b1;
                sack_b_left[1]  <= sack_b_left[2];
                sack_b_right[1] <= sack_b_right[2];
                sack_b_valid[2] <= 1'b0;
            end else begin
                sack_b_valid[1] <= 1'b0;
                sack_b_valid[2] <= 1'b0;
            end
        end else if (s1) begin
            sack_b_valid[0] <= 1'b1;
            sack_b_left[0]  <= sack_b_left[1];
            sack_b_right[0] <= sack_b_right[1];
            if (s2) begin
                sack_b_valid[1] <= 1'b1;
                sack_b_left[1]  <= sack_b_left[2];
                sack_b_right[1] <= sack_b_right[2];
            end else begin
                sack_b_valid[1] <= 1'b0;
            end
            sack_b_valid[2] <= 1'b0;
        end else if (s2) begin
            sack_b_valid[0] <= 1'b1;
            sack_b_left[0]  <= sack_b_left[2];
            sack_b_right[0] <= sack_b_right[2];
            sack_b_valid[1] <= 1'b0;
            sack_b_valid[2] <= 1'b0;
        end else begin
            sack_b_valid <= 3'b000;
        end
    end
    endtask

    wire delivery_retire_ready = !cache_retire_busy;
    wire delivery_retire = (tcp_state == ESTABLISHED) && delivery_retire_ready &&
        ((delivery_state == D_RETIRE) || ((delivery_state == D_COMMIT) && delivery_release));
    wire bg_commit_ready = (bg_state == BG_COMMIT) && bg_pass1_done && !cache_alloc_busy &&
        (tcp_state == ESTABLISHED);
    wire bg_commit = bg_commit_ready && !ooo_dup_found;
    wire bg_dup_retire = bg_commit_ready && ooo_dup_found && delivery_retire_ready && !delivery_retire;

    wire [REORDER_SLOT_BITS-1:0] mux_alloc_slot = cache_alloc_req ? reorder_store_slot : reorder_alloc;
    wire [15:0] mux_alloc_bytes = (state == R_ACK) ? fast_bg_len_ub_q : pending_cache_len;

    wire [31:0] post_commit_accept_win = (accept_window > {16'd0, delivery_total}) ?
        (accept_window - {16'd0, delivery_total}) : 32'd0;
    wire [31:0] next_chain_accept = min32({16'd0, pre_hit_rem}, post_commit_accept_win);
    wire next_chain_accept_fin = pre_hit_fin && (post_commit_accept_win > {16'd0, pre_hit_rem});

    xtcp_g25_rx_reorder_mem #(
        .SLOT_BITS(REORDER_SLOT_BITS),
        .IP_MTU(IP_MTU)
    ) reorder_payload (
        .clk(clk), .rst(rst), .clear_all(tcp_state == LISTEN),
        .alloc_req(cache_alloc_req), .alloc_slot(mux_alloc_slot),
        .alloc_req_pages(bg_req_pages_q), .alloc_bytes(mux_alloc_bytes),
        .alloc_can_fit(cache_alloc_can_fit), .alloc_busy(cache_alloc_busy),
        .retire_req(delivery_retire || bg_dup_retire),
        .retire_slot(delivery_retire ? d_checked_slot : reorder_store_slot),
        .retire_busy(cache_retire_busy),
        .write_en(cache_write_en), .write_slot(reorder_store_slot), .write_addr(cache_write_addr),
        .write_data(cache_write_data), .write_keep(cache_write_keep),
        .read_slot(cache_read_slot), .read_addr(cache_read_addr), .read_data(cache_read_data),
        .free_pages_out(cache_free_pages)
    );

    // Exact 0-byte invariant saturating uncommitted receive-byte compensation across R_COPY_WRITE and D_COPY:
    // Driven from direct FF uncommitted_written_q (0 carry chains before raw_occupied subtraction) and pipelined into Stage-1 + Stage-2 FFs!
    wire d_commit_exec = (delivery_state == D_COMMIT) && (!delivery_release || delivery_retire_ready) &&
        (tcp_state == ESTABLISHED);
    wire r_copy_end_exec = (state == R_COPY_END);
    wire [15:0] active_uncommitted16 = d_commit_exec ? 16'd0 : uncommitted_written_q;
    wire [RX_ADDR_BITS-1:0] total_uncommitted_w = {{(RX_ADDR_BITS-16){1'b0}}, active_uncommitted16};
    wire [RX_ADDR_BITS-1:0] next_occupied = (raw_occupied > total_uncommitted_w) ?
        (raw_occupied - total_uncommitted_w) : {RX_ADDR_BITS{1'b0}};
    wire [RX_ADDR_BITS-1:0] next_rx_free = (next_occupied >= user_rx_size_q) ?
        {RX_ADDR_BITS{1'b0}} : (user_rx_size_q - next_occupied);

    wire next_ws_en = ((state == R_DECIDE) && (tcp_state == LISTEN) && ((seg_flags & 8'h17) == 8'h02)) ?
        parsed_window_scale : window_scale_enabled;
    localparam [RX_ADDR_BITS-1:0] QUANT_GUARD_MAX = (RX_ADDR_BITS >= 19) ?
        {{(RX_ADDR_BITS-13){1'b0}}, 13'd4096} : {{(RX_ADDR_BITS-9){1'b0}}, 9'd256};
    wire [RX_ADDR_BITS-1:0] quant_guard_bytes = ((USER_RX_SIZE >> 3) < QUANT_GUARD_MAX) ?
        (USER_RX_SIZE >> 3) : QUANT_GUARD_MAX;
    wire [RX_ADDR_BITS-1:0] next_adv_size_cap = (USER_RX_SIZE > quant_guard_bytes) ?
        (USER_RX_SIZE - quant_guard_bytes) : {RX_ADDR_BITS{1'b0}};
    wire [RX_ADDR_BITS-1:0] eff_adv_cap = next_ws_en ? adv_size_cap_q : user_rx_size_q;
    wire [RX_ADDR_BITS-1:0] next_adv_rx_free = (next_occupied >= eff_adv_cap) ?
        {RX_ADDR_BITS{1'b0}} : (eff_adv_cap - next_occupied);
    wire [31:0] next_receive_capacity = next_ws_en ? selected_rx_cap : UNSCALED_RX_CAP;
    wire [31:0] next_receive_window = min32({{(32-RX_ADDR_BITS){1'b0}}, next_adv_rx_free}, next_receive_capacity);

    wire [16:0] rcv_advance_now = r_copy_end_exec ? ({1'b0, copy_total} + {16'd0, copy_fin}) :
        (d_commit_exec ? ({1'b0, delivery_total} + {16'd0, delivery_fin}) : 17'd0);
    wire [31:0] next_rcv_est = rcv_nxt + {15'd0, rcv_advance_now};
    wire next_estab = ((tcp_state == SYN_RCVD) || (tcp_state == ESTABLISHED)) &&
        !(r_copy_end_exec && copy_fin) && !(d_commit_exec && delivery_fin);
    wire has_promised_rem = next_estab && seq_lt(next_rcv_est, max_wire_right);
    wire [31:0] rem_unscaled = max_wire_right - next_rcv_est;
    wire [31:0] rem_scaled_ceil = (max_wire_right_p7 - next_rcv_est) & ~WIN_QUANT_MASK;
    wire [31:0] next_promised_ceil = !has_promised_rem ? 32'd0 :
        (next_ws_en ? rem_scaled_ceil : rem_unscaled);

    wire commit_win_step = r_copy_end_exec || d_commit_exec;
    wire [31:0] deduct_win_bytes = r_copy_end_exec ? {16'd0, copy_total} : {16'd0, delivery_total};
    wire [31:0] step_accept_window = (accept_window_q > deduct_win_bytes) ?
        (accept_window_q - deduct_win_bytes) : 32'd0;
    wire [31:0] adv_biased_q = window_scale_enabled ? (advertised_bytes_q | WIN_QUANT_MASK) : advertised_bytes_q;
    wire [31:0] adv_deduct_raw = adv_biased_q - deduct_win_bytes;
    wire [31:0] adv_deduct_masked = window_scale_enabled ? (adv_deduct_raw & ~WIN_QUANT_MASK) : adv_deduct_raw;
    wire [31:0] step_adv_ceil = (advertised_bytes_q > deduct_win_bytes) ? adv_deduct_masked : 32'd0;
    wire [31:0] rx_free_after_step = (rx_free32 > deduct_win_bytes) ? (rx_free32 - deduct_win_bytes) : 32'd0;
    wire [31:0] phys_cap_after_step = window_scale_enabled ?
        min32(rx_free_after_step & ~WIN_QUANT_MASK, 32'h0000_ffff << LOCAL_WINDOW_SHIFT) :
        min32(rx_free_after_step, 32'd65535);
    wire [31:0] step_advertised_bytes = (step_adv_ceil <= phys_cap_after_step) ? step_adv_ceil : phys_cap_after_step;

    always @(posedge clk) begin
        if (rst) begin
            user_rx_radr_q <= {RX_ADDR_BITS{1'b0}};
            user_rx_size_q <= {RX_ADDR_BITS{1'b0}};
            adv_size_cap_q <= {RX_ADDR_BITS{1'b0}};
            rx_free <= {RX_ADDR_BITS{1'b0}};
            receive_window_q <= 32'd0;
            promised_ceil_q <= 32'd0;
            accept_window_q <= 32'd0;
            advertised_bytes_q <= 32'd0;
            syn_window_q <= 16'd0;
            eff_guard_u4_q <= 16'd0;
        end else begin
            user_rx_radr_q <= USER_RX_RADR;
            user_rx_size_q <= USER_RX_SIZE;
            adv_size_cap_q <= next_adv_size_cap;
            rx_free <= next_rx_free;
            receive_window_q <= next_receive_window;
            promised_ceil_q <= next_promised_ceil;
            accept_window_q <= commit_win_step ? step_accept_window : accept_window_s2;
            advertised_bytes_q <= commit_win_step ? step_advertised_bytes : advertised_bytes_s2;
            syn_window_q <= min32(receive_window_q, 32'd65520);
            eff_guard_u4_q <= eff_guard_u4;
        end
    end

    always @(posedge clk) begin
        if (rst) reorder_valid <= {REORDER_SLOTS{1'b0}};
        else if (tcp_state == LISTEN) reorder_valid <= {REORDER_SLOTS{1'b0}};
        else begin
            if (delivery_retire) reorder_valid[d_checked_slot] <= 1'b0;
            if (bg_commit) reorder_valid[reorder_store_slot] <= 1'b1;
        end
    end

    wire bg_scan_running = ((bg_state != BG_IDLE) || remerge_active) && !bg_scan_done;

    always @(posedge clk) begin
        rx_pop <= 1'b0;
        builder_valid <= 1'b0;
        cyc_data_fire_q <= 1'b0;
        tx_flush <= 1'b0;
        cache_write_en <= 1'b0;
        cache_alloc_req <= 1'b0;
        rx_diagnostic_clear <= 1'b0;
        sched_hold <= 1'b0;
        reorder_tag_we <= 1'b0;

        if (rx_full_start && !rx_first_full_context[31])
            rx_first_full_context <= {1'b1, 1'b0, state, tcp_state, copy_from_cache, bg_active,
                udp_body_busy, ((reorder_count > 127) ? 7'd127 : reorder_count[6:0]), rx_queue_used[6:0], 4'd0};
        if (builder_published && (builder_published_kind == KIND_UDP)) udp_body_busy <= 1'b0;

        USER_RX_WENB <= 16'd0;
        pending_write_bytes <= 5'd0;
        control_request_valid <= 1'b0;
        control_body_valid <= 1'b0;
        control_request_reject <= 1'b0;
        control_response_grant <= 1'b0;

        // USER_TX_AFULL internal backpressure is NOT application quietness (eliminates 2,048 B Jumbo runts!)
        if ((USER_TX_B != 5'd0) || USER_TX_AFULL) app_quiet <= 8'd0;
        else if (app_quiet != 8'd255) app_quiet <= app_quiet + 1'b1;

        if (mac_underflow) underflows <= underflows + 1'b1;
        if (tx_done) tx_frames <= tx_frames + 1'b1;

        wadr_local_reg <= effective_wadr;
        USER_RX_WADR <= effective_wadr;

        if ((tcp_state == ESTABLISHED) && (!ack_policy || !need_ack) && (advertised_bytes >= credit_threshold) &&
            seq_le(last_advertised_right + credit_threshold, receive_right)) begin
            need_ack <= 1'b1;
            ack_coalesce <= 1'b0;
        end
        if (!need_ack) ack_delay_count <= 0;
        else if (ack_delay_count < ACK_DELAY_CLOCKS) ack_delay_count <= ack_delay_count + 1'b1;
        if (reorder_valid[reorder_alloc]) begin
            if (!reorder_valid[reorder_alloc + {{(REORDER_SLOT_BITS-1){1'b0}}, 1'd1}])
                reorder_alloc <= reorder_alloc + {{(REORDER_SLOT_BITS-1){1'b0}}, 1'd1};
            else if (!reorder_valid[reorder_alloc + {{(REORDER_SLOT_BITS-2){1'b0}}, 2'd2}])
                reorder_alloc <= reorder_alloc + {{(REORDER_SLOT_BITS-2){1'b0}}, 2'd2};
            else if (!reorder_valid[reorder_alloc + {{(REORDER_SLOT_BITS-2){1'b0}}, 2'd3}])
                reorder_alloc <= reorder_alloc + {{(REORDER_SLOT_BITS-2){1'b0}}, 2'd3};
            else if (!reorder_valid[reorder_alloc + {{(REORDER_SLOT_BITS-3){1'b0}}, 3'd4}])
                reorder_alloc <= reorder_alloc + {{(REORDER_SLOT_BITS-3){1'b0}}, 3'd4};
            else if (!reorder_valid[reorder_alloc + {{(REORDER_SLOT_BITS-3){1'b0}}, 3'd5}])
                reorder_alloc <= reorder_alloc + {{(REORDER_SLOT_BITS-3){1'b0}}, 3'd5};
            else if (!reorder_valid[reorder_alloc + {{(REORDER_SLOT_BITS-3){1'b0}}, 3'd6}])
                reorder_alloc <= reorder_alloc + {{(REORDER_SLOT_BITS-3){1'b0}}, 3'd6};
            else if (!reorder_valid[reorder_alloc + {{(REORDER_SLOT_BITS-3){1'b0}}, 3'd7}])
                reorder_alloc <= reorder_alloc + {{(REORDER_SLOT_BITS-3){1'b0}}, 3'd7};
            else
                reorder_alloc <= reorder_alloc + {{(REORDER_SLOT_BITS-4){1'b0}}, 4'd8};
        end

        // 4-Banked 4-slot/cycle distributed-LUTRAM tag memory registered reads & single write port (64 cycles for 256 slots!)
        if (reorder_tag_we) begin
            case (reorder_tag_wslot[1:0])
                2'd0: reorder_tag_mem_b0[reorder_tag_wslot[REORDER_SLOT_BITS-1:2]] <= reorder_tag_wdata;
                2'd1: reorder_tag_mem_b1[reorder_tag_wslot[REORDER_SLOT_BITS-1:2]] <= reorder_tag_wdata;
                2'd2: reorder_tag_mem_b2[reorder_tag_wslot[REORDER_SLOT_BITS-1:2]] <= reorder_tag_wdata;
                2'd3: reorder_tag_mem_b3[reorder_tag_wslot[REORDER_SLOT_BITS-1:2]] <= reorder_tag_wdata;
            endcase
        end
        {bg_b0_seq_q, bg_b0_end_q, bg_b0_len_q, bg_b0_fin_q} <= reorder_tag_mem_b0[bg_scan_idx6];
        {bg_b1_seq_q, bg_b1_end_q, bg_b1_len_q, bg_b1_fin_q} <= reorder_tag_mem_b1[bg_scan_idx6];
        {bg_b2_seq_q, bg_b2_end_q, bg_b2_len_q, bg_b2_fin_q} <= reorder_tag_mem_b2[bg_scan_idx6];
        {bg_b3_seq_q, bg_b3_end_q, bg_b3_len_q, bg_b3_fin_q} <= reorder_tag_mem_b3[bg_scan_idx6];
        bg_b0_valid_q <= reorder_valid[{bg_scan_idx6, 2'd0}];
        bg_b1_valid_q <= reorder_valid[{bg_scan_idx6, 2'd1}];
        bg_b2_valid_q <= reorder_valid[{bg_scan_idx6, 2'd2}];
        bg_b3_valid_q <= reorder_valid[{bg_scan_idx6, 2'd3}];

        {d_b0_seq_q, d_b0_end_q, d_b0_len_q, d_b0_fin_q} <= reorder_tag_mem_b0[d_scan_idx6];
        {d_b1_seq_q, d_b1_end_q, d_b1_len_q, d_b1_fin_q} <= reorder_tag_mem_b1[d_scan_idx6];
        {d_b2_seq_q, d_b2_end_q, d_b2_len_q, d_b2_fin_q} <= reorder_tag_mem_b2[d_scan_idx6];
        {d_b3_seq_q, d_b3_end_q, d_b3_len_q, d_b3_fin_q} <= reorder_tag_mem_b3[d_scan_idx6];
        d_b0_valid_q <= reorder_valid[{d_scan_idx6, 2'd0}];
        d_b1_valid_q <= reorder_valid[{d_scan_idx6, 2'd1}];
        d_b2_valid_q <= reorder_valid[{d_scan_idx6, 2'd2}];
        d_b3_valid_q <= reorder_valid[{d_scan_idx6, 2'd3}];
        d_tag_idx6_q <= d_scan_idx6;

        // Port A: 4-slot/cycle background SACK island merger + duplicate OOO detector (64 cycles for 256 slots!)
        if (bg_scan_running) begin
            if (bg_scan_cnt == {(QUAD_BITS+1){1'b0}}) begin : bg_preunion_blk
                reg m0_t, m1_t, m2_t;
                reg [31:0] ul, ur;
                bg_scan_idx6 <= {{(QUAD_BITS-1){1'b0}}, 1'b1};
                bg_scan_cnt  <= {{(QUAD_BITS){1'b0}}, 1'b1};
                // 1-cycle FF-to-FF pre-union with active MRU SACK islands B0..B2:
                // Merges back-to-back 25GbE wire-rate OOO bursts (96 clks/frame) and 2-island bridges in 1 clock.
                if (seq_lt(sack_cand_left, sack_cand_right)) begin
                    m0_t = sack_b0_act && seq_le(sack_b_left[0], sack_cand_right) && seq_le(sack_cand_left, sack_b_right[0]);
                    m1_t = sack_b1_act && seq_le(sack_b_left[1], sack_cand_right) && seq_le(sack_cand_left, sack_b_right[1]);
                    m2_t = sack_b2_act && seq_le(sack_b_left[2], sack_cand_right) && seq_le(sack_cand_left, sack_b_right[2]);
                    ul = sack_cand_left;
                    ur = sack_cand_right;
                    if (m0_t && seq_lt(sack_b_left[0], ul))  ul = sack_b_left[0];
                    if (m0_t && seq_lt(ur, sack_b_right[0])) ur = sack_b_right[0];
                    if (m1_t && seq_lt(sack_b_left[1], ul))  ul = sack_b_left[1];
                    if (m1_t && seq_lt(ur, sack_b_right[1])) ur = sack_b_right[1];
                    if (m2_t && seq_lt(sack_b_left[2], ul))  ul = sack_b_left[2];
                    if (m2_t && seq_lt(ur, sack_b_right[2])) ur = sack_b_right[2];
                    sack_cand_left  <= ul;
                    sack_cand_right <= ur;
                end
            end else begin : bg_quad_reduce_blk
                reg tl01_v, tl23_v, tr01_v, tr23_v;
                reg [31:0] tl01_seq, tl23_seq, tr01_end, tr23_end;
                if (bg_b0_is_dup || bg_b1_is_dup || bg_b2_is_dup || bg_b3_is_dup)
                    ooo_dup_found <= 1'b1;

                tl01_v = bg_b0_touch_l || bg_b1_touch_l;
                tl01_seq = (bg_b0_touch_l && bg_b1_touch_l) ?
                    (seq_lt(bg_b0_seq_q, bg_b1_seq_q) ? bg_b0_seq_q : bg_b1_seq_q) :
                    (bg_b0_touch_l ? bg_b0_seq_q : bg_b1_seq_q);
                tl23_v = bg_b2_touch_l || bg_b3_touch_l;
                tl23_seq = (bg_b2_touch_l && bg_b3_touch_l) ?
                    (seq_lt(bg_b2_seq_q, bg_b3_seq_q) ? bg_b2_seq_q : bg_b3_seq_q) :
                    (bg_b2_touch_l ? bg_b2_seq_q : bg_b3_seq_q);
                if (tl01_v || tl23_v) begin
                    sack_cand_left <= (tl01_v && tl23_v) ?
                        (seq_lt(tl01_seq, tl23_seq) ? tl01_seq : tl23_seq) :
                        (tl01_v ? tl01_seq : tl23_seq);
                end

                tr01_v = bg_b0_touch_r || bg_b1_touch_r;
                tr01_end = (bg_b0_touch_r && bg_b1_touch_r) ?
                    (seq_lt(bg_b0_end_q, bg_b1_end_q) ? bg_b1_end_q : bg_b0_end_q) :
                    (bg_b0_touch_r ? bg_b0_end_q : bg_b1_end_q);
                tr23_v = bg_b2_touch_r || bg_b3_touch_r;
                tr23_end = (bg_b2_touch_r && bg_b3_touch_r) ?
                    (seq_lt(bg_b2_end_q, bg_b3_end_q) ? bg_b3_end_q : bg_b2_end_q) :
                    (bg_b2_touch_r ? bg_b2_end_q : bg_b3_end_q);
                if (tr01_v || tr23_v) begin
                    sack_cand_right <= (tr01_v && tr23_v) ?
                        (seq_lt(tr01_end, tr23_end) ? tr23_end : tr01_end) :
                        (tr01_v ? tr01_end : tr23_end);
                end

                if (bg_scan_cnt < REORDER_QUADS) begin
                    bg_scan_idx6 <= bg_scan_idx6 + 1'b1;
                    bg_scan_cnt  <= bg_scan_cnt + 1'b1;
                    if (bg_any_touch)
                        bg_scan_expanded <= 1'b1;
                end else if (bg_scan_expanded || bg_any_touch) begin
                    bg_pass1_done <= 1'b1;
                    bg_scan_idx6 <= {QUAD_BITS{1'b0}};
                    bg_scan_cnt  <= {(QUAD_BITS+1){1'b0}};
                    bg_scan_expanded <= 1'b0;
                end else begin
                    bg_pass1_done <= 1'b1;
                    bg_scan_done <= 1'b1;
                end
            end
        end
        if (remerge_active && bg_scan_done) begin
            remerge_active <= 1'b0;
            if (seq_lt(rcv_nxt, sack_cand_left) && seq_lt(sack_cand_left, sack_cand_right)) begin
                if (!sack_b_valid[0] || (sack_b_left[0] != sack_cand_left) || (sack_b_right[0] != sack_cand_right))
                    push_sack_island(rcv_nxt, sack_cand_left, sack_cand_right);
                need_ack <= 1'b1;
                ack_coalesce <= 1'b0;
                sack_ack_pending <= sack_enabled && reorder_enable;
            end else if (sack_report_active) begin
                need_ack <= 1'b1;
                ack_coalesce <= 1'b0;
                sack_ack_pending <= sack_enabled && reorder_enable;
            end
        end

        if (tcp_state == LISTEN) begin
            rto_active <= 1'b0;
            window_replay_only <= 1'b0;
            rto_cursor <= 32'd0;
            guard_pending <= 1'b0;
            send_timeout_q <= 1'b0;
            probe_due_q <= 1'b0;
            reorder_count <= {(REORDER_SLOT_BITS+1){1'b0}};
            reorder_alloc <= {REORDER_SLOT_BITS{1'b0}};
            d_scan_idx6 <= {QUAD_BITS{1'b0}};
            reorder_scan_pending <= 1'b0;
            reorder_head_valid <= 1'b0;
            pre_scan_active <= 1'b0;
            pre_hit_valid <= 1'b0;
            pre_rem_valid <= 1'b0;
            d_fast_armed <= 1'b0;
            d_fast_prefetched <= 1'b0;
            remerge_active <= 1'b0;
            cap_calc_busy <= 1'b0;
            sack_b_valid <= 3'b000;
            sack_ack_pending <= 1'b0;
            dsack_pending <= 1'b0;
            psh_seg_cnt <= 3'd0;
            stall_credit_psh_q <= 1'b0;
            stall_supply_psh_q <= 1'b0;
            rx_sack_valid <= 1'b0;
            rx_sacked_bytes <= 32'd0;
            sack_retx_active <= 1'b0;
            sack_pipe_hold <= 1'b0;
            burst_active <= 1'b0;
            burst_budget <= 32'd0;
            cwnd_upd_pending <= 1'b0;
            dup_upd_pending <= 1'b0;
            max_wire_right <= 32'd0;
            max_wire_right_p7 <= 32'd0;
            uncommitted_written_q <= 16'd0;
            need_ack <= 1'b0;
            ack_coalesce <= 1'b0;
            ack_segments <= 2'd0;
        end

        if (rst) begin
            rx_diagnostic_clear <= 1'b0;
            rx_first_full_context <= 32'd0;
            tx_flight_mss_cfg <= 8'd0;
            eff_tx_flight_cap_q <= TX_FLIGHT_CAP_MAX;
            cap_calc_busy <= 1'b0;
            cap_calc_k <= 8'd0;
            cap_calc_m <= 32'd0;
            cap_calc_acc <= 32'd0;
            large_rx_window <= (RX_ADDR_BITS >= 19);
            extended_rx_window <= (RX_ADDR_BITS >= 19);
            rto_active <= 1'b0;
            window_replay_only <= 1'b0;
            rto_cursor <= 32'd0;
            rto_replays <= 32'd0;
            loss_guard_units <= LOSS_GUARD_DEFAULT[7:0];
            recovery_exit_policy <= (RECOVERY_EXIT_DEFAULT != 0);
            burst_active <= 1'b0;
            burst_budget <= 32'd0;
            recovery_exits <= 32'd0;
            reorder_enable <= (REORDER_DEFAULT != 0);
            reorder_count <= {(REORDER_SLOT_BITS+1){1'b0}};
            reorder_alloc <= {REORDER_SLOT_BITS{1'b0}};
            reorder_store_slot <= {REORDER_SLOT_BITS{1'b0}};
            reorder_tag_we <= 1'b0;
            reorder_tag_wslot <= {REORDER_SLOT_BITS{1'b0}};
            reorder_tag_wdata <= 81'd0;
            bg_scan_idx6 <= {QUAD_BITS{1'b0}};
            bg_scan_cnt <= {(QUAD_BITS+1){1'b0}};
            bg_b0_valid_q <= 1'b0; bg_b1_valid_q <= 1'b0; bg_b2_valid_q <= 1'b0; bg_b3_valid_q <= 1'b0;
            bg_b0_seq_q <= 32'd0; bg_b0_end_q <= 32'd0; bg_b1_seq_q <= 32'd0; bg_b1_end_q <= 32'd0;
            bg_b2_seq_q <= 32'd0; bg_b2_end_q <= 32'd0; bg_b3_seq_q <= 32'd0; bg_b3_end_q <= 32'd0;
            bg_b0_len_q <= 16'd0; bg_b1_len_q <= 16'd0; bg_b2_len_q <= 16'd0; bg_b3_len_q <= 16'd0;
            bg_b0_fin_q <= 1'b0; bg_b1_fin_q <= 1'b0; bg_b2_fin_q <= 1'b0; bg_b3_fin_q <= 1'b0;
            bg_scan_expanded <= 1'b0;
            bg_pass1_done <= 1'b1;
            bg_scan_done <= 1'b1;
            ooo_dup_found <= 1'b0;
            remerge_active <= 1'b0;
            d_scan_idx6 <= {QUAD_BITS{1'b0}};
            d_tag_idx6_q <= {QUAD_BITS{1'b0}};
            d_checked_slot <= {REORDER_SLOT_BITS{1'b0}};
            d_scan_steps <= {(QUAD_BITS+1){1'b0}};
            d_b0_valid_q <= 1'b0; d_b1_valid_q <= 1'b0; d_b2_valid_q <= 1'b0; d_b3_valid_q <= 1'b0;
            d_b0_fin_q <= 1'b0; d_b1_fin_q <= 1'b0; d_b2_fin_q <= 1'b0; d_b3_fin_q <= 1'b0;
            d_checked_fin <= 1'b0;
            d_b0_seq_q <= 32'd0; d_b0_end_q <= 32'd0; d_b1_seq_q <= 32'd0; d_b1_end_q <= 32'd0;
            d_b2_seq_q <= 32'd0; d_b2_end_q <= 32'd0; d_b3_seq_q <= 32'd0; d_b3_end_q <= 32'd0;
            d_checked_seq <= 32'd0;
            d_checked_end <= 32'd0;
            d_b0_len_q <= 16'd0; d_b1_len_q <= 16'd0; d_b2_len_q <= 16'd0; d_b3_len_q <= 16'd0;
            d_checked_len <= 16'd0;
            d_cached_skip_q <= 32'd0;
            d_cached_rem_q <= 32'd0;
            reorder_scan_pending <= 1'b0;
            reorder_scan_dirty <= 1'b0;
            reorder_head_valid <= 1'b0;
            reorder_head_seq <= 32'd0;
            d_scan_min_valid <= 1'b0;
            d_scan_min_seq <= 32'd0;
            d_scan_min_end <= 32'd0;
            pre_scan_active <= 1'b0;
            pre_hit_valid <= 1'b0;
            pre_rem_valid <= 1'b0;
            pre_hit_fin <= 1'b0;
            d_fast_armed <= 1'b0;
            d_fast_prefetched <= 1'b0;
            d_fast_first_n <= 5'd0;
            pre_hit_slot <= {REORDER_SLOT_BITS{1'b0}};
            cache_read_slot <= {REORDER_SLOT_BITS{1'b0}};
            pre_target_rcv <= 32'd0;
            pre_rem_seq <= 32'd0;
            pre_rem_end <= 32'd0;
            pre_hit_seq <= 32'd0;
            pre_hit_end <= 32'd0;
            pre_hit_len <= 16'd0;
            pre_hit_rem <= 16'd0;
            pre_hit_skip <= {REORDER_OFFSET_BITS{1'b0}};
            reorder_stored <= 32'd0;
            reorder_full <= 32'd0;
            reorder_slot_full <= 32'd0;
            reorder_page_full <= 32'd0;
            reorder_replayed <= 32'd0;
            reorder_retired <= 32'd0;
            reorder_highwater <= 32'd0;
            reorder_both_full <= 32'd0;
            reorder_pages_alloc_total <= 32'd0;
            reorder_reject_free_pages_sum <= 32'd0;
            reorder_pages_highwater <= 8'd0;
            max_reject_free_pages <= 8'd0;
            last_reject_free_pages <= 8'd0;
            last_alloc_req_pages <= 4'd0;
            last_reject_req_pages <= 4'd0;
            cache_alloc_req <= 1'b0;
            bg_req_pages_q <= 3'd0;
            cache_write_en <= 1'b0;
            cache_write_addr <= {REORDER_OFFSET_BITS{1'b0}};
            cache_read_addr <= {REORDER_OFFSET_BITS{1'b0}};
            cache_write_data <= 128'd0;
            cache_write_keep <= 16'd0;
            bg_state <= BG_IDLE;
            bg_read_addr <= {FRAME_BITS{1'b0}};
            bg_left <= 16'd0;
            bg_total <= 16'd0;
            delivery_state <= D_IDLE;
            delivery_left <= 16'd0;
            delivery_total <= 16'd0;
            delivery_fin <= 1'b0;
            delivery_release <= 1'b0;
            pending_cache_seq <= 32'd0;
            pending_cache_end <= 32'd0;
            pending_cache_len <= 16'd0;
            pending_cache_fin <= 1'b0;
            pending_cache_addr <= {FRAME_BITS{1'b0}};
            bg_seq <= 32'd0;
            bg_end <= 32'd0;
            bg_fin <= 1'b0;
            sack_enabled <= 1'b0;
            parsed_sack_ok <= 1'b0;
            sack_b_valid <= 3'b000;
            for (integer sb = 0; sb < 3; sb = sb + 1) begin
                sack_b_left[sb] <= 32'd0;
                sack_b_right[sb] <= 32'd0;
            end
            sack_ack_pending <= 1'b0;
            sack_cand_left <= 32'd0;
            sack_cand_right <= 32'd0;
            dsack_pending <= 1'b0;
            dsack_left <= 32'd0;
            dsack_right <= 32'd0;
            psh_seg_cnt <= 3'd0;
            stall_credit_psh_q <= 1'b0;
            stall_supply_psh_q <= 1'b0;
            pkt_sack_seen <= 1'b0;
            pkt_min_sack_left <= 32'd0;
            pkt_min_sack_right <= 32'd0;
            pkt_sacked_raw <= 32'd0;
            sack_blk_v_q <= 1'b0;
            sack_blk_ok_q <= 1'b0;
            sack_blk_l_q <= 32'd0;
            sack_blk_r_q <= 32'd0;
            sack_blk_len_q <= 32'd0;
            fast_sack_rem <= 3'd0;
            fast_sack_first <= 1'b0;
            opt_sack_after <= 8'd0;
            rx_sack_valid <= 1'b0;
            sack_retx_active <= 1'b0;
            rx_sack_left <= 32'd0;
            rx_sack_right <= 32'd0;
            rx_sacked_bytes <= 32'd0;
            sack_retx_cursor <= 32'd0;
            guard_pending <= 1'b0;
            guard_una <= 32'd0;
            guard_timer <= 16'd0;
            guard_sub <= {US4_SUB_BITS{1'b0}};
            send_timeout_q <= 1'b0;
            probe_due_q <= 1'b0;
            ack_policy <= (ACK_POLICY_DEFAULT != 0);
            ack_delay_count <= 0;
            state <= IDLE;
            tcp_state <= LISTEN;
            wadr_local_reg <= {RX_ADDR_BITS{1'b0}};
            USER_RX_WADR <= {RX_ADDR_BITS{1'b0}};
            USER_RX_WDAT <= 128'd0;
            rx_read_addr <= {FRAME_BITS{1'b0}};
            builder_valid <= 1'b0;
        cyc_data_fire_q <= 1'b0;
            udp_body_busy <= 1'b0;
            packet_length <= {FRAME_BITS{1'b0}};
            r_hdr_off_q <= {FRAME_BITS{1'b0}};
            r_skip_bytes_q <= 32'd0;
            r_following_bytes_q <= 32'd0;
            r_future_gap_q <= 32'd0;
            r_seg_end_q <= 32'd0;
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
            fast_bg_len_ub_q <= 16'd0;
            payload_len_fast_q <= 16'd0;
            future_gap_fast_q <= 32'd0;
            seg_seq <= 32'd0;
            seg_ack <= 32'd0;
            hdr46_49 <= 32'd0;
            fast_prefetch_ok <= 1'b0;
            bg_prefetch_ok <= 1'b0;
            seg_gt_rcv_fast_q <= 1'b0;
            max_wire_right <= 32'd0;
            max_wire_right_p7 <= 32'd0;
            uncommitted_written_q <= 16'd0;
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
            ssthresh <= TX_FLIGHT_CAP_MAX;
            ca_credit <= 32'd0;
            dup_acks <= 3'd0;
            retries <= 4'd0;
            in_recovery <= 1'b0;
            partial_seen <= 1'b0;
            recover_end <= 32'd0;
            recovery_boundary_passed <= 1'b0;
            rto_ms <= 16'd200;
            persist_ms <= 16'd1000;
            retry_stamp <= 32'd0;
            persist_stamp <= 32'd0;
            srtt8 <= 32'd0;
            rttvar4 <= 32'd0;
            rtt_start <= 32'd0;
            rtt_start_u4 <= 16'd0;
            srtt_u4_x8 <= 19'd0;
            rttvar_u4_x4 <= 18'd0;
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
            guard_short_snapshot <= 192'd0;
            reorder_snapshot <= 128'd0;
            ext_reorder_snapshot <= 128'd0;
            page_reorder_snapshot <= 128'd0;
            cycle_telemetry_snapshot <= 256'd0;
            ext_cycle_snapshot <= 128'd0;
            snapshot_id <= 32'd0;
            lite_snap_id <= 32'd0;
            last_accepted_ack <= 32'd0;
            rx_zero_win_acks <= 16'd0;
            sack_multi_frames <= 16'd0;
            cyc_est_acc <= 36'd0;
            cyc_rx_unread_acc <= 36'd0;
            cyc_tx_afull_acc <= 36'd0;
            cyc_not_ready_room_acc <= 36'd0;
            cyc_cwnd_short_acc <= 36'd0;
            cyc_rwin_short_acc <= 36'd0;
            cyc_tx_wait_acc <= 36'd0;
            cur_tx_gap_us4 <= 16'd0;
            max_tx_gap_us4 <= 16'd0;
            data_psh_frames <= 32'd0;
            pure_ack_frames <= 32'd0;
            cur_tx_gap_sub <= {US4_SUB_BITS{1'b0}};
            cyc_est_q <= 1'b0;
            cyc_rx_ge_mss_q <= 1'b0;
            cyc_afull_q <= 1'b0;
            cyc_not_ready_room_q <= 1'b0;
            cyc_cwnd_lt_mss_q <= 1'b0;
            cyc_rwin_lt_mss_q <= 1'b0;
            cyc_tx_wait_q <= 1'b0;
            cyc_gap_act_q <= 1'b0;
            cyc_data_fire_q <= 1'b0;
            lite_snapshot <= 512'd0;
            ack_only_mode <= 1'b0;
            parsed_mss <= 16'd536;
            option_index <= 8'd0;
            option_end <= 8'd0;
            copy_left <= 16'd0;
            copy_total <= 16'd0;
            copy_fin <= 1'b0;
            pending_write_bytes <= 5'd0;
            tx_kind <= KIND_TCP;
            out_mac <= 48'd0;
            out_ip <= 32'd0;
            out_port <= 16'd0;
            out_seq <= 32'd0;
            out_offset_q <= {TX_ADDR_BITS{1'b0}};
            for (integer rq = 0; rq < 4; rq = rq + 1) out_idle_row3_q[rq] <= {TX_ROW_BITS{1'b0}};
            out_ack <= 32'd0;
            out_flags <= 8'd0;
            out_window <= 16'd0;
            out_payload <= 16'd0;
            out_tcp_header <= 8'd20;
            out_sack_perm <= 1'b0;
            out_sack_count <= 2'd0;
            out_sack_l0 <= 32'd0;
            out_sack_r0 <= 32'd0;
            out_sack_l1 <= 32'd0;
            out_sack_r1 <= 32'd0;
            out_sack_l2 <= 32'd0;
            out_sack_r2 <= 32'd0;
            unsent_q <= 32'd0;
            eff_pipe_sack_q <= 32'd0;
            sack_win_cap_q <= 16'd0;
            sack_pipe_hold <= 1'b0;
            new_length_q <= 16'd0;
            replay_length_q <= 16'd0;
            rto_length_q <= 16'd0;
            rto_first_length_q <= 16'd0;
            sack_retx_len_q <= 16'd0;
            control_request_valid <= 1'b0;
            control_body_valid <= 1'b0;
            control_request_reject <= 1'b0;
            control_response_grant <= 1'b0;
            control_body_data <= 8'd0;
            control_fill_left <= 8'd0;
            control_last_grant <= 1'b0;
            sched_hold <= 1'b0;
            cwnd_upd_pending <= 1'b0;
            dup_upd_pending <= 1'b0;
            dup_pkt_sack_q <= 1'b0;
            dup_pure_ok_q <= 1'b0;
            dup_sack_hint_q <= 1'b0;
            peer_mss_x3_q <= 32'd1608;
            ack_adv_q <= 32'd0;
            flight_after_q <= 32'd0;
            partial_def_q <= 32'd0;
            ack_seg_q <= 32'd0;
            ack_min_sack_left_q <= 32'd0;
            ack_rec_thresh_q <= 32'd0;
            ack_ge_mss_q <= 1'b0;
            ack_is_partial_q <= 1'b0;
            ack_was_rec_q <= 1'b0;
            ack_pkt_sack_q <= 1'b0;
            ack_sack_hint_q <= 1'b0;
        end else begin
            // 8-clock shift-and-add effective TX_FLIGHT_CAP calculator for 0x0260 tx_flight_mss_cfg (0 DSPs!)
            if (cap_calc_busy) begin : cap_calc_blk
                reg [31:0] next_acc, capped_v;
                next_acc = cap_calc_acc + (cap_calc_k[0] ? cap_calc_m : 32'd0);
                if (cap_calc_k[7:1] == 7'd0) begin
                    capped_v = min32(TX_FLIGHT_CAP_MAX, (next_acc < {16'd0, peer_mss}) ? {16'd0, peer_mss} : next_acc);
                    eff_tx_flight_cap_q <= capped_v;
                    if (tcp_state == SYN_RCVD) begin
                        if (cwnd > capped_v) cwnd <= capped_v;
                        if (ssthresh > capped_v) ssthresh <= capped_v;
                    end
                    cap_calc_busy <= 1'b0;
                end else begin
                    cap_calc_acc <= next_acc;
                    cap_calc_m <= {cap_calc_m[30:0], 1'b0};
                    cap_calc_k <= {1'b0, cap_calc_k[7:1]};
                end
            end
            // Registered TX credit + SACK pipe lengths + pre-registered zero-runt stall-imminent PSH flags
            peer_mss_x3_q <= peer_mss_x3;
            unsent_q <= unsent;
            stall_credit_psh_q <= (avail_win16 < {peer_mss[14:0], 1'b0});
            stall_supply_psh_q <= !USER_TX_AFULL && (app_quiet >= 8'd8) &&
                (unsent < ({16'd0, peer_mss} << 1)) && (USER_TX_B == 5'd0);

            // Always-on 1-stage pipelined cycle-level hardware telemetry (0x0380..0x039F, 16-clk = 81.92 ns units)
            cyc_est_q <= (tcp_state == ESTABLISHED);
            cyc_rx_ge_mss_q <= (tcp_state == ESTABLISHED) && rx_occ_ge_mss;
            cyc_afull_q <= (tcp_state == ESTABLISHED) && USER_TX_AFULL;
            cyc_not_ready_room_q <= (tcp_state == ESTABLISHED) && !USER_TX_AFULL && rx_occ_ge_mss &&
                (unsent_q < {16'd0, peer_mss}) && (avail_win16 >= peer_mss) && !data_ready;
            cyc_cwnd_lt_mss_q <= (tcp_state == ESTABLISHED) && (avail_cwnd16 < peer_mss);
            cyc_rwin_lt_mss_q <= (tcp_state == ESTABLISHED) && (avail_rwin16 < peer_mss);
            cyc_tx_wait_q <= (tcp_state == ESTABLISHED) && data_ready &&
                !(schedule_safe && builder_schedule_ready && !builder_valid && !tx_flush);
            cyc_gap_act_q <= (tcp_state == ESTABLISHED) && (rx_occ_ge_mss || (unsent_q != 32'd0));

            if (cyc_est_q) cyc_est_acc <= cyc_est_acc + 36'd1;
            if (cyc_rx_ge_mss_q) cyc_rx_unread_acc <= cyc_rx_unread_acc + 36'd1;
            if (cyc_afull_q) cyc_tx_afull_acc <= cyc_tx_afull_acc + 36'd1;
            if (cyc_not_ready_room_q) cyc_not_ready_room_acc <= cyc_not_ready_room_acc + 36'd1;
            if (cyc_cwnd_lt_mss_q) cyc_cwnd_short_acc <= cyc_cwnd_short_acc + 36'd1;
            if (cyc_rwin_lt_mss_q) cyc_rwin_short_acc <= cyc_rwin_short_acc + 36'd1;
            if (cyc_tx_wait_q) cyc_tx_wait_acc <= cyc_tx_wait_acc + 36'd1;

            if (!cyc_gap_act_q || cyc_data_fire_q) begin
                cur_tx_gap_sub <= {US4_SUB_BITS{1'b0}};
                cur_tx_gap_us4 <= 16'd0;
            end else if (cur_tx_gap_sub == (US4_CYCLES - 1)) begin
                cur_tx_gap_sub <= {US4_SUB_BITS{1'b0}};
                if (cur_tx_gap_us4 != 16'hffff) begin
                    cur_tx_gap_us4 <= cur_tx_gap_us4 + 16'd1;
                    if ((cur_tx_gap_us4 + 16'd1) > max_tx_gap_us4)
                        max_tx_gap_us4 <= cur_tx_gap_us4 + 16'd1;
                end
            end else begin
                cur_tx_gap_sub <= cur_tx_gap_sub + 1'b1;
            end
            sack_blk_v_q <= 1'b0;
            if (sack_blk_v_q) begin
                pkt_sack_seen <= eff_pkt_sack_seen;
                pkt_min_sack_left <= eff_pkt_min_l;
                pkt_min_sack_right <= eff_pkt_min_r;
                pkt_sacked_raw <= eff_pkt_sacked_raw;
            end
            if (tcp_state != LISTEN) begin
                case ({bg_commit, delivery_retire})
                    2'b10: begin
                        reorder_count <= reorder_count + 1'b1;
                        if ({{(31-REORDER_SLOT_BITS){1'b0}}, reorder_count + 1'b1} > reorder_highwater)
                            reorder_highwater <= {{(31-REORDER_SLOT_BITS){1'b0}}, reorder_count + 1'b1};
                    end
                    2'b01: reorder_count <= reorder_count - 1'b1;
                    2'b11: begin
                        reorder_count <= reorder_count;
                        if ({{(31-REORDER_SLOT_BITS){1'b0}}, reorder_count} > reorder_highwater)
                            reorder_highwater <= {{(31-REORDER_SLOT_BITS){1'b0}}, reorder_count};
                    end
                    default: reorder_count <= reorder_count;
                endcase
                if (!cache_alloc_busy && !cache_retire_busy && (eff_used_pages > reorder_pages_highwater))
                    reorder_pages_highwater <= eff_used_pages;
            end
            eff_pipe_sack_q <= (flight_less_sack_comb > sack_hole_rem_comb) ?
                (flight_less_sack_comb - sack_hole_rem_comb) : 32'd0;
            sack_win_cap_q <= sack_win_cap_w[15:0];
            sack_pipe_hold <= sched_hold && (rx_sack_valid || sack_retx_active);
            new_length_q <= new_length16_w;
            replay_length_q <= replay_credit[15:0];
            rto_length_q <= min32({16'd0, peer_mss}, min32(snd_nxt - rto_cursor, rto_credit));
            rto_first_length_q <= min32(replay_credit, peer_window);
            sack_retx_len_q <= sack_retx_len16_w;
            send_timeout_q <= send_timeout_raw;
            probe_due_q <= probe_due_raw;

            if (!sack_report_active || !sack_enabled)
                sack_ack_pending <= 1'b0;
            if (!sack_enabled || !seq_le(dsack_right, rcv_nxt))
                dsack_pending <= 1'b0;

            if (guard_pending) begin
                if (guard_cancel) begin
                    guard_pending <= 1'b0;
                end else if (guard_timer < eff_guard_u4_q) begin
                    if (guard_sub == (US4_CYCLES - 1)) begin
                        guard_sub <= {US4_SUB_BITS{1'b0}};
                        guard_timer <= guard_timer + 16'd1;
                    end else begin
                        guard_sub <= guard_sub + 1'b1;
                    end
                end
            end

            // Stage 2 of 2-cycle cwnd & SACK recovery update (Timing Surgery #3 preserved at 195.3125 MHz)
            if (cwnd_upd_pending && (tcp_state != LISTEN)) begin
                cwnd_upd_pending <= 1'b0;
                sched_hold <= 1'b1;
                if (ack_was_rec_q) begin
                    ca_credit <= 32'd0;
                    if (ack_is_partial_q) begin
                        rtt_active <= 1'b0;
                        partial_seen <= 1'b1;
                        if (ack_pkt_sack_q) begin
                            cwnd <= ssthresh;
                            if (seq_lt(sack_retx_cursor, ack_seg_q)) begin
                                sack_retx_cursor <= ack_seg_q;
                                sack_retx_active <= 1'b1;
                            end else if (!sack_retx_active && seq_lt(ack_seg_q, ack_min_sack_left_q)) begin
                                if (loss_guard_units == 8'd0) begin
                                    sack_retx_cursor <= ack_seg_q;
                                    sack_retx_active <= 1'b1;
                                end else begin
                                    guard_pending <= 1'b1;
                                    guard_una <= ack_seg_q;
                                    guard_timer <= 16'd0;
                                    guard_sub <= {US4_SUB_BITS{1'b0}};
                                end
                            end
                        end else begin
                            need_retx <= 1'b1;
                            cwnd <= min32(TX_FLIGHT_CAP, (partial_win_q < {16'd0, peer_mss}) ? {16'd0, peer_mss} : partial_win_q);
                        end
                    end else begin
                        in_recovery <= 1'b0;
                        partial_seen <= 1'b0;
                        sack_retx_active <= 1'b0;
                        recovery_exits <= recovery_exits + 1'b1;
                        if (recovery_exit_policy) begin
                            cwnd <= ssthresh;
                            burst_budget <= {16'd0, peer_mss} << 1;
                            burst_active <= (flight_after_q + ({16'd0, peer_mss} << 1)) < ssthresh;
                        end else begin
                            cwnd <= min32(ssthresh, ((flight_after_q > {16'd0, peer_mss}) ? flight_after_q : {16'd0, peer_mss}) + {16'd0, peer_mss});
                            burst_active <= 1'b0;
                            burst_budget <= 32'd0;
                        end
                        if (ack_sack_hint_q && !rto_active) begin
                            if (loss_guard_units == 8'd0) begin
                                sack_retx_active <= 1'b1;
                                sack_retx_cursor <= ack_seg_q;
                                recover_end <= snd_nxt;
                                in_recovery <= 1'b1;
                                recovery_boundary_passed <= 1'b0;
                                burst_active <= 1'b0;
                                burst_budget <= 32'd0;
                            end else begin
                                guard_pending <= 1'b1;
                                guard_una <= ack_seg_q;
                                guard_timer <= 16'd0;
                                guard_sub <= {US4_SUB_BITS{1'b0}};
                            end
                        end
                    end
                end else begin
                    if (cwnd < ssthresh) begin
                        cwnd <= min32(TX_FLIGHT_CAP, cwnd + min32(ack_adv_q, {16'd0, peer_mss}));
                    end else if (ca_credit + ack_adv_q >= cwnd) begin
                        cwnd <= min32(TX_FLIGHT_CAP, cwnd + {16'd0, peer_mss});
                        ca_credit <= 32'd0;
                    end else begin
                        ca_credit <= ca_credit + ack_adv_q;
                    end
                    if (burst_active) begin
                        if (flight_after_q + burst_refill_q >= cwnd) begin
                            burst_active <= 1'b0;
                            burst_budget <= 32'd0;
                        end else begin
                            burst_budget <= burst_refill_q;
                        end
                    end
                    if (ack_sack_hint_q && !rto_active && recovery_boundary_passed) begin
                        if (loss_guard_units == 8'd0) begin
                            sack_retx_active <= 1'b1;
                            sack_retx_cursor <= ack_seg_q;
                            rtt_active <= 1'b0;
                            recover_end <= snd_nxt;
                            in_recovery <= 1'b1;
                            partial_seen <= 1'b0;
                            recovery_boundary_passed <= 1'b0;
                            burst_active <= 1'b0;
                            burst_budget <= 32'd0;
                            ssthresh <= ack_rec_thresh_q;
                            cwnd <= ack_rec_thresh_q;
                            ca_credit <= 32'd0;
                        end else begin
                            guard_pending <= 1'b1;
                            guard_una <= ack_seg_q;
                            guard_timer <= 16'd0;
                            guard_sub <= {US4_SUB_BITS{1'b0}};
                        end
                    end
                end
            end

            // Stage 2 of 2-cycle dup-ACK / SACK recovery trigger (cuts ~8 logic levels off 195.3125 MHz WNS critical path!)
            if (dup_upd_pending && (tcp_state != LISTEN)) begin
                dup_upd_pending <= 1'b0;
                sched_hold <= 1'b1;
                if (dup_acks < 3'd3) dup_acks <= dup_acks + 1'b1;
                if (in_recovery) begin
                    if (!rx_sack_valid && !dup_pkt_sack_q && dup_pure_ok_q)
                        cwnd <= min32(TX_FLIGHT_CAP, cwnd + {16'd0, peer_mss});
                end else if (!rto_active && recovery_boundary_passed) begin
                    if (loss_guard_units == 8'd0) begin
                        if (((dup_acks == 3'd2) && !dup_pkt_sack_q && !rx_sack_valid) || dup_sack_hint_q) begin
                            send_timeout_q <= 1'b0;
                            retry_stamp <= ms_now;
                            rtt_active <= 1'b0;
                            recover_end <= snd_nxt;
                            in_recovery <= 1'b1;
                            partial_seen <= 1'b0;
                            recovery_boundary_passed <= 1'b0;
                            burst_active <= 1'b0;
                            burst_budget <= 32'd0;
                            ssthresh <= ack_rec_thresh_q;
                            ca_credit <= 32'd0;
                            if (dup_pkt_sack_q || rx_sack_valid) begin
                                sack_retx_active <= 1'b1;
                                sack_retx_cursor <= snd_una;
                                cwnd <= ack_rec_thresh_q;
                            end else begin
                                need_retx <= 1'b1;
                                cwnd <= min32(TX_FLIGHT_CAP, ack_rec_thresh_q + peer_mss_x3_q);
                            end
                        end
                    end else if (!guard_pending && (dup_sack_hint_q || ((dup_acks == 3'd2) && !dup_pkt_sack_q && !rx_sack_valid))) begin
                        guard_pending <= 1'b1;
                        guard_una <= snd_una;
                        guard_timer <= 16'd0;
                        guard_sub <= {US4_SUB_BITS{1'b0}};
                    end
                end
            end

            if (burst_active && (snd_nxt == snd_una) && (burst_budget < {16'd0, peer_mss}) && !cwnd_upd_pending && !dup_upd_pending) begin
                burst_active <= 1'b0;
                burst_budget <= 32'd0;
            end

            if (!need_ack) ack_wait <= 4'd0;
            else if (ack_wait != 4'd15) ack_wait <= ack_wait + 1'b1;

            if (schedule_safe && builder_schedule_ready && !builder_valid && !tx_flush) begin
                if (send_timeout && !need_syn && !need_retx) begin
                    sched_hold <= 1'b1;
                    send_timeout_q <= 1'b0;
                    guard_pending <= 1'b0;
                    rx_sack_valid <= 1'b0;
                    rx_sacked_bytes <= 32'd0;
                    sack_retx_active <= 1'b0;
                    retry_stamp <= ms_now;
                    retries <= retries + 1'b1;
                    rtt_active <= 1'b0;
                    rto_ms <= (rto_ms >= 16'd30000) ? 16'd60000 : (rto_ms << 1);
                    if (retries == 4'd0)
                        ssthresh <= recovery_threshold;
                    cwnd <= {16'd0, peer_mss};
                    ca_credit <= 32'd0;
                    dup_acks <= 3'd0;
                    in_recovery <= 1'b0;
                    partial_seen <= 1'b0;
                    recover_end <= snd_nxt;
                    recovery_boundary_passed <= 1'b0;
                    rto_active <= (tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT);
                    window_replay_only <= 1'b0;
                    rto_cursor <= snd_una;
                    burst_active <= 1'b0;
                    burst_budget <= 32'd0;
                    if (retries == 4'd8) begin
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
                    send_timeout_q <= 1'b0;
                    guard_pending <= 1'b0;
                    retry_stamp <= ms_now;
                    rtt_active <= 1'b0;
                    burst_active <= 1'b0;
                    burst_budget <= 32'd0;
                    if (rx_sack_valid && seq_lt(snd_una, rx_sack_left)) begin
                        sack_retx_active <= 1'b1;
                        sack_retx_cursor <= snd_una;
                        need_retx <= 1'b0;
                        if (!in_recovery) begin
                            recover_end <= snd_nxt;
                            in_recovery <= 1'b1;
                            partial_seen <= 1'b0;
                            recovery_boundary_passed <= 1'b0;
                            ssthresh <= recovery_threshold;
                            cwnd <= recovery_threshold;
                            ca_credit <= 32'd0;
                        end
                    end else begin
                        need_retx <= 1'b1;
                        recover_end <= snd_nxt;
                        in_recovery <= 1'b1;
                        partial_seen <= 1'b0;
                        recovery_boundary_passed <= 1'b0;
                        ssthresh <= recovery_threshold;
                        cwnd <= min32(TX_FLIGHT_CAP, recovery_threshold + peer_mss_x3_q);
                        ca_credit <= 32'd0;
                    end
                end else if (control_response_valid && (!control_last_grant ||
                    !(need_syn || retx_ready || sack_retx_ready || probe_due || rto_ready || sack_imm_ack_ready || data_ready || ack_ready || close_ready))) begin
                    builder_valid <= 1'b1;
                    tx_kind <= KIND_UDP;
                    out_mac <= control_response_mac;
                    out_ip <= control_response_ip;
                    out_port <= control_response_port;
                    out_payload <= {7'd0, control_response_length};
                    control_response_grant <= 1'b1;
                    udp_body_busy <= 1'b1;
                    control_last_grant <= 1'b1;
                end else if (need_syn || retx_ready || sack_retx_ready || probe_due || rto_ready || sack_imm_ack_ready || data_ready ||
                    (ack_ready && (!echo_pending || (ack_wait >= 4'd8))) || close_ready) begin
                    sched_hold <= 1'b1;
                    control_last_grant <= 1'b0;
                    builder_valid <= 1'b1;
                    tx_kind <= KIND_TCP;
                    out_mac <= peer_mac;
                    out_ip <= peer_ip;
                    out_port <= peer_port;
                    out_ack <= rcv_nxt;
                    out_window <= receive_wire_window;
                    out_tcp_header <= 8'd20;
                    out_sack_perm <= 1'b0;
                    out_sack_count <= 2'd0;
                    out_sack_l0 <= sack_b_left[0];
                    out_sack_r0 <= sack_b_right[0];
                    out_sack_l1 <= sack_b_left[1];
                    out_sack_r1 <= sack_b_right[1];
                    out_sack_l2 <= sack_b_left[2];
                    out_sack_r2 <= sack_b_right[2];
                    out_payload <= 16'd0;
                    out_seq <= snd_nxt;
                    out_offset_q <= snd_nxt[TX_ADDR_BITS-1:0] - data_base[TX_ADDR_BITS-1:0];
                    for (integer rq = 0; rq < 4; rq = rq + 1) out_idle_row3_q[rq] <= calc_row3_hdr20(snd_nxt, data_base);
                    out_flags <= 8'h10;
                    last_advertised_window <= receive_wire_window;
                    last_advertised_right <= receive_right;
                    if (!need_syn && seq_lt(max_wire_right, receive_right)) begin
                        max_wire_right <= receive_right;
                        max_wire_right_p7 <= receive_right + WIN_QUANT_MASK;
                    end
                    if (!sack_ack_pending && !dsack_pending) begin
                        ack_delay_count <= 0;
                        need_ack <= 1'b0;
                        ack_coalesce <= 1'b0;
                        ack_segments <= 2'd0;
                        ack_wait <= 4'd0;
                    end
                    if (need_syn) begin
                        need_syn <= 1'b0;
                        out_seq <= data_base + INITIAL_STREAM_OFFSET - 32'd1;
                        out_offset_q <= {TX_ADDR_BITS{1'b0}};
                        out_flags <= 8'h12;
                        out_sack_perm <= sack_enabled;
                        out_tcp_header <= (window_scale_enabled && sack_enabled) ? 8'd32 :
                                          ((window_scale_enabled || sack_enabled) ? 8'd28 : 8'd24);
                        out_window <= syn_window;
                        last_advertised_window <= syn_window;
                        last_advertised_right <= rcv_nxt + {16'd0, syn_window};
                        if (seq_lt(max_wire_right, rcv_nxt + {16'd0, syn_window})) begin
                            max_wire_right <= rcv_nxt + {16'd0, syn_window};
                            max_wire_right_p7 <= rcv_nxt + {16'd0, syn_window} + WIN_QUANT_MASK;
                        end
                    end else if (retx_ready) begin
                        need_retx <= 1'b0;
                        out_seq <= snd_una;
                        out_offset_q <= snd_una[TX_ADDR_BITS-1:0] - data_base[TX_ADDR_BITS-1:0];
                        for (integer rq = 0; rq < 4; rq = rq + 1) out_idle_row3_q[rq] <= calc_row3_hdr20(snd_una, data_base);
                        out_payload <= replay_length_q;
                        out_flags <= 8'h18;
                        cyc_data_fire_q <= 1'b1;
                        if (rto_active) begin
                            out_payload <= rto_first_length_q;
                            if (seq_lt(rto_cursor, snd_una + {16'd0, rto_first_length_q}))
                                rto_cursor <= snd_una + {16'd0, rto_first_length_q};
                            if (!window_replay_only) rto_replays <= rto_replays + 1'b1;
                        end
                        if ((tcp_state == LAST_ACK) && (snd_una == fin_seq)) begin
                            out_payload <= 16'd0;
                            out_flags <= 8'h11;
                            cyc_data_fire_q <= 1'b0;
                        end else begin
                            data_psh_frames <= data_psh_frames + 32'd1;
                        end
                        retransmits <= retransmits + 1'b1;
                        rtt_active <= 1'b0;
                    end else if (sack_retx_ready) begin
                        out_seq <= sack_retx_cursor;
                        out_offset_q <= sack_retx_cursor[TX_ADDR_BITS-1:0] - data_base[TX_ADDR_BITS-1:0];
                        for (integer rq = 0; rq < 4; rq = rq + 1) out_idle_row3_q[rq] <= calc_row3_hdr20(sack_retx_cursor, data_base);
                        out_payload <= sack_retx_len_q;
                        out_flags <= 8'h18;
                        cyc_data_fire_q <= 1'b1;
                        data_psh_frames <= data_psh_frames + 32'd1;
                        sack_retx_cursor <= sack_retx_cursor + {16'd0, sack_retx_len_q};
                        if (!seq_lt(sack_retx_cursor + {16'd0, sack_retx_len_q}, rx_sack_left))
                            sack_retx_active <= 1'b0;
                        retransmits <= retransmits + 1'b1;
                        rtt_active <= 1'b0;
                    end else if (probe_due) begin
                        probe_due_q <= 1'b0;
                        out_seq <= snd_una;
                        out_offset_q <= snd_una[TX_ADDR_BITS-1:0] - data_base[TX_ADDR_BITS-1:0];
                        for (integer rq = 0; rq < 4; rq = rq + 1) out_idle_row3_q[rq] <= calc_row3_hdr20(snd_una, data_base);
                        out_payload <= 16'd1;
                        out_flags <= 8'h18;
                        cyc_data_fire_q <= 1'b1;
                        data_psh_frames <= data_psh_frames + 32'd1;
                        if (snd_una == snd_nxt) snd_nxt <= snd_nxt + 1'b1;
                        persist_stamp <= ms_now;
                        persist_ms <= (persist_ms >= 16'd30000) ? 16'd60000 : (persist_ms << 1);
                        rtt_active <= 1'b0;
                    end else if (rto_ready) begin
                        out_seq <= rto_cursor;
                        out_offset_q <= rto_cursor[TX_ADDR_BITS-1:0] - data_base[TX_ADDR_BITS-1:0];
                        for (integer rq = 0; rq < 4; rq = rq + 1) out_idle_row3_q[rq] <= calc_row3_hdr20(rto_cursor, data_base);
                        out_payload <= rto_length_q;
                        out_flags <= 8'h18;
                        cyc_data_fire_q <= 1'b1;
                        data_psh_frames <= data_psh_frames + 32'd1;
                        if (rx_sack_valid && !seq_lt(rto_cursor + {16'd0, rto_length_q}, rx_sack_left) &&
                            seq_lt(rto_cursor + {16'd0, rto_length_q}, rx_sack_right))
                            rto_cursor <= rx_sack_right;
                        else
                            rto_cursor <= rto_cursor + {16'd0, rto_length_q};
                        retransmits <= retransmits + 1'b1;
                        if (!window_replay_only) rto_replays <= rto_replays + 1'b1;
                        rtt_active <= 1'b0;
                    end else if (sack_imm_ack_ready) begin
                        pure_ack_frames <= pure_ack_frames + 32'd1;
                        if (dsack_active) begin
                            out_sack_l0 <= dsack_left;
                            out_sack_r0 <= dsack_right;
                            out_sack_l1 <= sack_b_left[0];
                            out_sack_r1 <= sack_b_right[0];
                            out_sack_l2 <= sack_b_left[1];
                            out_sack_r2 <= sack_b_right[1];
                            if (sack_b1_act) begin
                                out_sack_count <= 2'd3;
                                out_tcp_header <= 8'd48;
                                if (sack_multi_frames != 16'hffff) sack_multi_frames <= sack_multi_frames + 16'd1;
                            end else if (sack_b0_act) begin
                                out_sack_count <= 2'd2;
                                out_tcp_header <= 8'd40;
                                if (sack_multi_frames != 16'hffff) sack_multi_frames <= sack_multi_frames + 16'd1;
                            end else begin
                                out_sack_count <= 2'd1;
                                out_tcp_header <= 8'd32;
                            end
                        end else begin
                            out_sack_l0 <= sack_b_left[0];
                            out_sack_r0 <= sack_b_right[0];
                            out_sack_l1 <= sack_b_left[1];
                            out_sack_r1 <= sack_b_right[1];
                            out_sack_l2 <= sack_b_left[2];
                            out_sack_r2 <= sack_b_right[2];
                            if (sack_b2_act) begin
                                out_sack_count <= 2'd3;
                                out_tcp_header <= 8'd48;
                                if (sack_multi_frames != 16'hffff) sack_multi_frames <= sack_multi_frames + 16'd1;
                            end else if (sack_b1_act) begin
                                out_sack_count <= 2'd2;
                                out_tcp_header <= 8'd40;
                                if (sack_multi_frames != 16'hffff) sack_multi_frames <= sack_multi_frames + 16'd1;
                            end else begin
                                out_sack_count <= 2'd1;
                                out_tcp_header <= 8'd32;
                            end
                        end
                        sack_ack_pending <= 1'b0;
                        dsack_pending <= 1'b0;
                        ack_delay_count <= 0;
                        need_ack <= 1'b0;
                        ack_coalesce <= 1'b0;
                        ack_segments <= 2'd0;
                        ack_wait <= 4'd0;
                    end else if (data_ready) begin
                        out_payload <= new_length_q;
                        out_flags <= data_set_psh ? 8'h18 : 8'h10;
                        psh_seg_cnt <= data_set_psh ? 3'd0 : (psh_seg_cnt + 3'd1);
                        cyc_data_fire_q <= 1'b1;
                        if (data_set_psh) data_psh_frames <= data_psh_frames + 32'd1;
                        snd_nxt <= snd_nxt + {16'd0, new_length_q};
                        if (burst_active)
                            burst_budget <= (burst_budget > {16'd0, new_length_q}) ? (burst_budget - {16'd0, new_length_q}) : 32'd0;
                        if (snd_nxt == snd_una) begin
                            send_timeout_q <= 1'b0;
                            retry_stamp <= ms_now;
                        end
                        if (!rtt_active && !in_recovery && !rto_active) begin
                            rtt_start <= ms_now;
                            rtt_start_u4 <= us4_now;
                            rtt_end_seq <= snd_nxt + {16'd0, new_length_q};
                            rtt_active <= 1'b1;
                        end
                    end else if (close_ready) begin
                        send_timeout_q <= 1'b0;
                        tcp_state <= LAST_ACK;
                        fin_seq <= snd_nxt;
                        out_flags <= 8'h11;
                        snd_nxt <= snd_nxt + 1'b1;
                        retry_stamp <= ms_now;
                        retries <= 4'd0;
                    end else begin
                        pure_ack_frames <= pure_ack_frames + 32'd1;
                        ack_delay_count <= 0;
                        need_ack <= 1'b0;
                        ack_coalesce <= 1'b0;
                        ack_segments <= 2'd0;
                        ack_wait <= 4'd0;
                        if (sack_enabled && (sack_report_active || dsack_active)) begin
                            if (dsack_active) begin
                                out_sack_l0 <= dsack_left;
                                out_sack_r0 <= dsack_right;
                                out_sack_l1 <= sack_b_left[0];
                                out_sack_r1 <= sack_b_right[0];
                                out_sack_l2 <= sack_b_left[1];
                                out_sack_r2 <= sack_b_right[1];
                                if (sack_b1_act) begin
                                    out_sack_count <= 2'd3;
                                    out_tcp_header <= 8'd48;
                                    if (sack_multi_frames != 16'hffff) sack_multi_frames <= sack_multi_frames + 16'd1;
                                end else if (sack_b0_act) begin
                                    out_sack_count <= 2'd2;
                                    out_tcp_header <= 8'd40;
                                    if (sack_multi_frames != 16'hffff) sack_multi_frames <= sack_multi_frames + 16'd1;
                                end else begin
                                    out_sack_count <= 2'd1;
                                    out_tcp_header <= 8'd32;
                                end
                            end else begin
                                out_sack_l0 <= sack_b_left[0];
                                out_sack_r0 <= sack_b_right[0];
                                out_sack_l1 <= sack_b_left[1];
                                out_sack_r1 <= sack_b_right[1];
                                out_sack_l2 <= sack_b_left[2];
                                out_sack_r2 <= sack_b_right[2];
                                if (sack_b2_act) begin
                                    out_sack_count <= 2'd3;
                                    out_tcp_header <= 8'd48;
                                    if (sack_multi_frames != 16'hffff) sack_multi_frames <= sack_multi_frames + 16'd1;
                                end else if (sack_b1_act) begin
                                    out_sack_count <= 2'd2;
                                    out_tcp_header <= 8'd40;
                                    if (sack_multi_frames != 16'hffff) sack_multi_frames <= sack_multi_frames + 16'd1;
                                end else begin
                                    out_sack_count <= 2'd1;
                                    out_tcp_header <= 8'd32;
                                end
                            end
                            sack_ack_pending <= 1'b0;
                            dsack_pending <= 1'b0;
                        end
                    end
                end
            end

            if (control_internal_commit && (RBCP_ADDR[31:8] == 24'h000002)) begin
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h09)) ack_policy <= RBCP_WD[0];
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0b)) reorder_enable <= RBCP_WD[0];
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0c)) recovery_exit_policy <= RBCP_WD[0];
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0f) && (RX_ADDR_BITS >= 19)) begin
                    large_rx_window <= RBCP_WD[0];
                    extended_rx_window <= RBCP_WD[2] && RBCP_WD[0];
                end
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0d) && (RBCP_WD <= 8'd128))
                    loss_guard_units <= RBCP_WD;
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h60)) begin
                    tx_flight_mss_cfg <= RBCP_WD;
                    if (RBCP_WD == 8'd0)
                        eff_tx_flight_cap_q <= TX_FLIGHT_CAP_MAX;
                end
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0a) && RBCP_WD[0]) begin
                    reorder_stored <= 32'd0; reorder_full <= 32'd0;
                    reorder_slot_full <= 32'd0; reorder_page_full <= 32'd0;
                    reorder_both_full <= 32'd0; reorder_pages_alloc_total <= 32'd0;
                    reorder_reject_free_pages_sum <= 32'd0; reorder_pages_highwater <= 8'd0;
                    max_reject_free_pages <= 8'd0; last_reject_free_pages <= 8'd0;
                    last_alloc_req_pages <= 4'd0; last_reject_req_pages <= 4'd0;
                    reorder_replayed <= 32'd0;
                    reorder_retired <= 32'd0; reorder_highwater <= 32'd0;
                    sack_multi_frames <= 16'd0;
                    recovery_exits <= 32'd0; rto_replays <= 32'd0;
                    rx_diagnostic_clear <= 1'b1; rx_first_full_context <= 32'd0;
                    cyc_est_acc <= 36'd0; cyc_rx_unread_acc <= 36'd0;
                    cyc_tx_afull_acc <= 36'd0; cyc_not_ready_room_acc <= 36'd0;
                    cyc_cwnd_short_acc <= 36'd0; cyc_rwin_short_acc <= 36'd0;
                    cyc_tx_wait_acc <= 36'd0;
                    cur_tx_gap_sub <= {US4_SUB_BITS{1'b0}};
                    cur_tx_gap_us4 <= 16'd0; max_tx_gap_us4 <= 16'd0;
                    data_psh_frames <= 32'd0; pure_ack_frames <= 32'd0;
                    guard_short_snapshot[127:0] <= 128'd0;
                    reorder_snapshot <= 128'd0;
                    ext_reorder_snapshot <= 128'd0;
                    page_reorder_snapshot <= 128'd0;
                    cycle_telemetry_snapshot <= 256'd0;
                    ext_cycle_snapshot <= 128'd0;
                end
                if (control_internal_write && (RBCP_ADDR[7:0] == 8'h08) && RBCP_WD[0]) begin
                    snapshot_id <= snapshot_id + 32'd1;
                    core_header_snapshot <= {
                        rx_frames, rx_bad_frames, rx_dropped, bad_ip, bad_transport,
                        bad_sequence, bad_ack, retransmits, tx_frames, tx_overflows,
                        snd_una, snd_nxt, rcv_nxt, tx_written, tx_acked,
                        {5'd0, tcp_state, 5'd0, dup_acks, peer_window_raw},
                        cwnd, {rto_ms, wadr_local_reg[15:0]}, underflows, snapshot_id + 32'd1
                    };
                    guard_short_snapshot <= {
                        {24'd0, loss_guard_units},
                        {15'd0, guard_pending, guard_timer},
                        rx_full_drops,
                        rx_format_drops,
                        {{(16-(FRONT_WORD_BITS+1)){1'b0}}, rx_words_highwater, {(16-(FRONT_DESC_BITS+1)){1'b0}}, rx_queue_highwater},
                        rx_first_full_context
                    };
                    reorder_snapshot <= {
                        reorder_stored,
                        reorder_full,
                        reorder_replayed,
                        reorder_highwater
                    };
                    ext_reorder_snapshot <= {
                        reorder_slot_full,
                        reorder_page_full,
                        reorder_retired,
                        {16'd0, sack_multi_frames}
                    };
                    page_reorder_snapshot <= {
                        reorder_both_full,
                        reorder_pages_alloc_total,
                        reorder_reject_free_pages_sum,
                        {reorder_pages_highwater, max_reject_free_pages, last_reject_free_pages, last_alloc_req_pages, last_reject_req_pages}
                    };
                    cycle_telemetry_snapshot <= {
                        cyc_est_acc[35:4],
                        cyc_rx_unread_acc[35:4],
                        cyc_tx_afull_acc[35:4],
                        cyc_not_ready_room_acc[35:4],
                        cyc_cwnd_short_acc[35:4],
                        cyc_rwin_short_acc[35:4],
                        cyc_tx_wait_acc[35:4],
                        {max_tx_gap_us4, data_psh_frames[15:0]}
                    };
                    ext_cycle_snapshot <= {
                        data_psh_frames,
                        eff_tx_flight_cap_q,
                        pure_ack_frames,
                        REORDER_MAX_OCC[15:0],
                        REORDER_MAX_PAGES[15:0]
                    };
                    lite_snap_id <= lite_snap_id + 32'd1;
                    lite_snapshot <= {
                        32'h5232_534e,
                        lite_snap_id + 32'd1,
                        {2'd0, sack_enabled, reorder_enable, window_scale_enabled, in_recovery, rto_active, USER_TX_AFULL, 2'd0, state, 5'd0, tcp_state, 4'd0, own_window_shift},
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
                        {{(32-RX_ADDR_BITS){1'b0}}, user_rx_radr_q},
                        last_accepted_ack,
                        {rx_zero_win_acks, rto_ms}
                    };
                end
            end

            // Overlapped 4-slot/cycle next-slot pre-finder (64 cycles for 256 slots!) + 1-cycle bg_commit snoop during R_COPY_WRITE and D_COPY
            begin : pre_finder_blk
                reg pre_hit_now, pre_rem_now;
                reg [31:0] pre_rem_now_seq;
                reg b0_ok, b1_ok, b2_ok, b3_ok;
                reg b0_phit, b1_phit, b2_phit, b3_phit;
                reg [1:0] psel_sub;
                reg [31:0] psel_seq, psel_end;
                reg [15:0] psel_len;
                reg psel_fin;
                reg b0_pfut, b1_pfut, b2_pfut, b3_pfut;
                reg pfut01_v, pfut23_v, use_p1_01, use_p3_23, use_p23;
                reg [31:0] pfut01_seq, pfut01_end, pfut23_seq, pfut23_end, pfut_seq, pfut_end;
                pre_hit_now = 1'b0;
                pre_rem_now = 1'b0;
                pre_rem_now_seq = pre_rem_seq;

                if (pre_scan_active && (delivery_state != D_SCAN) && (delivery_state != D_HOLD) && (delivery_state != D_RETIRE)) begin
                    if (d_scan_steps == {(QUAD_BITS+1){1'b0}}) begin
                        d_scan_idx6  <= {{(QUAD_BITS-1){1'b0}}, 1'b1};
                        d_scan_steps <= {{(QUAD_BITS){1'b0}}, 1'b1};
                    end else begin
                        b0_ok = d_b0_valid_q && !((delivery_state == D_COPY) && delivery_release && ({d_tag_idx6_q, 2'd0} == d_checked_slot));
                        b1_ok = d_b1_valid_q && !((delivery_state == D_COPY) && delivery_release && ({d_tag_idx6_q, 2'd1} == d_checked_slot));
                        b2_ok = d_b2_valid_q && !((delivery_state == D_COPY) && delivery_release && ({d_tag_idx6_q, 2'd2} == d_checked_slot));
                        b3_ok = d_b3_valid_q && !((delivery_state == D_COPY) && delivery_release && ({d_tag_idx6_q, 2'd3} == d_checked_slot));
                        b0_phit = b0_ok && seq_le(d_b0_seq_q, pre_target_rcv) && seq_lt(pre_target_rcv, d_b0_end_q + {31'd0, d_b0_fin_q});
                        b1_phit = b1_ok && seq_le(d_b1_seq_q, pre_target_rcv) && seq_lt(pre_target_rcv, d_b1_end_q + {31'd0, d_b1_fin_q});
                        b2_phit = b2_ok && seq_le(d_b2_seq_q, pre_target_rcv) && seq_lt(pre_target_rcv, d_b2_end_q + {31'd0, d_b2_fin_q});
                        b3_phit = b3_ok && seq_le(d_b3_seq_q, pre_target_rcv) && seq_lt(pre_target_rcv, d_b3_end_q + {31'd0, d_b3_fin_q});
                        if ((b0_phit || b1_phit || b2_phit || b3_phit) && !pre_hit_valid) begin
                            pre_hit_now = 1'b1;
                            pre_hit_valid <= 1'b1;
                            if (b0_phit) begin
                                psel_sub = 2'd0; psel_seq = d_b0_seq_q; psel_end = d_b0_end_q; psel_len = d_b0_len_q; psel_fin = d_b0_fin_q;
                            end else if (b1_phit) begin
                                psel_sub = 2'd1; psel_seq = d_b1_seq_q; psel_end = d_b1_end_q; psel_len = d_b1_len_q; psel_fin = d_b1_fin_q;
                            end else if (b2_phit) begin
                                psel_sub = 2'd2; psel_seq = d_b2_seq_q; psel_end = d_b2_end_q; psel_len = d_b2_len_q; psel_fin = d_b2_fin_q;
                            end else begin
                                psel_sub = 2'd3; psel_seq = d_b3_seq_q; psel_end = d_b3_end_q; psel_len = d_b3_len_q; psel_fin = d_b3_fin_q;
                            end
                            pre_hit_slot <= {d_tag_idx6_q, psel_sub};
                            pre_hit_seq  <= psel_seq;
                            pre_hit_end  <= psel_end;
                            pre_hit_len  <= psel_len;
                            pre_hit_fin  <= psel_fin;
                            pre_hit_skip <= pre_target_rcv[REORDER_OFFSET_BITS-1:0] - psel_seq[REORDER_OFFSET_BITS-1:0];
                            pre_hit_rem  <= (psel_end == psel_seq) ? 16'd0 : (psel_end[15:0] - pre_target_rcv[15:0]);
                        end

                        b0_pfut = b0_ok && seq_lt(pre_target_rcv, d_b0_seq_q) && (d_b0_end_q != d_b0_seq_q);
                        b1_pfut = b1_ok && seq_lt(pre_target_rcv, d_b1_seq_q) && (d_b1_end_q != d_b1_seq_q);
                        b2_pfut = b2_ok && seq_lt(pre_target_rcv, d_b2_seq_q) && (d_b2_end_q != d_b2_seq_q);
                        b3_pfut = b3_ok && seq_lt(pre_target_rcv, d_b3_seq_q) && (d_b3_end_q != d_b3_seq_q);
                        pfut01_v = b0_pfut || b1_pfut;
                        use_p1_01 = b1_pfut && (!b0_pfut || seq_lt(d_b1_seq_q, d_b0_seq_q));
                        pfut01_seq = use_p1_01 ? d_b1_seq_q : d_b0_seq_q;
                        pfut01_end = use_p1_01 ? d_b1_end_q : d_b0_end_q;
                        pfut23_v = b2_pfut || b3_pfut;
                        use_p3_23 = b3_pfut && (!b2_pfut || seq_lt(d_b3_seq_q, d_b2_seq_q));
                        pfut23_seq = use_p3_23 ? d_b3_seq_q : d_b2_seq_q;
                        pfut23_end = use_p3_23 ? d_b3_end_q : d_b2_end_q;
                        use_p23 = pfut23_v && (!pfut01_v || seq_lt(pfut23_seq, pfut01_seq));
                        pfut_seq = use_p23 ? pfut23_seq : pfut01_seq;
                        pfut_end = use_p23 ? pfut23_end : pfut01_end;
                        if (pfut01_v || pfut23_v) begin
                            if (!pre_rem_valid || seq_lt(pfut_seq, pre_rem_seq)) begin
                                pre_rem_now = 1'b1;
                                pre_rem_now_seq = pfut_seq;
                                pre_rem_valid <= 1'b1;
                                pre_rem_seq <= pfut_seq;
                                pre_rem_end <= pfut_end;
                            end
                        end

                        if (d_scan_steps < REORDER_QUADS) begin
                            d_scan_idx6  <= d_scan_idx6 + 1'b1;
                            d_scan_steps <= d_scan_steps + 1'b1;
                        end else begin
                            pre_scan_active <= 1'b0;
                        end
                    end
                end

                // 1-cycle bg_commit snoop: catches slots committed AFTER d_scan_idx6 passed reorder_store_slot (or when reorder_count==1)!
                if (bg_commit && ((state == R_COPY_WRITE) || (delivery_state == D_REQ0) ||
                                  (delivery_state == D_REQ1) || (delivery_state == D_COPY))) begin
                    if (seq_le(bg_seq, pre_target_rcv) && seq_lt(pre_target_rcv, bg_end + {31'd0, bg_fin})) begin
                        if (!pre_hit_valid && !pre_hit_now) begin
                            pre_hit_valid <= 1'b1;
                            pre_hit_slot <= reorder_store_slot;
                            pre_hit_seq <= bg_seq;
                            pre_hit_end <= bg_end;
                            pre_hit_len <= bg_total;
                            pre_hit_fin <= bg_fin;
                            pre_hit_skip <= pre_target_rcv[REORDER_OFFSET_BITS-1:0] - bg_seq[REORDER_OFFSET_BITS-1:0];
                            pre_hit_rem <= (bg_end == bg_seq) ? 16'd0 : (bg_end[15:0] - pre_target_rcv[15:0]);
                        end
                    end else if (seq_lt(pre_target_rcv, bg_seq) && (bg_end != bg_seq)) begin
                        if ((!pre_rem_valid && !pre_rem_now) || seq_lt(bg_seq, pre_rem_now_seq)) begin
                            pre_rem_valid <= 1'b1;
                            pre_rem_seq <= bg_seq;
                            pre_rem_end <= bg_end;
                        end
                    end
                end
            end

            // Out-of-Order delivery FSM (4-slot/cycle pipelined tag scan + 0-wait D_COMMIT->D_COPY URAM chaining)
            if (tcp_state != ESTABLISHED) begin
                delivery_state <= D_IDLE;
                d_fast_armed <= 1'b0;
                d_fast_prefetched <= 1'b0;
            end else case (delivery_state)
                D_IDLE: if (reorder_enable && reorder_scan_pending && (reorder_count != 0) &&
                            (!reorder_head_valid || seq_le(reorder_head_seq, rcv_nxt)) && (accept_window != 32'd0) &&
                            !writer_busy_for_delivery) begin
                    pre_scan_active <= 1'b0;
                    d_fast_armed <= 1'b0;
                    d_fast_prefetched <= 1'b0;
                    if (pre_hit_valid && (pre_target_rcv == rcv_nxt)) begin
                        d_checked_slot <= pre_hit_slot;
                        d_checked_seq <= pre_hit_seq;
                        d_checked_end <= pre_hit_end;
                        d_checked_len <= pre_hit_len;
                        d_checked_fin <= pre_hit_fin;
                        d_cached_skip_q <= {{(32-REORDER_OFFSET_BITS){1'b0}}, pre_hit_skip};
                        d_cached_rem_q  <= {16'd0, pre_hit_rem};
                        pre_hit_valid <= 1'b0;
                        delivery_state <= D_HOLD;
                    end else begin
                        d_scan_steps <= {(QUAD_BITS+1){1'b0}};
                        d_scan_min_valid <= 1'b0;
                        reorder_scan_dirty <= 1'b0;
                        d_scan_idx6 <= {QUAD_BITS{1'b0}};
                        pre_hit_valid <= 1'b0;
                        delivery_state <= D_SCAN;
                    end
                end
                D_SCAN: begin : d_scan_blk
                    reg b0_stale, b1_stale, b2_stale, b3_stale;
                    reg b0_hit, b1_hit, b2_hit, b3_hit;
                    reg b0_fut, b1_fut, b2_fut, b3_fut;
                    reg fut01_v, fut23_v, use_f1_01, use_f3_23, use_f23;
                    reg [1:0] sel_sub;
                    reg [31:0] sel_seq, sel_end;
                    reg [15:0] sel_len;
                    reg sel_fin;
                    reg [31:0] f01_seq, f01_end, f23_seq, f23_end, f_seq, f_end;
                    if (state == R_COPY_END) begin
                        // Restart 64-cycle scan cleanly against updated rcv_nxt so D_HOLD skip/rem registers stay invariant
                        d_scan_idx6 <= {QUAD_BITS{1'b0}};
                        d_scan_steps <= {(QUAD_BITS+1){1'b0}};
                        d_scan_min_valid <= 1'b0;
                        reorder_scan_dirty <= 1'b0;
                    end else if (d_scan_steps == {(QUAD_BITS+1){1'b0}}) begin
                        d_scan_idx6 <= d_scan_idx6 + 1'b1;
                        d_scan_steps <= {{(QUAD_BITS){1'b0}}, 1'b1};
                    end else begin
                        b0_stale = d_b0_valid_q && seq_le(d_b0_end_q + {31'd0, d_b0_fin_q}, rcv_nxt);
                        b1_stale = d_b1_valid_q && seq_le(d_b1_end_q + {31'd0, d_b1_fin_q}, rcv_nxt);
                        b2_stale = d_b2_valid_q && seq_le(d_b2_end_q + {31'd0, d_b2_fin_q}, rcv_nxt);
                        b3_stale = d_b3_valid_q && seq_le(d_b3_end_q + {31'd0, d_b3_fin_q}, rcv_nxt);
                        b0_hit   = d_b0_valid_q && !b0_stale && seq_le(d_b0_seq_q, rcv_nxt);
                        b1_hit   = d_b1_valid_q && !b1_stale && seq_le(d_b1_seq_q, rcv_nxt);
                        b2_hit   = d_b2_valid_q && !b2_stale && seq_le(d_b2_seq_q, rcv_nxt);
                        b3_hit   = d_b3_valid_q && !b3_stale && seq_le(d_b3_seq_q, rcv_nxt);
                        if (b0_stale || b1_stale || b2_stale || b3_stale) begin
                            d_checked_slot <= b0_stale ? {d_tag_idx6_q, 2'd0} :
                                              (b1_stale ? {d_tag_idx6_q, 2'd1} :
                                              (b2_stale ? {d_tag_idx6_q, 2'd2} : {d_tag_idx6_q, 2'd3}));
                            delivery_state <= D_RETIRE;
                        end else if (b0_hit || b1_hit || b2_hit || b3_hit) begin
                            if (b0_hit) begin
                                sel_sub = 2'd0; sel_seq = d_b0_seq_q; sel_end = d_b0_end_q; sel_len = d_b0_len_q; sel_fin = d_b0_fin_q;
                            end else if (b1_hit) begin
                                sel_sub = 2'd1; sel_seq = d_b1_seq_q; sel_end = d_b1_end_q; sel_len = d_b1_len_q; sel_fin = d_b1_fin_q;
                            end else if (b2_hit) begin
                                sel_sub = 2'd2; sel_seq = d_b2_seq_q; sel_end = d_b2_end_q; sel_len = d_b2_len_q; sel_fin = d_b2_fin_q;
                            end else begin
                                sel_sub = 2'd3; sel_seq = d_b3_seq_q; sel_end = d_b3_end_q; sel_len = d_b3_len_q; sel_fin = d_b3_fin_q;
                            end
                            d_checked_slot  <= {d_tag_idx6_q, sel_sub};
                            d_checked_seq   <= sel_seq;
                            d_checked_end   <= sel_end;
                            d_checked_len   <= sel_len;
                            d_checked_fin   <= sel_fin;
                            d_cached_skip_q <= rcv_nxt - sel_seq;
                            d_cached_rem_q  <= sel_end - rcv_nxt;
                            delivery_state  <= D_HOLD;
                        end else begin
                            b0_fut = d_b0_valid_q && seq_lt(rcv_nxt, d_b0_seq_q);
                            b1_fut = d_b1_valid_q && seq_lt(rcv_nxt, d_b1_seq_q);
                            b2_fut = d_b2_valid_q && seq_lt(rcv_nxt, d_b2_seq_q);
                            b3_fut = d_b3_valid_q && seq_lt(rcv_nxt, d_b3_seq_q);
                            fut01_v = b0_fut || b1_fut;
                            use_f1_01 = b1_fut && (!b0_fut || seq_lt(d_b1_seq_q, d_b0_seq_q));
                            f01_seq = use_f1_01 ? d_b1_seq_q : d_b0_seq_q;
                            f01_end = use_f1_01 ? d_b1_end_q : d_b0_end_q;
                            fut23_v = b2_fut || b3_fut;
                            use_f3_23 = b3_fut && (!b2_fut || seq_lt(d_b3_seq_q, d_b2_seq_q));
                            f23_seq = use_f3_23 ? d_b3_seq_q : d_b2_seq_q;
                            f23_end = use_f3_23 ? d_b3_end_q : d_b2_end_q;
                            use_f23 = fut23_v && (!fut01_v || seq_lt(f23_seq, f01_seq));
                            f_seq = use_f23 ? f23_seq : f01_seq;
                            f_end = use_f23 ? f23_end : f01_end;
                            if ((fut01_v || fut23_v) && (!d_scan_min_valid || seq_lt(f_seq, d_scan_min_seq))) begin
                                d_scan_min_seq <= f_seq;
                                d_scan_min_end <= f_end;
                                d_scan_min_valid <= 1'b1;
                            end
                            if (d_scan_steps == REORDER_QUADS) begin
                                reorder_scan_pending <= reorder_scan_dirty || bg_commit;
                                reorder_head_valid <= !(reorder_scan_dirty || bg_commit) && d_scan_min_valid;
                                reorder_head_seq <= d_scan_min_seq;
                                if (d_scan_min_valid && (d_scan_min_end != d_scan_min_seq) &&
                                    !sack_covers_seq(rcv_nxt, d_scan_min_seq, sack_b_valid,
                                        sack_b_left[0], sack_b_right[0], sack_b_left[1], sack_b_right[1], sack_b_left[2], sack_b_right[2]) &&
                                    (bg_state == BG_IDLE) && !remerge_active) begin
                                    remerge_active <= 1'b1;
                                    sack_cand_left <= d_scan_min_seq;
                                    sack_cand_right <= d_scan_min_end;
                                    bg_scan_idx6 <= {QUAD_BITS{1'b0}};
                                    bg_scan_cnt  <= {(QUAD_BITS+1){1'b0}};
                                    bg_scan_expanded <= 1'b0;
                                    bg_pass1_done <= 1'b0;
                                    bg_scan_done <= 1'b0;
                                end
                                delivery_state <= D_IDLE;
                            end else begin
                                d_scan_idx6  <= d_scan_idx6 + 1'b1;
                                d_scan_steps <= d_scan_steps + 1'b1;
                            end
                        end
                    end
                end
                D_RETIRE: if (delivery_retire_ready) begin
                    reorder_head_valid <= 1'b0;
                    reorder_retired <= reorder_retired + 1'b1;
                    if ((reorder_count == 1) && !bg_commit) begin
                        reorder_scan_pending <= 1'b0;
                        delivery_state <= D_IDLE;
                    end else begin
                        d_scan_idx6 <= (d_checked_slot[1:0] == 2'd3) ?
                            (d_checked_slot[REORDER_SLOT_BITS-1:2] + 1'b1) : d_checked_slot[REORDER_SLOT_BITS-1:2];
                        d_scan_steps <= {(QUAD_BITS+1){1'b0}};
                        d_scan_min_valid <= 1'b0;
                        reorder_scan_dirty <= 1'b0;
                        delivery_state <= D_SCAN;
                    end
                end
                D_HOLD: if (!writer_busy_for_delivery) begin
                    d_fast_armed <= 1'b0;
                    d_fast_prefetched <= 1'b0;
                    if ((cached_remaining == 32'd0) && !d_checked_fin) begin
                        delivery_state <= D_RETIRE;
                    end else if ((cached_remaining == 32'd0) && d_checked_fin && (accept_window != 32'd0)) begin
                        if (delivery_retire_ready) begin
                            rcv_nxt <= rcv_nxt + 1'b1;
                            advance_sack_rcv(rcv_nxt + 1'b1);
                            tcp_state <= CLOSE_WAIT;
                            need_ack <= 1'b1;
                            ack_coalesce <= 1'b0;
                            app_quiet <= 8'd0;
                            reorder_replayed <= reorder_replayed + 1'b1;
                            delivery_state <= D_RETIRE;
                        end
                    end else if (cached_accept != 32'd0) begin
                        delivery_left <= cached_accept[15:0];
                        delivery_total <= cached_accept[15:0];
                        uncommitted_written_q <= 16'd0;
                        delivery_fin <= cached_accept_fin && (cached_accept == cached_remaining);
                        delivery_release <= (cached_accept == cached_remaining) && (!d_checked_fin || cached_accept_fin);
                        cache_read_slot <= d_checked_slot;
                        cache_read_addr <= cached_skip[REORDER_OFFSET_BITS-1:0];
                        // Launch overlapped 64-cycle pre-scan for next contiguous OOO slot while D_COPY streams URAM!
                        pre_target_rcv <= rcv_nxt + cached_accept;
                        pre_hit_valid <= 1'b0;
                        pre_rem_valid <= 1'b0;
                        d_scan_idx6  <= {QUAD_BITS{1'b0}};
                        d_scan_steps <= {(QUAD_BITS+1){1'b0}};
                        pre_scan_active <= (reorder_count > 1) || bg_commit;
                        delivery_state <= D_REQ0;
                    end else begin
                        d_scan_idx6 <= d_checked_slot[REORDER_SLOT_BITS-1:2];
                        reorder_scan_pending <= 1'b1;
                        delivery_state <= D_IDLE;
                    end
                end
                D_REQ0: begin
                    cache_read_addr <= cache_read_addr + {{(REORDER_OFFSET_BITS-5){1'b0}}, copy_n};
                    delivery_state <= D_REQ1;
                end
                D_REQ1: begin
                    cache_read_addr <= cache_read_addr + {{(REORDER_OFFSET_BITS-5){1'b0}}, 5'd16};
                    delivery_state <= D_COPY;
                end
                D_COPY: begin
                    begin : d_copy_blk
                        reg [15:0] rem_after;
                        reg [3:0] w_after_low4;
                        reg [4:0] next_room_f;
                        rem_after = delivery_left - {11'd0, copy_n};
                        w_after_low4 = effective_wadr[3:0] + copy_n[3:0];
                        next_room_f = 5'd16 - {1'b0, w_after_low4};

                        USER_RX_WENB <= copy_mask;
                        USER_RX_WDAT <= copy_word;
                        pending_write_bytes <= copy_n;
                        delivery_left <= rem_after;
                        uncommitted_written_q <= uncommitted_written_q + {11'd0, copy_n};

                        if (rem_after == 16'd0) begin
                            if (d_fast_armed) begin
                                cache_read_addr <= pre_hit_skip + {{(REORDER_OFFSET_BITS-5){1'b0}}, next_room_f};
                                d_fast_prefetched <= 1'b1;
                                d_fast_first_n <= next_room_f;
                            end else begin
                                d_fast_prefetched <= 1'b0;
                            end
                            d_fast_armed <= 1'b0;
                            delivery_state <= D_COMMIT;
                        end else if ((rem_after <= 16'd16) && pre_hit_valid && (pre_hit_rem >= 16'd16) &&
                                     (accept_window >= ({16'd0, delivery_total} + 32'd32))) begin
                            cache_read_slot <= pre_hit_slot;
                            cache_read_addr <= pre_hit_skip;
                            d_fast_armed <= 1'b1;
                        end else begin
                            cache_read_addr <= cache_read_addr + {{(REORDER_OFFSET_BITS-5){1'b0}}, 5'd16};
                            d_fast_armed <= 1'b0;
                        end
                    end
                end
                D_COMMIT: begin
                    if (!(!delivery_release || delivery_retire_ready)) begin
                        d_fast_prefetched <= 1'b0;
                    end else begin : d_commit_blk
                        reg [31:0] new_rcv;
                        reg has_more_slots;
                        new_rcv = rcv_nxt + {16'd0, delivery_total} + {31'd0, delivery_fin};
                        has_more_slots = (delivery_release ? (reorder_count > 1) : (reorder_count != 0)) || bg_commit;
                        rcv_nxt <= new_rcv;
                        uncommitted_written_q <= 16'd0;
                        pre_scan_active <= 1'b0;
                        reorder_head_valid <= 1'b0;
                        d_fast_prefetched <= 1'b0;
                        if (delivery_fin) begin
                            tcp_state <= CLOSE_WAIT;
                            app_quiet <= 8'd0;
                        end
                        if (delivery_release) begin
                            reorder_head_valid <= 1'b0;
                            reorder_replayed <= reorder_replayed + 1'b1;
                        end
                        reorder_scan_pending <= has_more_slots;

                        // 0-wait D_COMMIT -> D_COPY chain (92.5..93.25 clks/frame, 100% FF-driven URAM ADDRB!)
                        advance_sack_rcv(new_rcv);
                        if (d_fast_prefetched && has_more_slots && !delivery_fin && !direct_copy_owned &&
                            (next_chain_accept >= {27'd0, d_fast_first_n})) begin
                            need_ack <= 1'b1;
                            ack_segments <= 2'd1;
                            ack_coalesce <= 1'b1;
                            d_checked_slot <= pre_hit_slot;
                            d_checked_seq <= pre_hit_seq;
                            d_checked_end <= pre_hit_end;
                            d_checked_len <= pre_hit_len;
                            d_checked_fin <= pre_hit_fin;
                            delivery_left <= next_chain_accept[15:0];
                            delivery_total <= next_chain_accept[15:0];
                            delivery_fin <= next_chain_accept_fin && (next_chain_accept[15:0] == pre_hit_rem);
                            delivery_release <= (next_chain_accept[15:0] == pre_hit_rem) && (!pre_hit_fin || next_chain_accept_fin);
                            cache_read_addr <= cache_read_addr + {{(REORDER_OFFSET_BITS-5){1'b0}}, 5'd16};
                            pre_target_rcv <= new_rcv + next_chain_accept;
                            pre_hit_valid <= 1'b0;
                            pre_rem_valid <= 1'b0;
                            d_scan_idx6  <= {QUAD_BITS{1'b0}};
                            d_scan_steps <= {(QUAD_BITS+1){1'b0}};
                            pre_scan_active <= 1'b1;
                            delivery_state <= D_COPY;
                        end else if (pre_hit_valid && has_more_slots && !delivery_fin && !direct_copy_owned &&
                                     (post_commit_accept_win != 32'd0)) begin
                            need_ack <= 1'b1;
                            ack_segments <= 2'd1;
                            ack_coalesce <= 1'b1;
                            d_checked_slot  <= pre_hit_slot;
                            d_checked_seq   <= pre_hit_seq;
                            d_checked_end   <= pre_hit_end;
                            d_checked_len   <= pre_hit_len;
                            d_checked_fin   <= pre_hit_fin;
                            d_cached_skip_q <= {{(32-REORDER_OFFSET_BITS){1'b0}}, pre_hit_skip};
                            d_cached_rem_q  <= {16'd0, pre_hit_rem};
                            pre_hit_valid <= 1'b0;
                            delivery_state <= D_HOLD;
                        end else begin
                            pre_hit_valid <= 1'b0;
                            need_ack <= 1'b1;
                            ack_segments <= 2'd2;
                            ack_coalesce <= 1'b0;
                            if (has_more_slots && pre_rem_valid && !delivery_fin &&
                                !sack_covers_seq(new_rcv, pre_rem_seq, sack_b_valid,
                                    sack_b_left[0], sack_b_right[0], sack_b_left[1], sack_b_right[1], sack_b_left[2], sack_b_right[2])) begin
                                if ((bg_state == BG_IDLE) && !remerge_active) begin
                                    sack_ack_pending <= 1'b0;
                                    remerge_active <= 1'b1;
                                    sack_cand_left <= pre_rem_seq;
                                    sack_cand_right <= pre_rem_end;
                                    bg_scan_idx6 <= {QUAD_BITS{1'b0}};
                                    bg_scan_cnt  <= {(QUAD_BITS+1){1'b0}};
                                    bg_scan_expanded <= 1'b0;
                                    bg_pass1_done <= 1'b0;
                                    bg_scan_done <= 1'b0;
                                end else begin
                                    sack_ack_pending <= sack_enabled && reorder_enable &&
                                        any_sack_after_rcv(new_rcv, sack_b_valid,
                                            sack_b_left[0], sack_b_right[0], sack_b_left[1], sack_b_right[1], sack_b_left[2], sack_b_right[2]);
                                end
                            end else if (any_sack_after_rcv(new_rcv, sack_b_valid,
                                sack_b_left[0], sack_b_right[0], sack_b_left[1], sack_b_right[1], sack_b_left[2], sack_b_right[2])) begin
                                sack_ack_pending <= sack_enabled && reorder_enable;
                            end else begin
                                sack_ack_pending <= 1'b0;
                            end
                            if (!delivery_release) d_scan_idx6 <= d_checked_slot[REORDER_SLOT_BITS-1:2];
                            delivery_state <= D_IDLE;
                        end
                    end
                end
                default: delivery_state <= D_IDLE;
            endcase

            // Main ingress protocol parser & <=95.25-cycle/frame direct in-order copy FSM
            case (state)
                IDLE: if (rx_available && !bg_owns_ingress) begin
                    pkt_sack_seen <= 1'b0;
                    pkt_min_sack_left <= 32'd0;
                    pkt_min_sack_right <= 32'd0;
                    pkt_sacked_raw <= 32'd0;
                    sack_blk_v_q <= 1'b0;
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
                    rx_read_addr <= {{(FRAME_BITS-6){1'b0}}, 6'd54};
                    fast_prefetch_ok <= 1'b0;
                    bg_prefetch_ok <= 1'b0;
                    if (!ack_policy) ack_coalesce <= 1'b0;
                    state <= R_CHECK;
                end
                R_CHECK: begin
                    state <= RELEASE;
                    fast_prefetch_ok <= 1'b0;
                    bg_prefetch_ok <= 1'b0;
                    if (common_tcp) begin
                        payload_len_fast_q <= payload_length;
                        future_gap_fast_q <= seg_seq - rcv_nxt;
                        seg_gt_rcv_fast_q <= seq_lt(rcv_nxt, seg_seq);
                        if (!copy_from_cache && (seg_seq == rcv_nxt)) begin
                            rx_read_addr <= {{(FRAME_BITS-6){1'b0}}, 6'd54} + {{(FRAME_BITS-5){1'b0}}, bytes_to_boundary};
                            fast_prefetch_ok <= 1'b1;
                        end else if (!copy_from_cache && seq_lt(rcv_nxt, seg_seq)) begin
                            rx_read_addr <= {{(FRAME_BITS-7){1'b0}}, 7'd70};
                            fast_bg_len_ub_q <= payload_length;
                            bg_prefetch_ok <= 1'b1;
                        end
                        ack_only_mode <= 1'b0;
                        state <= R_ACK;
                    end else if (common_tcp_sack) begin
                        rx_read_addr <= {{(FRAME_BITS-7){1'b0}}, 7'd66};
                        ack_only_mode <= 1'b0;
                        fast_sack_rem <= (tcp_header_length - 8'd24) >> 3;
                        fast_sack_first <= 1'b1;
                        state <= (tcp_header_length == 8'd32) ? R_FAST_SACK : R_FAST_SACK_WAIT;
                    end else if (packet_is_arp_req && ({2'd0, packet_length} >= 16'd42)) begin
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
                R_FAST_SACK_WAIT: begin
                    rx_read_addr <= {{(FRAME_BITS-7){1'b0}}, 7'd74};
                    state <= R_FAST_SACK;
                end
                R_FAST_SACK: begin
                    if (fast_sack_first && (({rx_word128[7:0], rx_word128[15:8], rx_word128[23:16]} != 24'h01_01_05) ||
                                            ((rx_word128[31:24] + 8'd22) != tcp_header_length))) begin
                        state <= R_TCP;
                    end else begin
                        fast_sack_first <= 1'b0;
                        sack_blk_v_q <= 1'b1;
                        sack_blk_ok_q <= in_sack_blk_ok;
                        sack_blk_l_q <= in_sack_l;
                        sack_blk_r_q <= in_sack_r;
                        sack_blk_len_q <= in_sack_blk_len;
                        if (fast_sack_rem <= 3'd1) begin
                            payload_len_fast_q <= payload_length;
                            future_gap_fast_q <= seg_seq - rcv_nxt;
                            seg_gt_rcv_fast_q <= seq_lt(rcv_nxt, seg_seq);
                            if (fast_sack_first) begin
                                if (!copy_from_cache && (seg_seq == rcv_nxt)) begin
                                    rx_read_addr <= {{(FRAME_BITS-7){1'b0}}, 7'd66} + {{(FRAME_BITS-5){1'b0}}, bytes_to_boundary};
                                    fast_prefetch_ok <= 1'b1;
                                end else if (!copy_from_cache && seq_lt(rcv_nxt, seg_seq)) begin
                                    rx_read_addr <= {{(FRAME_BITS-7){1'b0}}, 7'd82};
                                    fast_bg_len_ub_q <= payload_length;
                                    bg_prefetch_ok <= 1'b1;
                                end
                            end
                            state <= R_ACK;
                        end else begin
                            fast_sack_rem <= fast_sack_rem - 3'd1;
                            rx_read_addr <= rx_read_addr + {{(FRAME_BITS-4){1'b0}}, 4'd8};
                        end
                    end
                end
                R_IP: begin
                    if (({2'd0, packet_length} < 16'd34) || !packet_ipv4_hdr_ok ||
                        (ip_length < 16'd20) || (ip_length > IP_MTU[15:0]) ||
                        ({{(16-FRAME_BITS){1'b0}}, packet_length} < (16'd14 + ip_length)) || !packet_ip_valid) begin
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
                    fast_prefetch_ok <= 1'b0;
                    bg_prefetch_ok <= 1'b0;
                    if ((tcp_header_length < 8'd20) || (tcp_header_length > 8'd60) ||
                        (ip_length < (16'd20 + {8'd0, tcp_header_length})) ||
                        !packet_l4_valid || seg_flags[5]) begin
                        bad_transport <= bad_transport + 1'b1;
                        state <= RELEASE;
                    end else begin
                        parsed_mss <= 16'd536;
                        parsed_window_scale <= 1'b0;
                        parsed_window_shift <= 4'd0;
                        parsed_sack_ok <= 1'b0;
                        pkt_sack_seen <= 1'b0;
                        pkt_min_sack_left <= 32'd0;
                        pkt_min_sack_right <= 32'd0;
                        pkt_sacked_raw <= 32'd0;
                        sack_blk_v_q <= 1'b0;
                        option_index <= 8'd54;
                        option_end <= 8'd34 + tcp_header_length;
                        if (tcp_header_length == 8'd20) begin
                            state <= R_DECIDE;
                        end else begin
                            rx_read_addr <= {{(FRAME_BITS-6){1'b0}}, 6'd54};
                            state <= R_OPT_REQ0;
                        end
                    end
                end
                R_OPT_REQ0: state <= R_OPT_REQ1;
                R_OPT_REQ1: state <= R_OPTIONS;
                R_OPTIONS: begin
                    if ((option_index >= option_end) || (option_byte0 == 8'd0)) begin
                        state <= R_DECIDE;
                    end else if (option_byte0 == 8'd1) begin
                        if (option_index + 8'd1 >= option_end) begin
                            state <= R_DECIDE;
                        end else begin
                            option_index <= option_index + 8'd1;
                            rx_read_addr <= {{(FRAME_BITS-8){1'b0}}, option_index + 8'd1};
                            state <= R_OPT_REQ0;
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
                        end else if ((option_byte0 == 8'd4) && seg_flags[1] && (option_byte1 != 8'd2)) begin
                            bad_transport <= bad_transport + 1'b1;
                            state <= RELEASE;
                        end else if ((option_byte0 == 8'd5) &&
                                     (seg_flags[1] || ((option_byte1 != 8'd10) && (option_byte1 != 8'd18) &&
                                                       (option_byte1 != 8'd26) && (option_byte1 != 8'd34)))) begin
                            bad_transport <= bad_transport + 1'b1;
                            state <= RELEASE;
                        end else if ((option_byte0 == 8'd5) && sack_enabled && (tcp_state >= ESTABLISHED)) begin
                            fast_sack_rem <= (option_byte1 - 8'd2) >> 3;
                            fast_sack_first <= 1'b0;
                            opt_sack_after <= option_next[7:0];
                            rx_read_addr <= {{(FRAME_BITS-8){1'b0}}, option_index + 8'd2};
                            state <= R_OPT_SACK_REQ0;
                        end else begin
                            if ((option_byte0 == 8'd2) && (option_byte1 == 8'd4))
                                parsed_mss <= ({option_byte2, option_byte3} < LOCAL_MSS) ? {option_byte2, option_byte3} : LOCAL_MSS;
                            if ((option_byte0 == 8'd3) && seg_flags[1]) begin
                                parsed_window_scale <= 1'b1;
                                parsed_window_shift <= (option_byte2 > 8'd14) ? 4'd14 : option_byte2[3:0];
                            end
                            if ((option_byte0 == 8'd4) && seg_flags[1])
                                parsed_sack_ok <= 1'b1;
                            if (option_next[7:0] >= option_end) begin
                                state <= R_DECIDE;
                            end else begin
                                option_index <= option_next[7:0];
                                rx_read_addr <= {{(FRAME_BITS-8){1'b0}}, option_next[7:0]};
                                state <= R_OPT_REQ0;
                            end
                        end
                    end
                end
                R_OPT_SACK_REQ0: begin
                    rx_read_addr <= rx_read_addr + {{(FRAME_BITS-4){1'b0}}, 4'd8};
                    state <= R_OPT_SACK_REQ1;
                end
                R_OPT_SACK_REQ1: begin
                    rx_read_addr <= rx_read_addr + {{(FRAME_BITS-4){1'b0}}, 4'd8};
                    state <= R_OPT_SACK;
                end
                R_OPT_SACK: begin
                    sack_blk_v_q <= 1'b1;
                    sack_blk_ok_q <= in_sack_blk_ok;
                    sack_blk_l_q <= in_sack_l;
                    sack_blk_r_q <= in_sack_r;
                    sack_blk_len_q <= in_sack_blk_len;
                    if (fast_sack_rem <= 3'd1) begin
                        if (opt_sack_after >= option_end) begin
                            state <= R_DECIDE;
                        end else begin
                            option_index <= opt_sack_after;
                            rx_read_addr <= {{(FRAME_BITS-8){1'b0}}, opt_sack_after};
                            state <= R_OPT_REQ0;
                        end
                    end else begin
                        fast_sack_rem <= fast_sack_rem - 3'd1;
                        rx_read_addr <= rx_read_addr + {{(FRAME_BITS-4){1'b0}}, 4'd8};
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
                            sack_enabled <= parsed_sack_ok && reorder_enable;
                            sack_b_valid <= 3'b000;
                            sack_ack_pending <= 1'b0;
                            dsack_pending <= 1'b0;
                            psh_seg_cnt <= 3'd0;
                            rx_sack_valid <= 1'b0;
                            rx_sacked_bytes <= 32'd0;
                            sack_retx_active <= 1'b0;
                            sack_retx_cursor <= next_isn + 1'b1;
                            peer_mss <= parsed_mss;
                            peer_mss_x3_q <= ({16'd0, parsed_mss} << 1) + {16'd0, parsed_mss};
                            if (tx_flight_mss_cfg == 8'd0) begin
                                eff_tx_flight_cap_q <= TX_FLIGHT_CAP_MAX;
                                cap_calc_busy <= 1'b0;
                            end else begin
                                eff_tx_flight_cap_q <= TX_FLIGHT_CAP_MAX;
                                cap_calc_busy <= 1'b1;
                                cap_calc_k <= tx_flight_mss_cfg;
                                cap_calc_m <= {16'd0, parsed_mss};
                                cap_calc_acc <= 32'd0;
                            end
                            // RFC 6928 IW10 initial congestion window (10 * MSS = 8*MSS + 2*MSS, 0 DSP)
                            cwnd <= min32(TX_FLIGHT_CAP_MAX, ({16'd0, parsed_mss} << 3) + ({16'd0, parsed_mss} << 1));
                            ssthresh <= TX_FLIGHT_CAP_MAX;
                            ca_credit <= 32'd0;
                            in_recovery <= 1'b0;
                            partial_seen <= 1'b0;
                            recover_end <= next_isn + 1'b1;
                            recovery_boundary_passed <= 1'b0;
                            rto_active <= 1'b0;
                            window_replay_only <= 1'b0;
                            rto_cursor <= next_isn + 1'b1;
                            guard_pending <= 1'b0;
                            guard_sub <= {US4_SUB_BITS{1'b0}};
                            send_timeout_q <= 1'b0;
                            probe_due_q <= 1'b0;
                            burst_active <= 1'b0;
                            burst_budget <= 32'd0;
                            irs <= seg_seq;
                            rcv_nxt <= seg_seq + 1'b1;
                            max_wire_right <= seg_seq + 32'd1;
                            max_wire_right_p7 <= seg_seq + 32'd1 + WIN_QUANT_MASK;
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
                            rto_ms <= 16'd200;
                            persist_ms <= 16'd1000;
                            persist_stamp <= ms_now;
                            retry_stamp <= ms_now;
                            rtt_start <= ms_now;
                            rtt_start_u4 <= us4_now;
                            srtt_u4_x8 <= 19'd0;
                            rttvar_u4_x4 <= 18'd0;
                            rtt_end_seq <= next_isn + 1'b1;
                            rtt_active <= 1'b0;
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
                            end else if (seg_first_in_window) begin
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
                            end
                        end else if ((tcp_state == SYN_RCVD) && seg_flags[1] && (seg_seq == irs)) begin
                            need_syn <= 1'b1;
                        end else if (seg_flags[1]) begin
                            bad_sequence <= bad_sequence + 1'b1;
                            need_ack <= 1'b1;
                            ack_coalesce <= 1'b0;
                        end else if (seg_flags[4]) begin
                            if (seq_lt(snd_nxt, seg_ack) || ((tcp_state == SYN_RCVD) && (seg_ack != snd_nxt))) begin
                                bad_ack <= bad_ack + 1'b1;
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
                            end else if (!segment_acceptable) begin
                                bad_sequence <= bad_sequence + 1'b1;
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
                                if (sack_enabled && (tcp_state == ESTABLISHED) && !seg_flags[0] &&
                                    (payload_length != 16'd0) && (payload_length <= LOCAL_MSS) &&
                                    seq_le(seg_end_seq, rcv_nxt) &&
                                    !((seg_seq == (rcv_nxt - 32'd1)) && (payload_length == 16'd1))) begin
                                    dsack_pending <= 1'b1;
                                    dsack_left <= seg_seq;
                                    dsack_right <= seg_end_seq;
                                end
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

                    // Fast 0-wait R_ACK -> R_COPY_WRITE / BG_COPY launch (< 95.5 clks/frame across 20B & 32B SACK!)
                    if (ack_only_mode || ((tcp_state == ESTABLISHED) && (payload_length == 16'd0) && !seg_flags[0])) begin
                        rx_pop <= 1'b1;
                        state <= RELEASE_WAIT;
                    end else if (fast_prefetch_ok && (tcp_state == ESTABLISHED) && !seg_gt_rcv_fast_q &&
                                 (payload_len_fast_q != 16'd0) && (fast_inorder_accept != 32'd0)) begin
                        copy_left <= fast_inorder_accept[15:0];
                        copy_total <= fast_inorder_accept[15:0];
                        uncommitted_written_q <= 16'd0;
                        copy_fin <= seg_flags[0] && (fast_inorder_accept == {16'd0, payload_len_fast_q});
                        rx_read_addr <= rx_read_addr + {{(FRAME_BITS-5){1'b0}}, 5'd16};
                        if (delivery_state == D_IDLE) begin
                            pre_target_rcv <= rcv_nxt + fast_inorder_accept;
                            pre_hit_valid <= 1'b0;
                            pre_rem_valid <= 1'b0;
                            d_scan_idx6  <= {QUAD_BITS{1'b0}};
                            d_scan_steps <= {(QUAD_BITS+1){1'b0}};
                            pre_scan_active <= (reorder_count != 0);
                        end
                        state <= R_COPY_WRITE;
                    end else if (bg_prefetch_ok && (tcp_state == ESTABLISHED) && (payload_len_fast_q != 16'd0) &&
                                 !seg_flags[0] && reorder_enable && !bg_active &&
                                 (reorder_count < REORDER_MAX_OCC) && cache_alloc_can_fit && !reorder_valid[reorder_alloc] &&
                                 seg_gt_rcv_fast_q && (accept_window > future_gap_fast_q) && (fast_future_bytes != 32'd0)) begin
                        begin : fast_bg_blk
                            reg [31:0] fbg_seq, fbg_end;
                            reg [15:0] fbg_len;
                            bad_sequence <= bad_sequence + 1'b1;
                            fbg_seq = seg_seq;
                            fbg_len = fast_future_bytes[15:0];
                            fbg_end = fbg_seq + {16'd0, fbg_len};
                            cache_alloc_req <= 1'b1;
                            bg_req_pages_q <= (fbg_len + 16'd2047) >> 11;
                            reorder_store_slot <= reorder_alloc;
                            reorder_alloc <= reorder_alloc + 1'b1;
                            bg_read_addr <= rx_read_addr + {{(FRAME_BITS-5){1'b0}}, 5'd16};
                            bg_left <= fbg_len;
                            bg_total <= fbg_len;
                            bg_seq <= fbg_seq;
                            bg_end <= fbg_end;
                            bg_fin <= 1'b0;
                            remerge_active <= 1'b0;
                            sack_cand_left <= fbg_seq;
                            sack_cand_right <= fbg_end;
                            ooo_dup_found <= 1'b0;
                            bg_scan_idx6 <= {QUAD_BITS{1'b0}};
                            bg_scan_cnt  <= {(QUAD_BITS+1){1'b0}};
                            bg_scan_expanded <= 1'b0;
                            bg_pass1_done <= (reorder_count == 0);
                            bg_scan_done  <= (reorder_count == 0);
                            bg_state <= BG_COPY;
                            state <= IDLE;
                        end
                    end else begin
                        r_seg_end_q <= seg_end_seq;
                        r_hdr_off_q <= {{(FRAME_BITS-8){1'b0}}, 8'd34 + tcp_header_length};
                        r_skip_bytes_q <= rcv_nxt - seg_seq;
                        r_following_bytes_q <= seg_end_seq - rcv_nxt;
                        r_future_gap_q <= seg_seq - rcv_nxt;
                        state <= (delivery_state == D_COMMIT) ? R_DATA_PREP : R_DATA;
                    end

                    if (!seq_lt(seg_ack, snd_una) && !seq_lt(snd_nxt, seg_ack) &&
                        (seq_lt(snd_una, seg_ack) || !seq_lt(eff_wl1_seq, snd_wl1)) &&
                        ((eff_wl1_seq != snd_wl1) || !seq_lt(seg_ack, snd_wl2))) begin
                        peer_window <= segment_window_bytes;
                        peer_window_raw <= seg_window;
                        snd_wl1 <= eff_wl1_seq;
                        snd_wl2 <= seg_ack;
                        if (seg_window != 16'd0) begin
                            probe_due_q <= 1'b0;
                            persist_ms <= 16'd1000;
                            persist_stamp <= ms_now;
                            if ((peer_window == 32'd0) && seq_lt(seg_ack, snd_nxt) &&
                                ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT))) begin
                                send_timeout_q <= 1'b0;
                                rto_active <= 1'b1;
                                rto_cursor <= seg_ack;
                                if (!rto_active) window_replay_only <= 1'b1;
                                need_retx <= (seg_ack == snd_una);
                                retry_stamp <= ms_now;
                                rtt_active <= 1'b0;
                            end
                        end
                    end

                    if (tcp_state == SYN_RCVD) begin
                        send_timeout_q <= 1'b0;
                        tcp_state <= ESTABLISHED;
                        snd_una <= seg_ack;
                        tx_acked <= INITIAL_STREAM_OFFSET;
                        retries <= 4'd0;
                        dup_acks <= 3'd0;
                        recovery_boundary_passed <= 1'b1;
                    end else if (seq_lt(snd_una, seg_ack)) begin
                        send_timeout_q <= 1'b0;
                        snd_una <= seg_ack;
                        if (!seq_lt(seg_ack, recover_end)) recovery_boundary_passed <= 1'b1;
                        tx_acked <= ((tcp_state == LAST_ACK) && (seg_ack == snd_nxt)) ? tx_written : (seg_ack - data_base);
                        if (!(in_recovery && seq_lt(seg_ack, recover_end) && partial_seen && !eff_pkt_sack_seen))
                            retry_stamp <= ms_now;
                        retries <= 4'd0;
                        dup_acks <= 3'd0;
                        need_retx <= 1'b0;
                        guard_pending <= 1'b0;
                        if (eff_pkt_sack_seen) begin
                            rx_sack_valid <= 1'b1;
                            rx_sack_left <= eff_pkt_min_l;
                            rx_sack_right <= eff_pkt_min_r;
                            rx_sacked_bytes <= pkt_sacked_clamped;
                        end else begin
                            rx_sack_valid <= 1'b0;
                            rx_sacked_bytes <= 32'd0;
                            sack_retx_active <= 1'b0;
                        end
                        if (rto_active) begin
                            if (seq_lt(rto_cursor, seg_ack)) rto_cursor <= seg_ack;
                            if (seg_ack == snd_nxt) begin
                                rto_active <= 1'b0;
                                window_replay_only <= 1'b0;
                            end
                        end
                        rto_ms <= min32(32'd60000, (((srtt8 >> 3) + rttvar4) > 32'd200) ? ((srtt8 >> 3) + rttvar4) : 32'd200);
                        if ((tcp_state == LAST_ACK) && (seg_ack == snd_nxt)) begin
                            tcp_state <= LISTEN;
                            rx_pop <= 1'b1;
                            state <= RELEASE_WAIT;
                            need_ack <= 1'b0;
                            cwnd_upd_pending <= 1'b0;
                        end else begin
                            cwnd_upd_pending <= 1'b1;
                            ack_adv_q <= ack_advanced;
                            flight_after_q <= flight_after_ack;
                            partial_def_q <= partial_deflated;
                            ack_seg_q <= seg_ack;
                            ack_min_sack_left_q <= eff_pkt_min_l;
                            ack_rec_thresh_q <= recovery_threshold;
                            ack_ge_mss_q <= (ack_advanced >= {16'd0, peer_mss});
                            ack_is_partial_q <= seq_lt(seg_ack, recover_end);
                            ack_was_rec_q <= in_recovery;
                            ack_pkt_sack_q <= eff_pkt_sack_seen;
                            ack_sack_hint_q <= pkt_sack_loss_hint;
                        end
                    end else if (!ack_only_mode && (seg_ack == snd_una) && (snd_nxt != snd_una) && !seg_flags[0]) begin
                        if (eff_pkt_sack_seen) begin
                            rx_sack_valid <= 1'b1;
                            rx_sack_left <= eff_pkt_min_l;
                            rx_sack_right <= eff_pkt_min_r;
                            rx_sacked_bytes <= pkt_sacked_clamped;
                        end
                        if (eff_pkt_sack_seen || ((payload_length == 16'd0) && (seg_window == peer_window_raw) && (seg_window != 16'd0))) begin
                            dup_upd_pending <= 1'b1;
                            dup_pkt_sack_q <= eff_pkt_sack_seen;
                            dup_pure_ok_q <= (payload_length == 16'd0) && (seg_window == peer_window_raw) && (seg_window != 16'd0);
                            dup_sack_hint_q <= pkt_sack_loss_hint;
                            ack_rec_thresh_q <= recovery_threshold;
                        end
                    end
                    if (rtt_active && seq_le(rtt_end_seq, seg_ack)) begin
                        rtt_active <= 1'b0;
                        rtt_valid <= 1'b1;
                        if (!rtt_valid) begin
                            srtt8 <= (ms_now - rtt_start + 32'd1) << 3;
                            rttvar4 <= (ms_now - rtt_start + 32'd1) << 1;
                            srtt_u4_x8 <= {3'd0, rtt_sample_u4} << 3;
                            rttvar_u4_x4 <= {2'd0, rtt_sample_u4} << 1;
                        end else begin
                            srtt8 <= srtt8 - (srtt8 >> 3) + (ms_now - rtt_start + 32'd1);
                            rttvar4 <= rttvar4 - (rttvar4 >> 2) +
                                (((srtt8 >> 3) > (ms_now - rtt_start + 32'd1)) ?
                                 ((srtt8 >> 3) - (ms_now - rtt_start + 32'd1)) :
                                 ((ms_now - rtt_start + 32'd1) - (srtt8 >> 3)));
                            srtt_u4_x8 <= srtt_u4_x8 - (srtt_u4_x8 >> 3) + {3'd0, rtt_sample_u4};
                            rttvar_u4_x4 <= rttvar_u4_x4 - (rttvar_u4_x4 >> 2) + {2'd0, rtt_err_u4};
                        end
                    end
                end
                R_DATA_PREP: begin
                    r_skip_bytes_q <= rcv_nxt - seg_seq;
                    r_following_bytes_q <= r_seg_end_q - rcv_nxt;
                    r_future_gap_q <= seg_seq - rcv_nxt;
                    state <= R_DATA;
                end
                R_DATA: begin : r_data_blk
                    reg [31:0] r_accept_bytes, r_target_end, r_fut_room, r_fut_bytes;
                    reg r_fut_fin;
                    r_accept_bytes = min32(r_following_bytes_q, accept_window);
                    r_target_end   = (r_following_bytes_q <= accept_window) ? r_seg_end_q : accept_right;
                    r_fut_room     = (accept_window > r_future_gap_q) ? (accept_window - r_future_gap_q) : 32'd0;
                    r_fut_bytes    = min32({16'd0, payload_length}, r_fut_room);
                    r_fut_fin      = seg_flags[0] && (r_fut_room > {16'd0, payload_length});
                    state <= RELEASE;
                    if (tcp_state == ESTABLISHED) begin
                        if (seq_lt(rcv_nxt, seg_seq)) begin
                            if ((payload_length != 16'd0) || seg_flags[0]) begin
                                bad_sequence <= bad_sequence + 1'b1;
                                if (reorder_enable && (accept_window > r_future_gap_q) && ((r_fut_bytes != 32'd0) || r_fut_fin)) begin
                                    pending_cache_seq <= seg_seq;
                                    pending_cache_end <= seg_seq + r_fut_bytes;
                                    pending_cache_len <= r_fut_bytes[15:0];
                                    pending_cache_fin <= r_fut_fin;
                                    pending_cache_addr <= r_hdr_off_q;
                                    state <= R_REORDER_ALLOC;
                                end else begin
                                    need_ack <= 1'b1;
                                    ack_coalesce <= 1'b0;
                                    sack_ack_pending <= sack_enabled && sack_report_active;
                                end
                            end
                        end else if (copy_from_cache && ((payload_length != 16'd0) || seg_flags[0])) begin
                            if (r_skip_bytes_q != 32'd0) begin
                                bad_sequence <= bad_sequence + 1'b1;
                                if (sack_enabled && !seg_flags[0] && (payload_length <= LOCAL_MSS)) begin
                                    dsack_pending <= 1'b1;
                                    dsack_left <= seg_seq;
                                    dsack_right <= rcv_nxt;
                                end
                            end
                            if ((r_accept_bytes != 32'd0) || ((r_following_bytes_q == 32'd0) && seg_flags[0] && (accept_window != 32'd0))) begin
                                pending_cache_seq <= rcv_nxt;
                                pending_cache_end <= r_target_end;
                                pending_cache_len <= r_accept_bytes[15:0];
                                pending_cache_fin <= seg_flags[0] && (accept_window > r_following_bytes_q);
                                pending_cache_addr <= r_hdr_off_q + r_skip_bytes_q[FRAME_BITS-1:0];
                                state <= R_REORDER_ALLOC;
                            end else begin
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
                            end
                        end else if (r_following_bytes_q != 32'd0) begin
                            if (r_skip_bytes_q != 32'd0) begin
                                bad_sequence <= bad_sequence + 1'b1;
                                if (sack_enabled && !seg_flags[0] && (payload_length <= LOCAL_MSS)) begin
                                    dsack_pending <= 1'b1;
                                    dsack_left <= seg_seq;
                                    dsack_right <= rcv_nxt;
                                end
                            end
                            if (r_accept_bytes != 32'd0) begin
                                copy_left <= r_accept_bytes[15:0];
                                copy_total <= r_accept_bytes[15:0];
                                uncommitted_written_q <= 16'd0;
                                copy_fin <= seg_flags[0] && (r_following_bytes_q <= accept_window);
                                rx_read_addr <= r_hdr_off_q + r_skip_bytes_q[FRAME_BITS-1:0];
                                if (delivery_state == D_IDLE) begin
                                    pre_target_rcv <= r_target_end;
                                    pre_hit_valid <= 1'b0;
                                    pre_rem_valid <= 1'b0;
                                    d_scan_idx6  <= {QUAD_BITS{1'b0}};
                                    d_scan_steps <= {(QUAD_BITS+1){1'b0}};
                                    pre_scan_active <= (reorder_count != 0);
                                end
                                state <= R_COPY_REQ0;
                            end else begin
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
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
                    if (!bg_active) begin : r_reorder_alloc_blk
                        reg [2:0] req_pg_v;
                        reg slot_full_v, page_full_v;
                        req_pg_v = (pending_cache_len == 16'd0) ? 3'd0 : ((pending_cache_len + 16'd2047) >> 11);
                        slot_full_v = (reorder_count >= REORDER_MAX_OCC);
                        page_full_v = !cache_alloc_can_fit || (eff_free_pages < {5'd0, req_pg_v});
                        if (slot_full_v || page_full_v) begin
                            if (!cache_alloc_busy && !cache_retire_busy) begin
                                // Full 255-slot / 255-page cache: preserve 0x0360 compatibility & expose exact both_full + free_pages in 0x0370!
                                reorder_full <= reorder_full + 1'b1;
                                if (slot_full_v)
                                    reorder_slot_full <= reorder_slot_full + 1'b1;
                                else
                                    reorder_page_full <= reorder_page_full + 1'b1;
                                if (slot_full_v && page_full_v)
                                    reorder_both_full <= reorder_both_full + 1'b1;
                                reorder_reject_free_pages_sum <= reorder_reject_free_pages_sum + {24'd0, eff_free_pages};
                                if (eff_free_pages > max_reject_free_pages)
                                    max_reject_free_pages <= eff_free_pages;
                                last_reject_free_pages <= eff_free_pages;
                                last_reject_req_pages <= {1'b0, req_pg_v};
                                need_ack <= 1'b1;
                                ack_coalesce <= 1'b0;
                                sack_ack_pending <= sack_enabled && sack_report_active;
                                state <= RELEASE;
                            end
                        end else if (!reorder_valid[reorder_alloc]) begin
                            cache_alloc_req <= 1'b1;
                            bg_req_pages_q <= (pending_cache_len == 16'd0) ? 3'd0 : ((pending_cache_len + 16'd2047) >> 11);
                            reorder_store_slot <= reorder_alloc;
                            reorder_alloc <= reorder_alloc + 1'b1;
                            bg_read_addr <= pending_cache_addr;
                            bg_left <= pending_cache_len;
                            bg_total <= pending_cache_len;
                            bg_seq <= pending_cache_seq;
                            bg_end <= pending_cache_end;
                            bg_fin <= pending_cache_fin;
                            remerge_active <= 1'b0;
                            sack_cand_left <= pending_cache_seq;
                            sack_cand_right <= pending_cache_end;
                            ooo_dup_found <= 1'b0;
                            bg_scan_idx6 <= {QUAD_BITS{1'b0}};
                            bg_scan_cnt  <= {(QUAD_BITS+1){1'b0}};
                            bg_scan_expanded <= 1'b0;
                            bg_pass1_done <= (reorder_count == 0) || (pending_cache_end == pending_cache_seq);
                            bg_scan_done <= (reorder_count == 0) || (pending_cache_end == pending_cache_seq);
                            if (pending_cache_len == 16'd0) begin
                                bg_state <= BG_COMMIT;
                                rx_pop <= 1'b1;
                                state <= RELEASE_WAIT;
                            end else begin
                                bg_state <= BG_REQ0;
                                state <= IDLE;
                            end
                        end
                    end
                end
                R_COPY_REQ0: begin
                    rx_read_addr <= rx_read_addr + {{(FRAME_BITS-5){1'b0}}, bytes_to_boundary};
                    state <= R_COPY_REQ1;
                end
                R_COPY_REQ1: begin
                    rx_read_addr <= rx_read_addr + {{(FRAME_BITS-5){1'b0}}, 5'd16};
                    state <= R_COPY_WRITE;
                end
                R_COPY_WRITE: begin
                    USER_RX_WENB <= copy_mask;
                    USER_RX_WDAT <= copy_word;
                    pending_write_bytes <= copy_n;
                    copy_left <= copy_left - {11'd0, copy_n};
                    rx_read_addr <= rx_read_addr + {{(FRAME_BITS-5){1'b0}}, 5'd16};
                    if (copy_left == {11'd0, copy_n}) begin
                        uncommitted_written_q <= 16'd0;
                        // direct_early_pop already popped wide_frame_rx on this clock edge!
                        state <= R_COPY_END;
                    end else begin
                        uncommitted_written_q <= uncommitted_written_q + {11'd0, copy_n};
                    end
                end
                R_COPY_END: begin
                    begin : r_copy_end_blk
                        reg [31:0] new_rcv;
                        new_rcv = rcv_nxt + {16'd0, copy_total} + {31'd0, copy_fin};
                        rcv_nxt <= new_rcv;
                        advance_sack_rcv(new_rcv);
                        if (delivery_state == D_HOLD)
                            delivery_state <= D_IDLE;
                        uncommitted_written_q <= 16'd0;
                        pre_scan_active <= 1'b0;
                        if (copy_fin) begin
                            tcp_state <= CLOSE_WAIT;
                            app_quiet <= 8'd0;
                        end
                        reorder_scan_pending <= (reorder_count != 0);

                        if ((reorder_count != 0) && pre_hit_valid && !copy_fin) begin
                            need_ack <= 1'b1;
                            ack_segments <= 2'd1;
                            ack_coalesce <= 1'b1;
                        end else if ((reorder_count != 0) && pre_rem_valid && !copy_fin &&
                            !sack_covers_seq(new_rcv, pre_rem_seq, sack_b_valid,
                                sack_b_left[0], sack_b_right[0], sack_b_left[1], sack_b_right[1], sack_b_left[2], sack_b_right[2])) begin
                            need_ack <= 1'b1;
                            ack_segments <= 2'd2;
                            ack_coalesce <= 1'b0;
                            if ((bg_state == BG_IDLE) && !remerge_active) begin
                                sack_ack_pending <= 1'b0;
                                remerge_active <= 1'b1;
                                sack_cand_left <= pre_rem_seq;
                                sack_cand_right <= pre_rem_end;
                                bg_scan_idx6 <= {QUAD_BITS{1'b0}};
                                bg_scan_cnt  <= {(QUAD_BITS+1){1'b0}};
                                bg_scan_expanded <= 1'b0;
                                bg_pass1_done <= 1'b0;
                                bg_scan_done <= 1'b0;
                            end else begin
                                sack_ack_pending <= sack_enabled && reorder_enable &&
                                    any_sack_after_rcv(new_rcv, sack_b_valid,
                                        sack_b_left[0], sack_b_right[0], sack_b_left[1], sack_b_right[1], sack_b_left[2], sack_b_right[2]);
                            end
                        end else if (any_sack_after_rcv(new_rcv, sack_b_valid,
                            sack_b_left[0], sack_b_right[0], sack_b_left[1], sack_b_right[1], sack_b_left[2], sack_b_right[2])) begin
                            need_ack <= 1'b1;
                            ack_segments <= 2'd2;
                            ack_coalesce <= 1'b0;
                            sack_ack_pending <= sack_enabled && reorder_enable;
                        end else begin
                            sack_ack_pending <= 1'b0;
                            need_ack <= 1'b1;
                            ack_segments <= (ack_segments < 2'd2) ? (ack_segments + 1'b1) : 2'd2;
                            ack_coalesce <= (copy_total == peer_mss) && !copy_fin &&
                                (advertised_bytes >= ({16'd0, copy_total} + {16'd0, peer_mss}));
                        end

                        // Zero-bubble packet chaining: if no contiguous OOO drain is ready and next ingress frame is waiting,
                        // latch its descriptor right here in R_COPY_END -> R_CHECK (95.0..95.25 clks/frame for MTU 1500!)
                        if (!copy_fin && !((reorder_count != 0) && pre_hit_valid) && rx_available && !bg_owns_ingress) begin
                            pkt_sack_seen <= 1'b0;
                            pkt_min_sack_left <= 32'd0;
                            pkt_min_sack_right <= 32'd0;
                            pkt_sacked_raw <= 32'd0;
                            sack_blk_v_q <= 1'b0;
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
                            rx_read_addr <= {{(FRAME_BITS-6){1'b0}}, 6'd54};
                            fast_prefetch_ok <= 1'b0;
                            bg_prefetch_ok <= 1'b0;
                            if (!ack_policy) ack_coalesce <= 1'b0;
                            state <= R_CHECK;
                        end else begin
                            state <= IDLE;
                        end
                    end
                end
                RELEASE: begin
                    rx_pop <= 1'b1;
                    state <= RELEASE_WAIT;
                end
                RELEASE_WAIT: state <= IDLE;
                R_UDP: begin
                    if ((udp_wire_len != (ip_length - 16'd20)) || (ip_length > 16'd291) ||
                        ((udp_wire_csum != 16'd0) && !packet_l4_valid) ||
                        (rbcp_ver != 8'hff) || ((rbcp_cmd != 8'h80) && (rbcp_cmd != 8'hc0)) ||
                        ((rbcp_cmd == 8'h80) ? (ip_length != (16'd36 + {8'd0, rbcp_len})) : (ip_length != 16'd36))) begin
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
                            rx_read_addr <= {{(FRAME_BITS-6){1'b0}}, 6'd50};
                            state <= R_CONTROL_REQ0;
                        end
                    end
                end
                R_CONTROL_REQ0: begin
                    rx_read_addr <= rx_read_addr + 1'b1;
                    state <= R_CONTROL_REQ1;
                end
                R_CONTROL_REQ1: begin
                    rx_read_addr <= rx_read_addr + 1'b1;
                    state <= R_CONTROL_COPY;
                end
                R_CONTROL_COPY: begin
                    control_body_valid <= 1'b1;
                    control_body_data <= rx_word[7:0];
                    control_fill_left <= control_fill_left - 8'd1;
                    rx_read_addr <= rx_read_addr + 1'b1;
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

            // Background OOO payload writer (READ_LATENCY_B=2 ingress BRAM -> 8-URAM288 page pool)
            if (bg_active && (tcp_state != ESTABLISHED)) begin
                if ((bg_state == BG_REQ0) || (bg_state == BG_REQ1) || (bg_state == BG_COPY)) begin
                    rx_pop <= 1'b1;
                    bg_state <= BG_POP_WAIT;
                end else begin
                    bg_state <= BG_IDLE;
                end
                bg_pass1_done <= 1'b1;
                bg_scan_done <= 1'b1;
                cache_write_en <= 1'b0;
            end else case (bg_state)
                BG_REQ0: begin
                    bg_read_addr <= bg_read_addr + {{(FRAME_BITS-5){1'b0}}, 5'd16};
                    bg_state <= BG_REQ1;
                end
                BG_REQ1: begin
                    bg_read_addr <= bg_read_addr + {{(FRAME_BITS-5){1'b0}}, 5'd16};
                    bg_state <= BG_COPY;
                end
                BG_COPY: begin
                    cache_write_en <= 1'b1;
                    cache_write_addr <= bg_total[REORDER_OFFSET_BITS-1:0] - bg_left[REORDER_OFFSET_BITS-1:0];
                    cache_write_data <= rx_word128;
                    cache_write_keep <= 16'hffff >> (5'd16 - bg_n);
                    bg_left <= bg_left - {11'd0, bg_n};
                    bg_read_addr <= bg_read_addr + {{(FRAME_BITS-5){1'b0}}, 5'd16};
                    if (bg_left == {11'd0, bg_n}) begin
                        // bg_early_pop already popped wide_frame_rx on this clock edge!
                        bg_state <= BG_COMMIT;
                    end
                end
                BG_COMMIT: if (bg_commit || bg_dup_retire) begin
                    if (bg_commit) begin
                        reorder_tag_we <= 1'b1;
                        reorder_tag_wslot <= reorder_store_slot;
                        reorder_tag_wdata <= {bg_seq, bg_end, bg_total, bg_fin};
                        reorder_scan_pending <= 1'b1;
                        reorder_head_valid <= 1'b0;
                        reorder_stored <= reorder_stored + 1'b1;
                        reorder_pages_alloc_total <= reorder_pages_alloc_total + {29'd0, bg_req_pages_q};
                        last_alloc_req_pages <= {1'b0, bg_req_pages_q};
                        if (!bg_scan_done) remerge_active <= 1'b1;
                    end else begin
                        bg_scan_done <= 1'b1;
                        remerge_active <= 1'b0;
                    end
                    if (seq_lt(rcv_nxt, sack_cand_left) && seq_lt(sack_cand_left, sack_cand_right)) begin
                        push_sack_island(rcv_nxt, sack_cand_left, sack_cand_right);
                        sack_ack_pending <= sack_enabled && reorder_enable;
                        need_ack <= 1'b1;
                        ack_coalesce <= 1'b0;
                    end else if (ooo_dup_found || seq_lt(rcv_nxt, bg_seq)) begin
                        need_ack <= 1'b1;
                        ack_coalesce <= 1'b0;
                    end
                    bg_state <= BG_IDLE;
                end
                BG_POP_WAIT: bg_state <= BG_IDLE;
                default: begin end
            endcase

            if ((delivery_state == D_SCAN) && (bg_commit || (state == R_COPY_END)))
                reorder_scan_dirty <= 1'b1;
        end
    end
endmodule
