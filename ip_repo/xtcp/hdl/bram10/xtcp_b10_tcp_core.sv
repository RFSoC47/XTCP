// XTCP-10G-BRAM single-session 10GbE TCP/IPv4 + UDP/RBCP offload core.
//   - 0 URAM288, 0 DSP48E2, 81 RAMB36E2 (asymmetric 256 KiB TX / 128 KiB RX, CORE_REVISION=28)
//   - Full-duplex R_COPY_WRITE / R_OOO_DRAIN concurrent TX + 192-clk zero-bubble packet builder (100% 10GbE line rate)
//   - True-quiet tail-only TCP_PSH + RFC 6675 3*MSS & 4us-SRTT adaptive loss_guard + symmetric SACK hole pipelining + RFC 2883 D-SACK
//   - 128-slot distributed-LUTRAM ingress frame queue + 16-slot dual-bank BRAM OOO cache (zero false SACK)
//   - 2-stage pipelined eff_pipe & 16-bit segment lengths + zero-skew RFC 7323 window + OOO-safe snd_wl1
//   - Dual always-on atomic snapshots: 0x0210..0x025F (80B core_delta) + 0x03A0..0x03DF (64B "R2SN")
module xtcp_b10_tcp_core #(
    parameter [47:0] LOCAL_MAC = 48'h025100030001,
    parameter [31:0] LOCAL_IP = 32'hc0a80a0a,
    parameter [15:0] TCP_PORT = 16'd24, RBCP_PORT = 16'd4660,
    parameter integer TICK_CYCLES = 156250,
    parameter [31:0] ISN_BASE = 32'h52440000,
    parameter integer RX_ADDR_BITS = 17,
    parameter integer TX_ADDR_BITS = 18,
    parameter integer RX_FRAME_WORD_BITS = 12,
    parameter integer RX_SLOT_BITS = 7,
    parameter integer ACK_POLICY_DEFAULT = 1,
    parameter integer OOO_DEFAULT = 1,
    parameter integer LOSS_GUARD_DEFAULT = 24,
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

    localparam [7:0] CORE_REVISION = 8'd28;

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
    wire [63:0] rx_word;
    wire [47:0] rx_src_mac;
    wire [31:0] rx_src_ip, rx_seg_seq, rx_seg_ack, rx_hdr46_49;
    wire [15:0] rx_ip_length, rx_src_port;
    wire rx_is_arp_req, rx_is_ipv4_dst, rx_ipv4_hdr_ok, rx_is_tcp_port, rx_is_rbcp_port;
    wire rx_ip_valid, rx_l4_valid;
    wire [31:0] rx_frames, rx_bad_frames, rx_dropped;

    xtcp_b10_frame_rx #(
        .SLOT_BITS(RX_SLOT_BITS),
        .DATA_WORD_BITS(RX_FRAME_WORD_BITS),
        .LOCAL_MAC(LOCAL_MAC),
        .LOCAL_IP(LOCAL_IP),
        .TCP_PORT(TCP_PORT),
        .RBCP_PORT(RBCP_PORT)
    ) packets (
        .clk(clk), .rst(rst),
        .s_data(mac_rx_data), .s_keep(mac_rx_keep),
        .s_valid(mac_rx_valid), .s_last(mac_rx_last), .s_bad(mac_rx_bad),
        .available(rx_available), .frame_length(rx_length), .pop(rx_pop),
        .read_addr(rx_read_addr), .read_data(rx_word),
        .frame_src_mac(rx_src_mac), .frame_src_ip(rx_src_ip),
        .frame_ip_length(rx_ip_length), .frame_src_port(rx_src_port),
        .frame_seg_seq(rx_seg_seq), .frame_seg_ack(rx_seg_ack),
        .frame_hdr46_49(rx_hdr46_49),
        .frame_is_arp_req(rx_is_arp_req), .frame_is_ipv4_dst(rx_is_ipv4_dst),
        .frame_ipv4_hdr_ok(rx_ipv4_hdr_ok), .frame_is_tcp_port(rx_is_tcp_port),
        .frame_is_rbcp_port(rx_is_rbcp_port),
        .frame_ip_valid(rx_ip_valid), .frame_l4_valid(rx_l4_valid),
        .frames(rx_frames), .bad_frames(rx_bad_frames), .dropped(rx_dropped)
    );

    wire [7:0] tx_write_en;
    wire [7:0] tx_write_addr;
    wire [63:0] tx_write_data;
    wire tx_start, tx_busy, tx_done;
    wire [11:0] tx_length;
    wire [1:0] tx_frame_kind, builder_published_kind;
    reg tx_flush;
    xtcp_b10_frame_tx transmitter(
        .clk(clk), .rst(rst), .flush(tx_flush),
        .write_en(tx_write_en), .write_addr(tx_write_addr), .write_data(tx_write_data),
        .start(tx_start), .length(tx_length), .frame_kind(tx_frame_kind),
        .busy(tx_busy), .done(tx_done),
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
    wire [TX_ADDR_BITS-4:0] store_read_word;
    wire [63:0] store_word;
    xtcp_b10_tx_store #(
        .ADDR_BITS(TX_ADDR_BITS),
        .INITIAL_OFFSET(INITIAL_STREAM_OFFSET)
    ) retained (
        .clk(clk), .clear(rst || (tcp_state < ESTABLISHED)),
        .enabled(USER_SESSION_ESTABLISHED), .data(USER_TX_D), .bytes(USER_TX_B),
        .acknowledged(tx_acked), .written(tx_written), .afull(USER_TX_AFULL),
        .read_word(store_read_word), .read_data(store_word),
        .overflow_count(tx_overflows)
    );

    reg [31:0] tick_count, ms_now;
    reg [9:0] us4_div;
    reg [15:0] us4_now;
    always @(posedge clk) begin
        if (rst) begin
            tick_count <= 32'd0;
            ms_now <= 32'd0;
            us4_div <= 10'd0;
            us4_now <= 16'd0;
        end else begin
            if (tick_count == TICK_CYCLES - 1) begin
                tick_count <= 32'd0;
                ms_now <= ms_now + 1'b1;
            end else begin
                tick_count <= tick_count + 1'b1;
            end
            if (us4_div == 10'd624) begin
                us4_div <= 10'd0;
                us4_now <= us4_now + 16'd1;
            end else begin
                us4_div <= us4_div + 10'd1;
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
    reg [31:0] recover_end;
    reg recovery_boundary_passed;

    reg rto_active;
    reg [31:0] rto_cursor;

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
    reg [9:0] ack_delay_count;
    localparam [9:0] ACK_DELAY_CLOCKS = 625;
    reg [1:0] ack_segments;
    reg [15:0] last_advertised_window;
    reg [31:0] last_advertised_right;

    // 0-DSP inline microsecond loss guard (1 unit = 625 clks = 4.000 us @ 156.25 MHz; default 24 = 96 us, adaptive >= 0.75 * SRTT)
    reg [7:0] loss_guard_units;
    reg ooo_enable;
    reg sack_enabled, parsed_sack_ok;
    reg sack_ack_pending;
    reg dsack_pending;
    reg [31:0] dsack_left, dsack_right;
    reg pkt_sack_seen;
    reg [31:0] pkt_min_sack_left, pkt_min_sack_right, pkt_sacked_raw;
    reg [2:0] fast_sack_rem;
    reg fast_sack_hdr_chk;
    reg [7:0] opt_sack_after;
    reg rx_sack_valid, sack_retx_active;
    reg [31:0] rx_sack_left, rx_sack_right, rx_sacked_bytes, sack_retx_cursor;
    reg guard_pending;
    reg [31:0] guard_una;
    reg [15:0] guard_timer;
    reg [9:0] guard_sub;
    wire [15:0] srtt_u4 = srtt_u4_x8[18:3];
    wire [15:0] rttvar_u4 = rttvar_u4_x4[17:2];
    wire [15:0] rtt_guard_u4 = rtt_valid ? (srtt_u4 + rttvar_u4) : 16'd0;
    wire [15:0] eff_guard_u4 = ({8'd0, loss_guard_units} > rtt_guard_u4) ? {8'd0, loss_guard_units} : rtt_guard_u4;
    wire [15:0] rtt_sample_u4_raw = us4_now - rtt_start_u4;
    wire [15:0] rtt_sample_u4 = (rtt_sample_u4_raw == 16'd0) ? 16'd1 : rtt_sample_u4_raw;
    wire [15:0] rtt_err_u4 = (srtt_u4 > rtt_sample_u4) ? (srtt_u4 - rtt_sample_u4) : (rtt_sample_u4 - srtt_u4);

    // 16-slot 0-URAM dual-bank BRAM out-of-order payload cache (32 KiB = 8 RAMB36E2)
    // + distributed-LUTRAM 1-slot/cycle background scanner & RFC 2018 1-block SACK
    localparam integer OOO_SLOTS = 16;
    (* ram_style = "block" *) reg [63:0] ooo_even_mem[0:2047];
    (* ram_style = "block" *) reg [63:0] ooo_odd_mem[0:2047];
    (* ram_style = "distributed" *) reg [74:0] ooo_tag_mem[0:OOO_SLOTS-1];
    initial begin
        for (integer ti = 0; ti < OOO_SLOTS; ti = ti + 1)
            ooo_tag_mem[ti] = 75'd0;
    end
    reg [63:0] ooo_even_q, ooo_odd_q;
    reg ooo_abs_odd_q;
    reg [2:0] ooo_rsub_q;
    reg [OOO_SLOTS-1:0] ooo_valid, stale_clear_mask;
    reg ooo_tag_we;
    reg [3:0] ooo_tag_wslot, scan_idx, tag_slot_q;
    reg [74:0] ooo_tag_wdata;
    reg tag_valid_q;
    reg [31:0] tag_seq_q, tag_end_q;
    reg [10:0] tag_len_q;
    reg [4:0] scan_cnt;
    reg scan_expanded, scan_sack_done, hit_scan_done, ooo_has_free, ooo_dup_found;
    reg cur_hit_valid, next_hit_valid, next_rem_valid;
    reg [3:0] cur_hit_slot, next_hit_slot;
    reg [10:0] cur_hit_skip, cur_hit_rem, next_hit_skip, next_hit_rem;
    reg [31:0] next_rcv_reg, next_rem_seq, next_rem_end;
    reg draining_ooo, ooo_we, ooo_wodd_q;
    reg [3:0] ooo_active_slot, ooo_write_slot;
    reg [10:0] ooo_waddr_q;
    reg [63:0] ooo_wdata_q;
    reg [7:0] ooo_wword;
    reg [15:0] ooo_wleft;
    reg [31:0] ooo_write_seq, ooo_write_end;
    reg [10:0] ooo_write_len, ooo_read_addr;
    reg sack_block_valid;
    reg [31:0] sack_left, sack_right, sack_cand_left, sack_cand_right;

    wire [11:0] ooo_abs_word = {ooo_active_slot, ooo_read_addr[10:3]};
    wire [10:0] ooo_even_raddr = ooo_abs_word[11:1] + {10'd0, ooo_abs_word[0]};
    wire [10:0] ooo_odd_raddr = ooo_abs_word[11:1];
    wire [127:0] ooo_aligned128 = ooo_abs_odd_q ? {ooo_even_q, ooo_odd_q} : {ooo_odd_q, ooo_even_q};
    wire [127:0] ooo_shifted = ooo_aligned128 >> {ooo_rsub_q, 3'b000};
    wire [63:0] ooo_word = ooo_shifted[63:0];

    localparam integer LOCAL_WINDOW_SHIFT = (RX_ADDR_BITS > 16) ? (RX_ADDR_BITS - 16) : 0;
    localparam [31:0] UNSCALED_RX_CAP = (RX_WINDOW_CAP < 65520) ? RX_WINDOW_CAP : 65520;
    wire [3:0] own_window_shift = window_scale_enabled ? LOCAL_WINDOW_SHIFT[3:0] : 4'd0;

    reg [RX_ADDR_BITS-1:0] wadr_local_reg;
    reg [RX_ADDR_BITS-1:0] rx_free;
    reg [31:0] receive_window_q;
    reg [3:0] pending_write_bytes;
    reg wadr_updating;

    wire [RX_ADDR_BITS-1:0] effective_wadr = wadr_local_reg + {{(RX_ADDR_BITS-4){1'b0}}, pending_write_bytes};
    wire [RX_ADDR_BITS-1:0] rx_occupied = wadr_local_reg - USER_RX_RADR;
    wire [RX_ADDR_BITS-1:0] raw_occupied = effective_wadr - USER_RX_RADR;
    wire copy_uncommitted;
    wire [15:0] uncommitted_rx_bytes;
    wire [31:0] raw_occ32 = {{(32-RX_ADDR_BITS){1'b0}}, raw_occupied};
    wire [31:0] next_occ32 = copy_uncommitted ?
        ((raw_occ32 > {16'd0, uncommitted_rx_bytes}) ? (raw_occ32 - {16'd0, uncommitted_rx_bytes}) : 32'd0) :
        raw_occ32;
    wire [RX_ADDR_BITS-1:0] next_occupied = next_occ32[RX_ADDR_BITS-1:0];
    wire [RX_ADDR_BITS-1:0] next_rx_free = (next_occupied >= USER_RX_SIZE) ?
        {RX_ADDR_BITS{1'b0}} : (USER_RX_SIZE - next_occupied);

    wire [31:0] receive_window = receive_window_q;
    wire [15:0] receive_wire_window = receive_window >> own_window_shift;
    wire [31:0] advertised_bytes = {16'd0, receive_wire_window} << own_window_shift;
    wire [RX_ADDR_BITS-1:0] half_rx_size = USER_RX_SIZE >> 1;
    wire [31:0] credit_threshold = ({{(32-RX_ADDR_BITS){1'b0}}, half_rx_size} < {16'd0, peer_mss}) ?
        ((half_rx_size != {RX_ADDR_BITS{1'b0}}) ? {{(32-RX_ADDR_BITS){1'b0}}, half_rx_size} : 32'd1) :
        {16'd0, peer_mss};
    wire [31:0] receive_right = rcv_nxt + advertised_bytes;

    // 2-stage pipelined TX scheduler length budgets (breaks 25-level 12-CARRY8 setup chain while keeping 1-clk non-SACK path)
    wire [31:0] flight = snd_nxt - snd_una;
    wire [31:0] flight_data = (tcp_state == LAST_ACK) ? 32'd0 : flight;
    wire [31:0] send_limit = min32(peer_window, cwnd);
    wire [31:0] unsent_comb = tx_written - (snd_nxt - data_base);
    wire [31:0] sack_hole_rem_comb = (sack_retx_active && rx_sack_valid && seq_lt(sack_retx_cursor, rx_sack_left)) ?
        (rx_sack_left - sack_retx_cursor) : 32'd0;
    wire [31:0] flight_less_sack_comb = (flight > rx_sacked_bytes) ? (flight - rx_sacked_bytes) : 32'd0;

    reg [31:0] flight_less_sack_q, sack_hole_rem_q, peer_win_end_q;
    reg sack_pipe_hold;

    wire [31:0] eff_pipe = rx_sack_valid ?
        ((flight_less_sack_q > sack_hole_rem_q) ? (flight_less_sack_q - sack_hole_rem_q) : 32'd0) : flight;
    wire [31:0] avail_rwin_comb = (peer_window > flight) ? (peer_window - flight) : 32'd0;
    wire [31:0] avail_cwnd_comb = (cwnd > eff_pipe) ? (cwnd - eff_pipe) : 32'd0;
    wire [31:0] avail_win_comb = min32(avail_rwin_comb, avail_cwnd_comb);
    wire [31:0] new_length_w = min32({16'd0, peer_mss}, min32(unsent_comb, avail_win_comb));
    wire [15:0] new_length_comb = new_length_w[15:0];
    wire [31:0] sack_win_avail = seq_lt(sack_retx_cursor, peer_win_end_q) ? (peer_win_end_q - sack_retx_cursor) : 32'd0;
    wire [31:0] sack_cwnd_avail = (avail_cwnd_comb != 32'd0) ? avail_cwnd_comb :
        ((sack_retx_cursor == snd_una) ? {16'd0, peer_mss} : 32'd0);
    wire [31:0] sack_retx_len_w = min32({16'd0, peer_mss},
        min32(sack_hole_rem_q, min32(sack_win_avail, sack_cwnd_avail)));
    wire [15:0] sack_retx_len_comb = sack_retx_len_w[15:0];
    wire [31:0] replay_length_w = min32({16'd0, peer_mss}, flight_data);
    wire [15:0] replay_length_comb = replay_length_w[15:0];
    wire [31:0] rto_pipe = rto_active ? (rto_cursor - snd_una) : 32'd0;
    wire [31:0] rto_avail_comb = (send_limit > rto_pipe) ? (send_limit - rto_pipe) : 32'd0;
    wire [31:0] rto_length_w = min32({16'd0, peer_mss}, min32(snd_nxt - rto_cursor, rto_avail_comb));
    wire [15:0] rto_length_comb = rto_length_w[15:0];
    wire [31:0] rto_first_length_w = min32({16'd0, replay_length_comb}, peer_window);
    wire [15:0] rto_first_length_comb = rto_first_length_w[15:0];

    reg [31:0] unsent_q;
    reg [15:0] new_length_q, replay_length_q, rto_length_q, rto_first_length_q, sack_retx_len_q;
    reg sched_hold;

    // Dual-compatible always-on lifetime counters & atomic snapshots (0x0210 80B + 0x03A0 64B "R2SN")
    reg [31:0] bad_ip, bad_transport, bad_sequence, bad_ack, retransmits, tx_frames, underflows;
    reg [639:0] core_header_snapshot;
    reg [511:0] lite_snapshot;
    reg [31:0] snapshot_id, lite_snap_id, last_accepted_ack;
    reg [15:0] rx_zero_win_acks;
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
            8'd6: diagnostic_byte = 8'd1; // Edition 1 = XTCP-10G-BRAM
            8'd7: diagnostic_byte = CORE_REVISION;
            8'd9: diagnostic_byte = {7'd0, ack_policy};
            8'd11: diagnostic_byte = {7'd0, ooo_enable};
            8'd13: diagnostic_byte = loss_guard_units;
            8'd14: diagnostic_byte = TX_ADDR_BITS[7:0];
            8'd15: diagnostic_byte = RX_ADDR_BITS[7:0];
            default: if ((RBCP_ADDR[7:0] >= 8'd16) && (RBCP_ADDR[7:0] < 8'd96))
                diagnostic_byte = core_header_snapshot[639 - 8 * (RBCP_ADDR[7:0] - 8'd16) -: 8];
        endcase
    end

    // Latched pre-decoded header descriptor for active ingress packet
    reg [11:0] packet_length;
    reg packet_ip_valid, packet_l4_valid;
    reg packet_is_arp_req, packet_is_ipv4_dst, packet_ipv4_hdr_ok;
    reg packet_is_tcp_port, packet_is_rbcp_port;
    reg [47:0] src_mac;
    reg [31:0] src_ip, seg_seq, seg_ack, hdr46_49;
    reg [15:0] ip_length, src_port;

    wire [7:0] seg_flags = hdr46_49[23:16];
    wire [15:0] seg_window = hdr46_49[15:0];
    wire [7:0] tcp_header_length = {2'd0, hdr46_49[31:28], 2'd0};
    wire [15:0] payload_length = ip_length - 16'd20 - {8'd0, tcp_header_length};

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
    // Enforce RFC 7323 scaled wire-window boundary (advertised_bytes / receive_right) so
    // sub-quantum bytes never cause over_advertised>0 or block zero_win_ack_ok when rwin==0 on wire.
    wire seg_first_in_window = !seq_lt(seg_seq, rcv_nxt) && seq_lt(seg_seq, receive_right);
    wire seg_last_in_window = !seq_lt(seg_last, rcv_nxt) && seq_lt(seg_last, receive_right);
    wire segment_acceptable = (seg_span == 32'd0) ?
        ((advertised_bytes == 32'd0) ? (seg_seq == rcv_nxt) : seg_first_in_window) :
        ((advertised_bytes != 32'd0) && (seg_first_in_window || seg_last_in_window));
    wire zero_win_ack_ok = (tcp_state >= ESTABLISHED) && ((seg_flags & 8'h07) == 8'd0) &&
        !seq_lt(seg_ack, snd_una) && !seq_lt(snd_nxt, seg_ack) &&
        (((advertised_bytes == 32'd0) && (payload_length == 16'd0) &&
          !seq_lt(seg_seq, rcv_nxt - 32'd1) && seq_le(seg_seq, rcv_nxt + RX_WINDOW_CAP)) ||
         ((seg_seq == (rcv_nxt - 32'd1)) && (payload_length <= 16'd1)));
    wire [31:0] skip_bytes = rcv_nxt - seg_seq;
    wire [31:0] following_bytes = {16'd0, payload_length} - skip_bytes;
    wire [31:0] accept_bytes = min32(following_bytes, advertised_bytes);

    wire common_tcp_base = packet_is_ipv4_dst && (packet_length >= 12'd54) &&
        packet_ipv4_hdr_ok && (ip_length >= 16'd40) && (ip_length <= 16'd1500) &&
        ({4'd0, packet_length} >= 16'd14 + ip_length) && packet_ip_valid &&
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
    wire [31:0] ack_advanced = seg_ack - snd_una;
    wire [31:0] partial_deflated = (cwnd > ack_advanced) ? (cwnd - ack_advanced) : 32'd0;
    wire [31:0] partial_window = partial_deflated + ((ack_advanced >= {16'd0, peer_mss}) ? {16'd0, peer_mss} : 32'd0);

    // Streaming TCP option parser directly from frame_rx BRAM (rx_word[63:0])
    reg [7:0] option_index, option_end;
    wire [7:0] option_byte0 = rx_word[7:0];
    wire [7:0] option_byte1 = rx_word[15:8];
    wire [7:0] option_byte2 = rx_word[23:16];
    wire [7:0] option_byte3 = rx_word[31:24];
    wire [8:0] option_next = {1'b0, option_index} + {1'b0, option_byte1};

    wire [31:0] in_sack_l = net32(rx_word[31:0]);
    wire [31:0] in_sack_r = net32(rx_word[63:32]);
    wire in_sack_blk_ok = seq_lt(seg_ack, in_sack_l) && seq_lt(in_sack_l, in_sack_r) && seq_le(in_sack_r, snd_nxt);
    wire [31:0] in_sack_blk_len = in_sack_r - in_sack_l;
    wire [31:0] pkt_sacked_max = pkt_sack_seen ? (snd_nxt - pkt_min_sack_left) : 32'd0;
    wire [31:0] pkt_sacked_clamped = min32(pkt_sacked_raw, pkt_sacked_max);
    wire [31:0] eff_wl1_seq = seq_lt(rcv_nxt, seg_seq) ? rcv_nxt : seg_seq;

    reg [15:0] parsed_mss;
    reg parsed_window_scale;
    reg [3:0] parsed_window_shift;
    wire [31:0] segment_window_bytes = {16'd0, seg_window} << peer_window_shift;
    reg [15:0] copy_left, copy_total;
    reg copy_fin;

    localparam KIND_TCP=0, KIND_ARP=1, KIND_UDP=2;
    reg [1:0] tx_kind;
    reg [47:0] out_mac;
    reg [31:0] out_ip, out_seq, out_ack, out_sack_left, out_sack_right;
    reg [15:0] out_port, out_window, out_payload;
    reg [7:0] out_flags, out_tcp_header;
    reg out_sack_perm, out_sack_valid;
    wire [63:0] copy_src_word = draining_ooo ? ooo_word : rx_word;
    wire [3:0] copy_room = 4'd8 - {1'b0, effective_wadr[2:0]};
    wire [3:0] copy_n = (copy_left < {12'd0, copy_room}) ? copy_left[3:0] : copy_room;
    wire [3:0] init_copy_n = (accept_bytes < {28'd0, copy_room}) ? accept_bytes[3:0] : copy_room;
    reg [63:0] copy_word;
    reg [7:0] copy_mask;
    always @* begin
        copy_word = 64'd0;
        copy_mask = 8'd0;
        for (integer k = 0; k < 8; k = k + 1) begin
            if (k < copy_n) begin
                copy_word[63 - (effective_wadr[2:0] + k) * 8 -: 8] = copy_src_word[k*8 +: 8];
                copy_mask[7 - (effective_wadr[2:0] + k)] = 1'b1;
            end
        end
    end

    reg control_request_valid, control_body_valid;
    reg control_response_grant;
    reg [7:0] control_body_data;
    reg [7:0] control_fill_left;
    wire control_request_ready, control_response_valid;
    wire control_internal_commit, control_internal_write;
    wire [47:0] control_response_mac;
    wire [31:0] control_response_ip;
    wire [15:0] control_response_port;
    wire [8:0] control_response_length;
    wire [7:0] udp_builder_data;
    wire [7:0] control_internal_data = (RBCP_ADDR[31:8] == 24'h000002) ? diagnostic_byte :
        ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] >= 8'ha0) && (RBCP_ADDR[7:0] < 8'he0)) ?
            lite_snapshot[511 - 8 * (RBCP_ADDR[7:0] - 8'ha0) -: 8] : 8'd0;
    reg control_last_grant;
    reg builder_valid;
    wire builder_ready, builder_published;
    wire [8:0] builder_udp_addr;

    xtcp_b10_packet_builder #(
        .LOCAL_MAC(LOCAL_MAC),
        .LOCAL_IP(LOCAL_IP),
        .TCP_PORT(TCP_PORT),
        .RBCP_PORT(RBCP_PORT),
        .LOCAL_WINDOW_SHIFT(LOCAL_WINDOW_SHIFT),
        .TX_ADDR_BITS(TX_ADDR_BITS)
    ) builder (
        .clk(clk), .rst(rst), .flush(tx_flush),
        .descriptor_valid(builder_valid), .descriptor_ready(builder_ready),
        .descriptor_kind(tx_kind), .descriptor_mac(out_mac), .descriptor_ip(out_ip),
        .descriptor_seq(out_seq), .descriptor_ack(out_ack), .descriptor_offset(out_seq - data_base),
        .descriptor_port(out_port), .descriptor_window(out_window), .descriptor_payload(out_payload),
        .descriptor_flags(out_flags), .descriptor_tcp_header(out_tcp_header),
        .descriptor_sack_perm(out_sack_perm), .descriptor_sack_valid(out_sack_valid),
        .descriptor_sack_left(out_sack_left), .descriptor_sack_right(out_sack_right),
        .store_read_word(store_read_word), .store_read_data(store_word),
        .udp_read_addr(builder_udp_addr), .udp_read_data(udp_builder_data),
        .write_en(tx_write_en), .write_addr(tx_write_addr), .write_data(tx_write_data),
        .frame_start(tx_start), .frame_length(tx_length), .frame_busy(tx_busy),
        .published(builder_published), .frame_kind(tx_frame_kind), .published_kind(builder_published_kind)
    );

    xtcp_b10_rbcp_engine control_engine (
        .clk(clk), .rst(rst),
        .request_valid(control_request_valid), .request_ready(control_request_ready),
        .request_mac(src_mac), .request_ip(src_ip), .request_port(src_port),
        .request_address(rbcp_req_addr),
        .request_command(rbcp_cmd), .request_id(rbcp_id), .request_length(rbcp_len),
        .body_valid(control_body_valid), .body_data(control_body_data),
        .response_valid(control_response_valid), .response_grant(control_response_grant),
        .response_published(builder_published && (builder_published_kind == KIND_UDP)),
        .response_mac(control_response_mac), .response_ip(control_response_ip),
        .response_port(control_response_port), .response_length(control_response_length),
        .response_read_addr(builder_udp_addr), .response_read_data(udp_builder_data),
        .RBCP_ACT(RBCP_ACT), .RBCP_ADDR(RBCP_ADDR), .RBCP_WE(RBCP_WE), .RBCP_RE(RBCP_RE),
        .RBCP_WD(RBCP_WD), .RBCP_ACK(RBCP_ACK), .RBCP_RD(RBCP_RD),
        .internal_commit(control_internal_commit), .internal_write(control_internal_write),
        .internal_read_data(control_internal_data)
    );

    localparam IDLE=0, R_CHECK=1, R_IP=2, R_TCP=3, R_OPT_REQ=4, R_OPTIONS=5,
               R_DECIDE=6, R_ACK=7, R_DATA=8, R_COPY_REQ=9, R_COPY_WRITE=10,
               R_COPY_END=11, RELEASE=12, RELEASE_WAIT=13, R_UDP=14,
               R_CONTROL_REQ=15, R_CONTROL_COPY=16, T_SETUP=17, T_WAIT=18,
               R_OOO_WREQ=19, R_OOO_WRITE=20, R_OOO_REQ=21, R_OOO_DRAIN=22,
               R_OOO_SACK=23, R_COPY_SCAN=24, R_FAST_SACK=25, R_OPT_SACK=26;
    reg [4:0] state;

    assign copy_uncommitted = (state == R_COPY_REQ) || (state == R_COPY_WRITE) ||
        (state == R_OOO_REQ) || (state == R_OOO_DRAIN) || (state == R_COPY_SCAN) || (state == R_COPY_END);
    assign uncommitted_rx_bytes = copy_total - copy_left;

    // 1-slot/cycle registered distributed-LUTRAM OOO+SACK scanner (overlapped with 183-clk BRAM payload copy/write)
    wire [31:0] seg_end_seq = seg_seq + {16'd0, payload_length};
    wire sack_scan_phase = (state == R_OOO_WREQ) || (state == R_OOO_WRITE) || (state == R_OOO_SACK);
    wire copy_scan_phase = (state == R_COPY_REQ) || (state == R_COPY_WRITE) ||
        (state == R_OOO_REQ) || (state == R_OOO_DRAIN) || (state == R_COPY_SCAN);

    reg ooo_free_valid;
    reg [3:0] ooo_free_slot;
    always @* begin
        ooo_free_valid = 1'b0;
        ooo_free_slot = 4'd0;
        for (integer fs = 0; fs < OOO_SLOTS; fs = fs + 1) begin
            if (!ooo_valid[fs] && !ooo_free_valid) begin
                ooo_free_valid = 1'b1;
                ooo_free_slot = fs[3:0];
            end
        end
    end

    wire s_is_dup  = tag_valid_q && seq_le(tag_seq_q, ooo_write_seq) && seq_le(ooo_write_end, tag_end_q);
    wire s_touch_l = tag_valid_q && seq_lt(tag_seq_q, sack_cand_left) && !seq_lt(tag_end_q, sack_cand_left);
    wire s_touch_r = tag_valid_q && !seq_lt(sack_cand_right, tag_seq_q) && seq_lt(sack_cand_right, tag_end_q);

    wire [31:0] hit_skip_calc = next_rcv_reg - tag_seq_q;
    wire lt_next_sseq = hit_skip_calc[31];
    wire lt_next_send = seq_lt(next_rcv_reg, tag_end_q);

    wire [31:0] ooo_hit_accept = min32({21'd0, cur_hit_rem}, advertised_bytes);
    wire ooo_can_drain = ooo_enable && (tcp_state == ESTABLISHED) && cur_hit_valid && (ooo_hit_accept != 32'd0);
    wire sack_report_active = ooo_enable && sack_block_valid && seq_lt(rcv_nxt, sack_left) && seq_lt(sack_left, sack_right);

    wire next_ws_en = ((state == R_DECIDE) && (tcp_state == LISTEN) && ((seg_flags & 8'h17) == 8'h02)) ?
        parsed_window_scale : window_scale_enabled;
    wire [3:0] next_own_shift = next_ws_en ? LOCAL_WINDOW_SHIFT[3:0] : 4'd0;
    wire [31:0] next_rx_cap = next_ws_en ? RX_WINDOW_CAP : UNSCALED_RX_CAP;
    wire [31:0] next_receive_window = ({{(32-RX_ADDR_BITS){1'b0}}, next_rx_free} < next_rx_cap) ?
        {{(32-RX_ADDR_BITS){1'b0}}, next_rx_free} : next_rx_cap;
    wire [15:0] next_receive_wire_window = next_receive_window >> next_own_shift;
    wire [31:0] next_advertised_bytes = {16'd0, next_receive_wire_window} << next_own_shift;
    wire [31:0] next_receive_right = rcv_nxt + next_advertised_bytes;
    wire [15:0] next_syn_window = (next_receive_window < 32'd65520) ? next_receive_window[15:0] : 16'd65520;

    wire [31:0] peer_mss_x3 = ({16'd0, peer_mss} << 1) + {16'd0, peer_mss};
    wire pkt_sack_loss_hint = pkt_sack_seen &&
        ((pkt_sacked_clamped >= peer_mss_x3) ||
         ((pkt_min_sack_right == snd_nxt) && (unsent_comb == 32'd0)));
    wire rx_sack_loss_hint = rx_sack_valid && seq_lt(snd_una, rx_sack_left) &&
        ((rx_sacked_bytes >= peer_mss_x3) ||
         ((rx_sack_right == snd_nxt) && (unsent_q == 32'd0)));
    wire dsack_active = dsack_pending && sack_enabled && !sack_report_active && seq_le(dsack_right, rcv_nxt);

    // Full-duplex concurrent scheduling: allow data/retx/rto transmission throughout R_COPY_WRITE / R_OOO_WRITE / R_OOO_DRAIN
    wire schedule_safe = !sched_hold && !sack_pipe_hold &&
        ((state == IDLE) || (state == R_COPY_REQ) || (state == R_COPY_WRITE) || (state == R_COPY_SCAN) ||
         (state == R_OOO_WREQ) || (state == R_OOO_WRITE) || (state == R_OOO_SACK) ||
         (state == R_OOO_REQ) || (state == R_OOO_DRAIN) ||
         (state == RELEASE) || ((state == RELEASE_WAIT) && !wadr_updating));
    wire pure_ack_safe = (state == IDLE) || (state == RELEASE) || ((state == RELEASE_WAIT) && !wadr_updating);
    // Full-MSS SWS + Nagle sender avoidance:
    //   - Emit immediately whenever a full MSS is ready (new_length_q >= peer_mss);
    //   - Flush sub-MSS tail after 16 quiet clks (102 ns) if flight==0, or 64 quiet clks (410 ns) if flight!=0,
    //     where USER_TX_AFULL backpressure does NOT count as quietness;
    //   - Kick sub-MSS segment if flight==0 and peer/cwnd send_limit itself is < 1 MSS (prevents tiny-window deadlock).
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
    wire echo_pending = ((USER_TX_B != 4'd0) || (unsent_q != 32'd0)) && (app_quiet < 8'd8);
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
    wire guard_cancel = (tcp_state != ESTABLISHED && tcp_state != CLOSE_WAIT) ||
        rto_active || send_timeout || (snd_una != guard_una) ||
        (peer_window == 32'd0) || guard_ack_advance;
    wire guard_take = guard_pending && !guard_cancel && (guard_timer >= eff_guard_u4) &&
        (in_recovery || rx_sack_loss_hint || !rx_sack_valid) &&
        (snd_nxt != snd_una) && schedule_safe && builder_ready && !builder_valid && !tx_flush;

    // True-quiet tail-only TCP_PSH: zero mid-stream PSH (avoids i40e ATR GRO splitting in Echo & 256K TX streaming),
    // while asserting PSH on the final packet of any quiet burst or message.
    wire data_set_psh = (unsent_q <= {16'd0, new_length_q}) && (USER_TX_B == 4'd0) &&
        !USER_TX_AFULL && !rx_available && (state == IDLE) && !ooo_can_drain;

    always @(posedge clk) begin
        rx_pop <= 1'b0;
        builder_valid <= 1'b0;
        tx_flush <= 1'b0;
        sched_hold <= 1'b0;
        USER_RX_WENB <= 8'd0;
        pending_write_bytes <= 4'd0;
        control_request_valid <= 1'b0;
        control_body_valid <= 1'b0;
        control_response_grant <= 1'b0;

        // Do not mistake internal USER_TX_AFULL backpressure for application quietness
        if ((USER_TX_B != 4'd0) || USER_TX_AFULL) app_quiet <= 8'd0;
        else if (app_quiet != 8'd255) app_quiet <= app_quiet + 1'b1;

        if (mac_underflow) underflows <= underflows + 1'b1;
        if (tx_done) tx_frames <= tx_frames + 1'b1;
        wadr_local_reg <= effective_wadr;
        USER_RX_WADR <= effective_wadr;
        wadr_updating <= (pending_write_bytes != 4'd0);

        if ((tcp_state == ESTABLISHED) && (!ack_policy || !need_ack) &&
            (receive_window >= credit_threshold) &&
            seq_le(last_advertised_right + credit_threshold, receive_right)) begin
            need_ack <= 1'b1;
            ack_coalesce <= 1'b0;
        end
        if (!need_ack) ack_delay_count <= 10'd0;
        else if (ack_delay_count != 10'd1023) ack_delay_count <= ack_delay_count + 1'b1;

        ooo_we <= 1'b0;
        ooo_tag_we <= 1'b0;
        if (ooo_we && !ooo_wodd_q)
            ooo_even_mem[ooo_waddr_q] <= ooo_wdata_q;
        if (ooo_we && ooo_wodd_q)
            ooo_odd_mem[ooo_waddr_q] <= ooo_wdata_q;
        if (ooo_tag_we)
            ooo_tag_mem[ooo_tag_wslot] <= ooo_tag_wdata;
        ooo_even_q <= ooo_even_mem[ooo_even_raddr];
        ooo_odd_q <= ooo_odd_mem[ooo_odd_raddr];
        ooo_abs_odd_q <= ooo_abs_word[0];
        ooo_rsub_q <= ooo_read_addr[2:0];
        {tag_seq_q, tag_end_q, tag_len_q} <= ooo_tag_mem[scan_idx];
        tag_valid_q <= ooo_valid[scan_idx];
        tag_slot_q <= scan_idx;

        if (sack_scan_phase && !scan_sack_done) begin
            if (scan_cnt == 5'd0) begin
                scan_idx <= 4'd1;
                scan_cnt <= 5'd1;
            end else begin
                if (s_is_dup) ooo_dup_found <= 1'b1;
                if (s_touch_l) sack_cand_left <= tag_seq_q;
                if (s_touch_r) sack_cand_right <= tag_end_q;
                if (scan_cnt < 5'd16) begin
                    scan_idx <= scan_idx + 4'd1;
                    scan_cnt <= scan_cnt + 5'd1;
                    if (s_touch_l || s_touch_r)
                        scan_expanded <= 1'b1;
                end else if (scan_expanded || s_touch_l || s_touch_r) begin
                    scan_idx <= 4'd0;
                    scan_cnt <= 5'd0;
                    scan_expanded <= 1'b0;
                end else begin
                    scan_sack_done <= 1'b1;
                end
            end
        end

        if (copy_scan_phase && !hit_scan_done) begin
            if (scan_cnt == 5'd0) begin
                scan_idx <= 4'd1;
                scan_cnt <= 5'd1;
            end else begin
                if (tag_valid_q) begin
                    if (!lt_next_send) begin
                        stale_clear_mask[tag_slot_q] <= 1'b1;
                    end else if (!lt_next_sseq) begin
                        if (!next_hit_valid) begin
                            next_hit_valid <= 1'b1;
                            next_hit_slot <= tag_slot_q;
                            next_hit_skip <= hit_skip_calc[10:0];
                            next_hit_rem <= tag_len_q - hit_skip_calc[10:0];
                        end
                    end else if (!next_rem_valid) begin
                        next_rem_valid <= 1'b1;
                        next_rem_seq <= tag_seq_q;
                        next_rem_end <= tag_end_q;
                    end
                end
                if (scan_cnt < 5'd16) begin
                    scan_idx <= scan_idx + 4'd1;
                    scan_cnt <= scan_cnt + 5'd1;
                end else begin
                    hit_scan_done <= 1'b1;
                end
            end
        end

        if (tcp_state == LISTEN) begin
            rto_active <= 1'b0;
            rto_cursor <= 32'd0;
            guard_pending <= 1'b0;
            send_timeout_q <= 1'b0;
            probe_due_q <= 1'b0;
            ooo_valid <= {OOO_SLOTS{1'b0}};
            cur_hit_valid <= 1'b0;
            draining_ooo <= 1'b0;
            sack_block_valid <= 1'b0;
            sack_ack_pending <= 1'b0;
            dsack_pending <= 1'b0;
            rx_sack_valid <= 1'b0;
            rx_sacked_bytes <= 32'd0;
            sack_retx_active <= 1'b0;
            sack_pipe_hold <= 1'b0;
        end

        if (rst) begin
            rto_active <= 1'b0;
            rto_cursor <= 32'd0;
            loss_guard_units <= LOSS_GUARD_DEFAULT[7:0];
            ooo_enable <= (OOO_DEFAULT != 0);
            sack_enabled <= 1'b0;
            parsed_sack_ok <= 1'b0;
            sack_ack_pending <= 1'b0;
            dsack_pending <= 1'b0;
            dsack_left <= 32'd0;
            dsack_right <= 32'd0;
            pkt_sack_seen <= 1'b0;
            pkt_min_sack_left <= 32'd0;
            pkt_min_sack_right <= 32'd0;
            pkt_sacked_raw <= 32'd0;
            fast_sack_rem <= 3'd0;
            fast_sack_hdr_chk <= 1'b0;
            opt_sack_after <= 8'd0;
            rx_sack_valid <= 1'b0;
            sack_retx_active <= 1'b0;
            rx_sack_left <= 32'd0;
            rx_sack_right <= 32'd0;
            rx_sacked_bytes <= 32'd0;
            sack_retx_cursor <= 32'd0;
            send_timeout_q <= 1'b0;
            probe_due_q <= 1'b0;
            ooo_valid <= {OOO_SLOTS{1'b0}};
            stale_clear_mask <= {OOO_SLOTS{1'b0}};
            ooo_tag_we <= 1'b0;
            ooo_tag_wslot <= 4'd0;
            ooo_tag_wdata <= 75'd0;
            scan_idx <= 4'd0;
            tag_slot_q <= 4'd0;
            tag_valid_q <= 1'b0;
            tag_seq_q <= 32'd0;
            tag_end_q <= 32'd0;
            tag_len_q <= 11'd0;
            scan_cnt <= 5'd0;
            scan_expanded <= 1'b0;
            scan_sack_done <= 1'b1;
            hit_scan_done <= 1'b1;
            ooo_has_free <= 1'b0;
            ooo_dup_found <= 1'b0;
            cur_hit_valid <= 1'b0;
            next_hit_valid <= 1'b0;
            next_rem_valid <= 1'b0;
            cur_hit_slot <= 4'd0;
            next_hit_slot <= 4'd0;
            cur_hit_skip <= 11'd0;
            cur_hit_rem <= 11'd0;
            next_hit_skip <= 11'd0;
            next_hit_rem <= 11'd0;
            next_rcv_reg <= 32'd0;
            next_rem_seq <= 32'd0;
            next_rem_end <= 32'd0;
            draining_ooo <= 1'b0;
            ooo_we <= 1'b0;
            ooo_wodd_q <= 1'b0;
            ooo_waddr_q <= 11'd0;
            ooo_wdata_q <= 64'd0;
            ooo_active_slot <= 4'd0;
            ooo_write_slot <= 4'd0;
            ooo_wword <= 8'd0;
            ooo_wleft <= 16'd0;
            ooo_write_seq <= 32'd0;
            ooo_write_end <= 32'd0;
            ooo_write_len <= 11'd0;
            ooo_read_addr <= 11'd0;
            sack_block_valid <= 1'b0;
            sack_left <= 32'd0;
            sack_right <= 32'd0;
            sack_cand_left <= 32'd0;
            sack_cand_right <= 32'd0;
            out_sack_perm <= 1'b0;
            out_sack_valid <= 1'b0;
            out_sack_left <= 32'd0;
            out_sack_right <= 32'd0;
            guard_pending <= 1'b0;
            guard_una <= 32'd0;
            guard_timer <= 16'd0;
            guard_sub <= 10'd0;
            ack_policy <= (ACK_POLICY_DEFAULT != 0);
            ack_delay_count <= 10'd0;
            state <= IDLE;
            tcp_state <= LISTEN;
            wadr_local_reg <= {RX_ADDR_BITS{1'b0}};
            USER_RX_WADR <= {RX_ADDR_BITS{1'b0}};
            USER_RX_WDAT <= 64'd0;
            rx_free <= {RX_ADDR_BITS{1'b0}};
            receive_window_q <= 32'd0;
            unsent_q <= 32'd0;
            flight_less_sack_q <= 32'd0;
            sack_hole_rem_q <= 32'd0;
            peer_win_end_q <= 32'd0;
            sack_pipe_hold <= 1'b0;
            new_length_q <= 16'd0;
            replay_length_q <= 16'd0;
            rto_length_q <= 16'd0;
            rto_first_length_q <= 16'd0;
            sack_retx_len_q <= 16'd0;
            sched_hold <= 1'b0;
            wadr_updating <= 1'b0;
            rx_read_addr <= 11'd0;
            builder_valid <= 1'b0;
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
            lite_snapshot <= 512'd0;
            snapshot_id <= 32'd0;
            lite_snap_id <= 32'd0;
            last_accepted_ack <= 32'd0;
            rx_zero_win_acks <= 16'd0;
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
            control_response_grant <= 1'b0;
            control_body_data <= 8'd0;
            control_fill_left <= 8'd0;
            control_last_grant <= 1'b0;
        end else begin
            rx_free <= next_rx_free;
            receive_window_q <= next_receive_window;

            unsent_q <= unsent_comb;
            flight_less_sack_q <= flight_less_sack_comb;
            sack_hole_rem_q <= sack_hole_rem_comb;
            peer_win_end_q <= snd_una + peer_window;
            sack_pipe_hold <= sched_hold && (rx_sack_valid || sack_retx_active);
            new_length_q <= new_length_comb;
            replay_length_q <= replay_length_comb;
            rto_length_q <= rto_length_comb;
            rto_first_length_q <= rto_first_length_comb;
            sack_retx_len_q <= sack_retx_len_comb;
            send_timeout_q <= send_timeout_raw;
            probe_due_q <= probe_due_raw;
            if (!sack_report_active || !sack_enabled)
                sack_ack_pending <= 1'b0;
            if (!sack_enabled || !seq_le(dsack_right, rcv_nxt))
                dsack_pending <= 1'b0;

            if (guard_pending) begin
                if (guard_cancel) begin
                    guard_pending <= 1'b0;
                end else if (guard_timer < eff_guard_u4) begin
                    if (guard_sub == 10'd624) begin
                        guard_sub <= 10'd0;
                        guard_timer <= guard_timer + 16'd1;
                    end else begin
                        guard_sub <= guard_sub + 10'd1;
                    end
                end
            end

            if (!need_ack) ack_wait <= 4'd0;
            else if (ack_wait != 4'd15) ack_wait <= ack_wait + 1'b1;

            if (schedule_safe && builder_ready && !builder_valid && !tx_flush) begin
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
                    rto_active <= ((tcp_state == ESTABLISHED) || (tcp_state == CLOSE_WAIT));
                    rto_cursor <= snd_una;
                    if (retries == 4'd9) begin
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
                        cwnd <= min32(TX_FLIGHT_CAP, recovery_threshold + ({16'd0, peer_mss} * 3));
                        ca_credit <= 32'd0;
                    end
                end else if (control_response_valid && (!control_last_grant ||
                    !(need_syn || retx_ready || sack_retx_ready || probe_due || rto_ready || sack_imm_ack_ready || data_ready || ack_ready || close_ready))) begin
                    sched_hold <= 1'b1;
                    builder_valid <= 1'b1;
                    tx_kind <= KIND_UDP;
                    out_mac <= control_response_mac;
                    out_ip <= control_response_ip;
                    out_port <= control_response_port;
                    out_payload <= {7'd0, control_response_length};
                    control_response_grant <= 1'b1;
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
                    out_window <= next_receive_wire_window;
                    out_tcp_header <= 8'd20;
                    out_sack_perm <= 1'b0;
                    out_sack_valid <= 1'b0;
                    out_sack_left <= sack_left;
                    out_sack_right <= sack_right;
                    out_payload <= 16'd0;
                    out_seq <= snd_nxt;
                    out_flags <= 8'h10;
                    last_advertised_window <= next_receive_wire_window;
                    last_advertised_right <= next_receive_right;
                    if (!sack_ack_pending && !dsack_pending) begin
                        ack_delay_count <= 10'd0;
                        need_ack <= 1'b0;
                        ack_coalesce <= 1'b0;
                        ack_segments <= 2'd0;
                        ack_wait <= 4'd0;
                    end
                    if (need_syn) begin
                        need_syn <= 1'b0;
                        out_seq <= data_base + INITIAL_STREAM_OFFSET - 32'd1;
                        out_flags <= 8'h12;
                        out_sack_perm <= sack_enabled;
                        out_tcp_header <= (window_scale_enabled && sack_enabled) ? 8'd32 :
                                          ((window_scale_enabled || sack_enabled) ? 8'd28 : 8'd24);
                        out_window <= next_syn_window;
                        last_advertised_window <= next_syn_window;
                        last_advertised_right <= rcv_nxt + {16'd0, next_syn_window};
                    end else if (retx_ready) begin
                        need_retx <= 1'b0;
                        out_seq <= snd_una;
                        out_payload <= replay_length_q;
                        out_flags <= 8'h18;
                        if (rto_active) begin
                            out_payload <= rto_first_length_q;
                            if (seq_lt(rto_cursor, snd_una + {16'd0, rto_first_length_q}))
                                rto_cursor <= snd_una + {16'd0, rto_first_length_q};
                        end
                        if ((tcp_state == LAST_ACK) && (snd_una == fin_seq)) begin
                            out_payload <= 16'd0;
                            out_flags <= 8'h11;
                        end
                        retransmits <= retransmits + 1'b1;
                        rtt_active <= 1'b0;
                    end else if (sack_retx_ready) begin
                        out_seq <= sack_retx_cursor;
                        out_payload <= sack_retx_len_q;
                        out_flags <= 8'h18;
                        sack_retx_cursor <= sack_retx_cursor + {16'd0, sack_retx_len_q};
                        if (!seq_lt(sack_retx_cursor + {16'd0, sack_retx_len_q}, rx_sack_left))
                            sack_retx_active <= 1'b0;
                        retransmits <= retransmits + 1'b1;
                        rtt_active <= 1'b0;
                    end else if (probe_due) begin
                        probe_due_q <= 1'b0;
                        out_seq <= snd_una;
                        out_payload <= 16'd1;
                        out_flags <= 8'h18;
                        if (snd_una == snd_nxt) snd_nxt <= snd_nxt + 1'b1;
                        persist_stamp <= ms_now;
                        persist_ms <= (persist_ms >= 16'd30000) ? 16'd60000 : (persist_ms << 1);
                        rtt_active <= 1'b0;
                    end else if (rto_ready) begin
                        out_seq <= rto_cursor;
                        out_payload <= rto_length_q;
                        out_flags <= 8'h18;
                        if (rx_sack_valid && !seq_lt(rto_cursor + {16'd0, rto_length_q}, rx_sack_left) &&
                            seq_lt(rto_cursor + {16'd0, rto_length_q}, rx_sack_right))
                            rto_cursor <= rx_sack_right;
                        else
                            rto_cursor <= rto_cursor + {16'd0, rto_length_q};
                        retransmits <= retransmits + 1'b1;
                        rtt_active <= 1'b0;
                    end else if (sack_imm_ack_ready) begin
                        out_tcp_header <= 8'd32;
                        out_sack_valid <= 1'b1;
                        if (sack_report_active) begin
                            out_sack_left <= sack_left;
                            out_sack_right <= sack_right;
                        end else begin
                            out_sack_left <= dsack_left;
                            out_sack_right <= dsack_right;
                        end
                        sack_ack_pending <= 1'b0;
                        dsack_pending <= 1'b0;
                        ack_delay_count <= 10'd0;
                        need_ack <= 1'b0;
                        ack_coalesce <= 1'b0;
                        ack_segments <= 2'd0;
                        ack_wait <= 4'd0;
                    end else if (data_ready) begin
                        out_payload <= new_length_q;
                        out_flags <= data_set_psh ? 8'h18 : 8'h10;
                        snd_nxt <= snd_nxt + {16'd0, new_length_q};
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
                        ack_delay_count <= 10'd0;
                        need_ack <= 1'b0;
                        ack_coalesce <= 1'b0;
                        ack_segments <= 2'd0;
                        ack_wait <= 4'd0;
                        if (sack_enabled && (sack_report_active || dsack_active)) begin
                            out_tcp_header <= 8'd32;
                            out_sack_valid <= 1'b1;
                            if (sack_report_active) begin
                                out_sack_left <= sack_left;
                                out_sack_right <= sack_right;
                            end else begin
                                out_sack_left <= dsack_left;
                                out_sack_right <= dsack_right;
                            end
                            sack_ack_pending <= 1'b0;
                            dsack_pending <= 1'b0;
                        end
                    end
                end
            end

            if (control_internal_commit && (RBCP_ADDR[31:8] == 24'h000002)) begin
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h09))
                    ack_policy <= RBCP_WD[0];
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0b))
                    ooo_enable <= RBCP_WD[0];
                if (control_internal_write && (tcp_state == LISTEN) && (RBCP_ADDR[7:0] == 8'h0d) && (RBCP_WD <= 8'd128))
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
                        {2'd0, sack_enabled, ooo_enable, window_scale_enabled, in_recovery, rto_active, USER_TX_AFULL, 3'd0, state, 5'd0, tcp_state, 4'd0, own_window_shift},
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
            end

            case (state)
                IDLE: if (ooo_can_drain) begin
                    draining_ooo <= 1'b1;
                    ooo_active_slot <= cur_hit_slot;
                    cur_hit_valid <= 1'b0;
                    if (ooo_hit_accept == {21'd0, cur_hit_rem})
                        ooo_valid[cur_hit_slot] <= 1'b0;
                    ooo_read_addr <= cur_hit_skip;
                    copy_left <= ooo_hit_accept[15:0];
                    copy_total <= ooo_hit_accept[15:0];
                    copy_fin <= 1'b0;
                    next_rcv_reg <= rcv_nxt + ooo_hit_accept;
                    stale_clear_mask <= (ooo_hit_accept == {21'd0, cur_hit_rem}) ? (16'd1 << cur_hit_slot) : 16'd0;
                    next_hit_valid <= 1'b0;
                    next_rem_valid <= 1'b0;
                    scan_idx <= 4'd0;
                    scan_cnt <= 5'd0;
                    hit_scan_done <= (ooo_valid == ((ooo_hit_accept == {21'd0, cur_hit_rem}) ? (16'd1 << cur_hit_slot) : 16'd0));
                    state <= R_OOO_REQ;
                end else if (rx_available) begin
                    draining_ooo <= 1'b0;
                    pkt_sack_seen <= 1'b0;
                    pkt_min_sack_left <= 32'd0;
                    pkt_min_sack_right <= 32'd0;
                    pkt_sacked_raw <= 32'd0;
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
                    rx_read_addr <= 11'd54; // Pre-fetch TCP payload/options offset 54 for 0-wait common_tcp / R_FAST_SACK
                    if (!ack_policy) ack_coalesce <= 1'b0;
                    state <= R_CHECK;
                end
                R_CHECK: begin
                    state <= RELEASE;
                    if (common_tcp) begin
                        ack_only_mode <= 1'b0;
                        state <= R_ACK;
                    end else if (common_tcp_sack) begin
                        ack_only_mode <= 1'b0;
                        rx_read_addr <= 11'd58;
                        fast_sack_rem <= (tcp_header_length - 8'd24) >> 3;
                        fast_sack_hdr_chk <= 1'b1;
                        state <= R_FAST_SACK;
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
                R_FAST_SACK: begin
                    if (fast_sack_hdr_chk) begin
                        if (({rx_word[7:0], rx_word[15:8], rx_word[23:16]} == 24'h01_01_05) &&
                            ((rx_word[31:24] + 8'd22) == tcp_header_length)) begin
                            fast_sack_hdr_chk <= 1'b0;
                            rx_read_addr <= 11'd66;
                        end else begin
                            state <= R_TCP;
                        end
                    end else begin
                        if (in_sack_blk_ok) begin
                            pkt_sack_seen <= 1'b1;
                            pkt_sacked_raw <= pkt_sacked_raw + in_sack_blk_len;
                            if (!pkt_sack_seen || seq_lt(in_sack_l, pkt_min_sack_left) ||
                                ((in_sack_l == pkt_min_sack_left) && seq_lt(pkt_min_sack_right, in_sack_r))) begin
                                pkt_min_sack_left <= in_sack_l;
                                pkt_min_sack_right <= in_sack_r;
                            end
                        end
                        if (fast_sack_rem <= 3'd1) begin
                            state <= R_ACK;
                        end else begin
                            fast_sack_rem <= fast_sack_rem - 3'd1;
                            rx_read_addr <= rx_read_addr + 11'd8;
                        end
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
                        parsed_sack_ok <= 1'b0;
                        pkt_sack_seen <= 1'b0;
                        pkt_min_sack_left <= 32'd0;
                        pkt_min_sack_right <= 32'd0;
                        pkt_sacked_raw <= 32'd0;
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
                            opt_sack_after <= option_next[7:0];
                            rx_read_addr <= {3'd0, option_index + 8'd2};
                            fast_sack_hdr_chk <= 1'b1;
                            state <= R_OPT_SACK;
                        end else begin
                            if ((option_byte0 == 8'd2) && (option_byte1 == 8'd4))
                                parsed_mss <= ({option_byte2, option_byte3} < 16'd1460) ? {option_byte2, option_byte3} : 16'd1460;
                            if ((option_byte0 == 8'd3) && seg_flags[1]) begin
                                parsed_window_scale <= 1'b1;
                                parsed_window_shift <= (option_byte2 > 8'd14) ? 4'd14 : option_byte2[3:0];
                            end
                            if ((option_byte0 == 8'd4) && seg_flags[1])
                                parsed_sack_ok <= 1'b1;
                            if (option_next[7:0] >= option_end) begin
                                rx_read_addr <= 11'd34 + {3'd0, tcp_header_length};
                                state <= R_DECIDE;
                            end else begin
                                option_index <= option_next[7:0];
                                rx_read_addr <= {3'd0, option_next[7:0]};
                                state <= R_OPT_REQ;
                            end
                        end
                    end
                end
                R_OPT_SACK: begin
                    if (fast_sack_hdr_chk) begin
                        fast_sack_hdr_chk <= 1'b0;
                        if (fast_sack_rem > 3'd1)
                            rx_read_addr <= rx_read_addr + 11'd8;
                    end else begin
                        if (in_sack_blk_ok) begin
                            pkt_sack_seen <= 1'b1;
                            pkt_sacked_raw <= pkt_sacked_raw + in_sack_blk_len;
                            if (!pkt_sack_seen || seq_lt(in_sack_l, pkt_min_sack_left) ||
                                ((in_sack_l == pkt_min_sack_left) && seq_lt(pkt_min_sack_right, in_sack_r))) begin
                                pkt_min_sack_left <= in_sack_l;
                                pkt_min_sack_right <= in_sack_r;
                            end
                        end
                        if (fast_sack_rem <= 3'd1) begin
                            if (opt_sack_after >= option_end) begin
                                rx_read_addr <= 11'd34 + {3'd0, tcp_header_length};
                                state <= R_DECIDE;
                            end else begin
                                option_index <= opt_sack_after;
                                rx_read_addr <= {3'd0, opt_sack_after};
                                state <= R_OPT_REQ;
                            end
                        end else begin
                            fast_sack_rem <= fast_sack_rem - 3'd1;
                            if (fast_sack_rem > 3'd2)
                                rx_read_addr <= rx_read_addr + 11'd8;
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
                            sack_enabled <= parsed_sack_ok && ooo_enable;
                            ooo_valid <= {OOO_SLOTS{1'b0}};
                            cur_hit_valid <= 1'b0;
                            draining_ooo <= 1'b0;
                            sack_block_valid <= 1'b0;
                            sack_ack_pending <= 1'b0;
                            dsack_pending <= 1'b0;
                            rx_sack_valid <= 1'b0;
                            rx_sacked_bytes <= 32'd0;
                            sack_retx_active <= 1'b0;
                            sack_retx_cursor <= next_isn + 1'b1;
                            peer_mss <= parsed_mss;
                            // RFC 6928 IW10 initial congestion window (10 * MSS = 8*MSS + 2*MSS, 0 DSP)
                            cwnd <= min32(TX_FLIGHT_CAP, ({16'd0, parsed_mss} << 3) + ({16'd0, parsed_mss} << 1));
                            ssthresh <= TX_FLIGHT_CAP;
                            ca_credit <= 32'd0;
                            in_recovery <= 1'b0;
                            partial_seen <= 1'b0;
                            recover_end <= next_isn + 1'b1;
                            recovery_boundary_passed <= 1'b0;
                            rto_active <= 1'b0;
                            rto_cursor <= next_isn + 1'b1;
                            guard_pending <= 1'b0;
                            guard_sub <= 10'd0;
                            send_timeout_q <= 1'b0;
                            probe_due_q <= 1'b0;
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
                            end else if (!seq_lt(seg_seq, rcv_nxt) && seq_lt(seg_seq, rcv_nxt + receive_window)) begin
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
                                    (payload_length != 16'd0) && (payload_length <= 16'd1460) &&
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
                    if (ack_only_mode) begin
                        rx_pop <= 1'b1;
                        state <= RELEASE_WAIT;
                    end else begin
                        state <= R_DATA;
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
                            if ((peer_window == 32'd0) && (snd_una != snd_nxt) && (seg_ack == snd_una)) begin
                                send_timeout_q <= 1'b0;
                                need_retx <= 1'b1;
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
                        recovery_boundary_passed <= 1'b1;
                        retries <= 4'd0;
                        dup_acks <= 3'd0;
                    end else if (seq_lt(snd_una, seg_ack)) begin
                        send_timeout_q <= 1'b0;
                        snd_una <= seg_ack;
                        if (!seq_lt(seg_ack, recover_end))
                            recovery_boundary_passed <= 1'b1;
                        tx_acked <= ((tcp_state == LAST_ACK) && (seg_ack == snd_nxt)) ? tx_written : (seg_ack - data_base);
                        retry_stamp <= ms_now;
                        retries <= 4'd0;
                        dup_acks <= 3'd0;
                        need_retx <= 1'b0;
                        guard_pending <= 1'b0;
                        if (pkt_sack_seen) begin
                            rx_sack_valid <= 1'b1;
                            rx_sack_left <= pkt_min_sack_left;
                            rx_sack_right <= pkt_min_sack_right;
                            rx_sacked_bytes <= pkt_sacked_clamped;
                        end else begin
                            rx_sack_valid <= 1'b0;
                            rx_sacked_bytes <= 32'd0;
                            sack_retx_active <= 1'b0;
                        end
                        if (rto_active) begin
                            if (seq_lt(rto_cursor, seg_ack)) rto_cursor <= seg_ack;
                            if (seg_ack == snd_nxt) rto_active <= 1'b0;
                        end
                        rto_ms <= min32(32'd60000, (((srtt8 >> 3) + rttvar4) > 32'd200) ? ((srtt8 >> 3) + rttvar4) : 32'd200);
                        if (in_recovery) begin
                            ca_credit <= 32'd0;
                            if (seq_lt(seg_ack, recover_end)) begin
                                rtt_active <= 1'b0;
                                partial_seen <= 1'b1;
                                if (pkt_sack_seen) begin
                                    cwnd <= ssthresh;
                                    if (seq_lt(sack_retx_cursor, seg_ack)) begin
                                        sack_retx_cursor <= seg_ack;
                                        sack_retx_active <= 1'b1;
                                    end else if (!sack_retx_active && seq_lt(seg_ack, pkt_min_sack_left)) begin
                                        guard_pending <= 1'b1;
                                        guard_una <= seg_ack;
                                        guard_timer <= 16'd0;
                                        guard_sub <= 10'd0;
                                    end
                                end else begin
                                    need_retx <= 1'b1;
                                    cwnd <= min32(TX_FLIGHT_CAP, (partial_window < {16'd0, peer_mss}) ? {16'd0, peer_mss} : partial_window);
                                end
                            end else begin
                                in_recovery <= 1'b0;
                                partial_seen <= 1'b0;
                                sack_retx_active <= 1'b0;
                                cwnd <= ssthresh;
                                if (pkt_sack_loss_hint && !rto_active) begin
                                    if (loss_guard_units == 8'd0) begin
                                        sack_retx_active <= 1'b1;
                                        sack_retx_cursor <= seg_ack;
                                        recover_end <= snd_nxt;
                                        in_recovery <= 1'b1;
                                        recovery_boundary_passed <= 1'b0;
                                    end else begin
                                        guard_pending <= 1'b1;
                                        guard_una <= seg_ack;
                                        guard_timer <= 16'd0;
                                        guard_sub <= 10'd0;
                                    end
                                end
                            end
                        end else begin
                            if (cwnd < ssthresh) begin
                                cwnd <= min32(TX_FLIGHT_CAP, cwnd + min32(seg_ack - snd_una, {16'd0, peer_mss}));
                            end else if (ca_credit + (seg_ack - snd_una) >= cwnd) begin
                                cwnd <= min32(TX_FLIGHT_CAP, cwnd + {16'd0, peer_mss});
                                ca_credit <= 32'd0;
                            end else begin
                                ca_credit <= ca_credit + (seg_ack - snd_una);
                            end
                            if (pkt_sack_loss_hint && !rto_active && recovery_boundary_passed) begin
                                if (loss_guard_units == 8'd0) begin
                                    sack_retx_active <= 1'b1;
                                    sack_retx_cursor <= seg_ack;
                                    rtt_active <= 1'b0;
                                    recover_end <= snd_nxt;
                                    in_recovery <= 1'b1;
                                    partial_seen <= 1'b0;
                                    recovery_boundary_passed <= 1'b0;
                                    ssthresh <= recovery_threshold;
                                    cwnd <= recovery_threshold;
                                    ca_credit <= 32'd0;
                                end else begin
                                    guard_pending <= 1'b1;
                                    guard_una <= seg_ack;
                                    guard_timer <= 16'd0;
                                    guard_sub <= 10'd0;
                                end
                            end
                        end
                        if ((tcp_state == LAST_ACK) && (seg_ack == snd_nxt)) begin
                            tcp_state <= LISTEN;
                            rx_pop <= 1'b1;
                            state <= RELEASE_WAIT;
                            need_ack <= 1'b0;
                        end
                    end else if (!ack_only_mode && (seg_ack == snd_una) && (snd_nxt != snd_una) && !seg_flags[0]) begin
                        if (pkt_sack_seen) begin
                            rx_sack_valid <= 1'b1;
                            rx_sack_left <= pkt_min_sack_left;
                            rx_sack_right <= pkt_min_sack_right;
                            rx_sacked_bytes <= pkt_sacked_clamped;
                        end
                        if (pkt_sack_seen || ((payload_length == 16'd0) && (seg_window == peer_window_raw) && (seg_window != 16'd0))) begin
                            if (dup_acks < 3'd3) dup_acks <= dup_acks + 1'b1;
                            if (in_recovery) begin
                                if (!rx_sack_valid && !pkt_sack_seen && (payload_length == 16'd0) &&
                                    (seg_window == peer_window_raw) && (seg_window != 16'd0))
                                    cwnd <= min32(TX_FLIGHT_CAP, cwnd + {16'd0, peer_mss});
                            end else if (!rto_active && recovery_boundary_passed) begin
                                if (loss_guard_units == 8'd0) begin
                                    if (((dup_acks == 3'd2) && !pkt_sack_seen && !rx_sack_valid) || pkt_sack_loss_hint) begin
                                        send_timeout_q <= 1'b0;
                                        retry_stamp <= ms_now;
                                        rtt_active <= 1'b0;
                                        recover_end <= snd_nxt;
                                        in_recovery <= 1'b1;
                                        partial_seen <= 1'b0;
                                        recovery_boundary_passed <= 1'b0;
                                        ssthresh <= recovery_threshold;
                                        ca_credit <= 32'd0;
                                        if (pkt_sack_seen || rx_sack_valid) begin
                                            sack_retx_active <= 1'b1;
                                            sack_retx_cursor <= snd_una;
                                            cwnd <= recovery_threshold;
                                        end else begin
                                            need_retx <= 1'b1;
                                            cwnd <= min32(TX_FLIGHT_CAP, recovery_threshold + peer_mss_x3);
                                        end
                                    end
                                end else if (!guard_pending && (pkt_sack_loss_hint || ((dup_acks == 3'd2) && !pkt_sack_seen && !rx_sack_valid))) begin
                                    guard_pending <= 1'b1;
                                    guard_una <= snd_una;
                                    guard_timer <= 16'd0;
                                    guard_sub <= 10'd0;
                                end
                            end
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
                R_DATA: begin
                    rx_pop <= 1'b1;
                    state <= RELEASE_WAIT;
                    if (tcp_state == ESTABLISHED) begin
                        if (seq_lt(rcv_nxt, seg_seq)) begin
                            if ((payload_length != 16'd0) || seg_flags[0]) begin
                                bad_sequence <= bad_sequence + 1'b1;
                                if (ooo_enable && !seg_flags[0] && (payload_length != 16'd0) &&
                                    (payload_length <= 16'd1460) && seq_le(seg_end_seq, receive_right)) begin
                                    ooo_has_free <= ooo_free_valid;
                                    ooo_write_slot <= ooo_free_slot;
                                    ooo_write_seq <= seg_seq;
                                    ooo_write_end <= seg_end_seq;
                                    ooo_write_len <= payload_length[10:0];
                                    sack_cand_left <= seg_seq;
                                    sack_cand_right <= seg_end_seq;
                                    ooo_dup_found <= 1'b0;
                                    scan_idx <= 4'd0;
                                    scan_cnt <= 5'd0;
                                    scan_expanded <= 1'b0;
                                    scan_sack_done <= (ooo_valid == {OOO_SLOTS{1'b0}});
                                    if (ooo_free_valid) begin
                                        rx_pop <= 1'b0;
                                        ooo_wword <= 8'd0;
                                        ooo_wleft <= payload_length;
                                        if (rx_read_addr == (11'd34 + {3'd0, tcp_header_length})) begin
                                            rx_read_addr <= rx_read_addr + 11'd8;
                                            state <= R_OOO_WRITE;
                                        end else begin
                                            rx_read_addr <= 11'd34 + {3'd0, tcp_header_length};
                                            state <= R_OOO_WREQ;
                                        end
                                    end else begin
                                        // Full 16-slot cache: drop 17th+ OOO packet and NEVER falsely SACK it!
                                        rx_pop <= 1'b1;
                                        need_ack <= 1'b1;
                                        ack_coalesce <= 1'b0;
                                        sack_ack_pending <= sack_enabled && sack_report_active;
                                        state <= RELEASE_WAIT;
                                    end
                                end else begin
                                    need_ack <= 1'b1;
                                    ack_coalesce <= 1'b0;
                                    sack_ack_pending <= sack_enabled && sack_report_active;
                                end
                            end
                        end else if (following_bytes != 32'd0) begin
                            if (skip_bytes != 32'd0) begin
                                bad_sequence <= bad_sequence + 1'b1;
                                if (sack_enabled && !seg_flags[0] && (payload_length <= 16'd1460)) begin
                                    dsack_pending <= 1'b1;
                                    dsack_left <= seg_seq;
                                    dsack_right <= rcv_nxt;
                                end
                            end
                            if (accept_bytes != 32'd0) begin
                                rx_pop <= 1'b0;
                                draining_ooo <= 1'b0;
                                copy_left <= accept_bytes[15:0];
                                copy_total <= accept_bytes[15:0];
                                copy_fin <= seg_flags[0] && (accept_bytes == following_bytes);
                                next_rcv_reg <= rcv_nxt + accept_bytes +
                                    {31'd0, (seg_flags[0] && (accept_bytes == following_bytes))};
                                stale_clear_mask <= {OOO_SLOTS{1'b0}};
                                next_hit_valid <= 1'b0;
                                next_rem_valid <= 1'b0;
                                scan_idx <= 4'd0;
                                scan_cnt <= 5'd0;
                                hit_scan_done <= (!ooo_enable) || (ooo_valid == {OOO_SLOTS{1'b0}});
                                if ((skip_bytes == 32'd0) && (rx_read_addr == (11'd34 + {3'd0, tcp_header_length}))) begin
                                    // Fast 0-wait transition: rx_word already holds first 8B of payload on next cycle
                                    rx_read_addr <= rx_read_addr + {7'd0, init_copy_n};
                                    state <= R_COPY_WRITE;
                                end else begin
                                    rx_read_addr <= 11'd34 + {3'd0, tcp_header_length} + skip_bytes[10:0];
                                    state <= R_COPY_REQ;
                                end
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
                R_OOO_WREQ: begin
                    rx_read_addr <= rx_read_addr + 11'd8;
                    state <= R_OOO_WRITE;
                end
                R_OOO_WRITE: begin
                    ooo_we <= 1'b1;
                    ooo_waddr_q <= {ooo_write_slot, ooo_wword[7:1]};
                    ooo_wodd_q <= ooo_wword[0];
                    ooo_wdata_q <= rx_word;
                    if (ooo_wleft <= 16'd8) begin
                        rx_pop <= 1'b1;
                        state <= R_OOO_SACK;
                    end else begin
                        ooo_wword <= ooo_wword + 8'd1;
                        ooo_wleft <= ooo_wleft - 16'd8;
                        rx_read_addr <= rx_read_addr + 11'd8;
                    end
                end
                R_OOO_SACK: if (scan_sack_done) begin
                    if (ooo_has_free && !ooo_dup_found) begin
                        ooo_valid[ooo_write_slot] <= 1'b1;
                        ooo_tag_we <= 1'b1;
                        ooo_tag_wslot <= ooo_write_slot;
                        ooo_tag_wdata <= {ooo_write_seq, ooo_write_end, ooo_write_len};
                    end
                    sack_block_valid <= 1'b1;
                    sack_left <= sack_cand_left;
                    sack_right <= sack_cand_right;
                    need_ack <= 1'b1;
                    ack_coalesce <= 1'b0;
                    sack_ack_pending <= sack_enabled && ooo_enable;
                    state <= RELEASE_WAIT;
                end
                R_OOO_REQ: begin
                    ooo_read_addr <= ooo_read_addr + {7'd0, copy_n};
                    state <= R_OOO_DRAIN;
                end
                R_OOO_DRAIN: begin
                    USER_RX_WENB <= copy_mask;
                    USER_RX_WDAT <= copy_word;
                    pending_write_bytes <= copy_n;
                    copy_left <= copy_left - {12'd0, copy_n};
                    ooo_read_addr <= ooo_read_addr +
                        (((copy_left - {12'd0, copy_n}) > 16'd8) ? 11'd8 : (copy_left[10:0] - {7'd0, copy_n}));
                    if (copy_left == {12'd0, copy_n})
                        state <= hit_scan_done ? R_COPY_END : R_COPY_SCAN;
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
                        state <= hit_scan_done ? R_COPY_END : R_COPY_SCAN;
                end
                R_COPY_SCAN: if (hit_scan_done) begin
                    state <= R_COPY_END;
                end
                R_COPY_END: begin
                    rcv_nxt <= next_rcv_reg;
                    ooo_valid <= ooo_valid & ~stale_clear_mask;
                    cur_hit_valid <= next_hit_valid && !copy_fin;
                    cur_hit_slot <= next_hit_slot;
                    cur_hit_skip <= next_hit_skip;
                    cur_hit_rem <= next_hit_rem;
                    if (copy_fin) begin
                        tcp_state <= CLOSE_WAIT;
                        app_quiet <= 8'd0;
                    end
                    rx_pop <= !draining_ooo;
                    draining_ooo <= 1'b0;
                    if (ooo_enable && next_hit_valid && !copy_fin) begin
                        // Hold intermediate ACKs while chaining contiguous OOO slots into 1 cumulative ACK
                        if (sack_block_valid) begin
                            if (!seq_lt(next_rcv_reg, sack_right))
                                sack_block_valid <= 1'b0;
                            else if (seq_lt(sack_left, next_rcv_reg))
                                sack_left <= next_rcv_reg;
                        end
                        need_ack <= 1'b1;
                        ack_segments <= 2'd1;
                        ack_coalesce <= 1'b1;
                        state <= RELEASE_WAIT;
                    end else if (sack_block_valid && seq_lt(next_rcv_reg, sack_right)) begin
                        if (seq_lt(sack_left, next_rcv_reg))
                            sack_left <= next_rcv_reg;
                        need_ack <= 1'b1;
                        ack_segments <= 2'd2;
                        ack_coalesce <= 1'b0;
                        sack_ack_pending <= sack_enabled && ooo_enable;
                        state <= RELEASE_WAIT;
                    end else if (ooo_enable && next_rem_valid && !copy_fin) begin
                        sack_block_valid <= 1'b0;
                        ooo_has_free <= 1'b0;
                        ooo_dup_found <= 1'b1;
                        sack_cand_left <= next_rem_seq;
                        sack_cand_right <= next_rem_end;
                        scan_idx <= 4'd0;
                        scan_cnt <= 5'd0;
                        scan_expanded <= 1'b0;
                        scan_sack_done <= 1'b0;
                        state <= R_OOO_SACK;
                    end else begin
                        sack_block_valid <= 1'b0;
                        sack_ack_pending <= 1'b0;
                        need_ack <= 1'b1;
                        if (draining_ooo) begin
                            ack_segments <= 2'd2;
                            ack_coalesce <= 1'b0;
                        end else begin
                            ack_segments <= (ack_segments < 2'd2) ? (ack_segments + 1'b1) : 2'd2;
                            ack_coalesce <= (copy_total == peer_mss) && !copy_fin &&
                                (next_receive_window >= ({16'd0, copy_total} + {16'd0, peer_mss}));
                        end
                        state <= RELEASE_WAIT;
                    end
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
        end
    end
endmodule
