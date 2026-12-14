// Unified XTCP-25G Standard Edition IPv4 endpoint (PROFILE=1: 1500 MTU, PROFILE=2: 9000 MTU Jumbo).
// Both 25G profiles instantiate the single parameterized xtcp_g25_tcp_core engine.
module xtcp_std25 #(
    parameter integer PROFILE = 1,
    parameter integer RX_ADDR_BITS = 19,
    parameter integer TX_ADDR_BITS = 20,
    parameter integer REORDER_SLOT_BITS = 8,
    parameter integer ENABLE_DIAGNOSTICS = 0,
    parameter [47:0] LOCAL_MAC = 48'h025100030001,
    parameter [31:0] LOCAL_IP = 32'hC0A80A0A,
    parameter [15:0] TCP_PORT = 16'd24,
    parameter [15:0] RBCP_PORT = 16'd4660
)(
    input  wire APP_CLK,
    input  wire APP_RST,
    input  wire LINE_CLK,
    input  wire LINE_RST,
    input  wire [63:0] XGMII_RXD,
    input  wire [7:0] XGMII_RXC,
    output wire [63:0] XGMII_TXD,
    output wire [7:0] XGMII_TXC,
    output wire APP_RESET_OUT,
    output wire RBCP_ACT,
    output wire [31:0] RBCP_ADDR,
    output wire RBCP_WE,
    output wire RBCP_RE,
    output wire [7:0] RBCP_WD,
    input  wire RBCP_ACK,
    input  wire [7:0] RBCP_RD,
    output wire USER_SESSION_ESTABLISHED,
    output wire USER_SESSION_CLOSE_REQ,
    input  wire USER_SESSION_CLOSE_ACK,
    input  wire [127:0] USER_TX_D,
    input  wire [4:0] USER_TX_B,
    output wire USER_TX_AFULL,
    input  wire [RX_ADDR_BITS-1:0] USER_RX_SIZE,
    input  wire [RX_ADDR_BITS-1:0] USER_RX_RADR,
    output wire USER_RX_CLR_ENB,
    output wire [RX_ADDR_BITS-1:0] USER_RX_WADR,
    output wire [15:0] USER_RX_WENB,
    output wire [127:0] USER_RX_WDAT
);
    localparam integer SELECTED_MTU = (PROFILE == 2) ? 9000 : 1500;
    localparam [7:0] SELECTED_REV = (PROFILE == 2) ? 8'd36 : 8'd28;

    xtcp_g25_tcp_core #(
        .LOCAL_MAC(LOCAL_MAC),
        .LOCAL_IP(LOCAL_IP),
        .TCP_PORT(TCP_PORT),
        .RBCP_PORT(RBCP_PORT),
        .CLOCK_HZ(195312500),
        .IP_MTU(SELECTED_MTU),
        .CORE_REVISION(SELECTED_REV),
        .RX_ADDR_BITS(RX_ADDR_BITS),
        .TX_ADDR_BITS(TX_ADDR_BITS),
        .REORDER_SLOT_BITS(REORDER_SLOT_BITS),
        .FRONT_DESC_BITS(8),
        .FRONT_WORD_BITS(13),
        .LOSS_GUARD_DEFAULT(24),
        .ENABLE_DIAGNOSTICS(ENABLE_DIAGNOSTICS)
    ) engine (
        .XGMII_CLOCK(APP_CLK),
        .RSTs(APP_RST),
        .LINE_CLOCK(LINE_CLK),
        .LINE_RST(LINE_RST),
        .XGMII_RXD(XGMII_RXD),
        .XGMII_RXC(XGMII_RXC),
        .XGMII_TXD(XGMII_TXD),
        .XGMII_TXC(XGMII_TXC),
        .APP_RESET_OUT(APP_RESET_OUT),
        .RBCP_ACT(RBCP_ACT),
        .RBCP_ADDR(RBCP_ADDR),
        .RBCP_WE(RBCP_WE),
        .RBCP_RE(RBCP_RE),
        .RBCP_WD(RBCP_WD),
        .RBCP_ACK(RBCP_ACK),
        .RBCP_RD(RBCP_RD),
        .USER_SESSION_OPEN_REQ(1'b0),
        .USER_SESSION_ESTABLISHED(USER_SESSION_ESTABLISHED),
        .USER_SESSION_CLOSE_REQ(USER_SESSION_CLOSE_REQ),
        .USER_SESSION_CLOSE_ACK(USER_SESSION_CLOSE_ACK),
        .USER_TX_D(USER_TX_D),
        .USER_TX_B(USER_TX_B),
        .USER_TX_AFULL(USER_TX_AFULL),
        .USER_RX_SIZE(USER_RX_SIZE),
        .USER_RX_RADR(USER_RX_RADR),
        .USER_RX_CLR_ENB(USER_RX_CLR_ENB),
        .USER_RX_CLR_REQ(1'b0),
        .USER_RX_WADR(USER_RX_WADR),
        .USER_RX_WENB(USER_RX_WENB),
        .USER_RX_WDAT(USER_RX_WDAT)
    );

    // synthesis translate_off
    initial begin
        if (PROFILE != 1 && PROFILE != 2) $error("XTCP-25G Standard supports PROFILE 1 (1500 MTU) or 2 (9000 MTU)");
        if (LOCAL_MAC[40] || LOCAL_MAC == 0) $error("XTCP requires a nonzero unicast MAC");
    end
    // synthesis translate_on
endmodule
