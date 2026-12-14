// Copyright 2026 Tao Xue. SPDX-License-Identifier: Apache-2.0
// MODEL 0 = XTCP-10G-STD, 1 = XTCP-10G-BRAM, 2 = XTCP-25G-STD.
// Set the same MODEL and network identity on the endpoint and the reference application.
module xtcp #(
    parameter integer MODEL = 0,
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
    input  wire [(MODEL==2 ? 127 : 63):0] USER_TX_D,
    input  wire [(MODEL==2 ? 4 : 3):0] USER_TX_B,
    output wire USER_TX_AFULL,
    input  wire [(MODEL==2 ? 18 : (MODEL==1 ? 16 : 17)):0] USER_RX_SIZE,
    input  wire [(MODEL==2 ? 18 : (MODEL==1 ? 16 : 17)):0] USER_RX_RADR,
    output wire USER_RX_CLR_ENB,
    output wire [(MODEL==2 ? 18 : (MODEL==1 ? 16 : 17)):0] USER_RX_WADR,
    output wire [(MODEL==2 ? 15 : 7):0] USER_RX_WENB,
    output wire [(MODEL==2 ? 127 : 63):0] USER_RX_WDAT
);
    generate
        if (MODEL == 0) begin : select_std10
            xtcp_std10 #(
                .PROFILE(0), .TIER(1), .ENABLE_DIAGNOSTICS(0), .G10_RX_ADDR_BITS(18), .G10_TX_ADDR_BITS(18),
                .LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP), .TCP_PORT(TCP_PORT), .RBCP_PORT(RBCP_PORT)
            ) impl (
                .APP_CLK(APP_CLK),
                .APP_RST(APP_RST),
                .LINE_CLK(LINE_CLK),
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
                .USER_SESSION_ESTABLISHED(USER_SESSION_ESTABLISHED),
                .USER_SESSION_CLOSE_REQ(USER_SESSION_CLOSE_REQ),
                .USER_SESSION_CLOSE_ACK(USER_SESSION_CLOSE_ACK),
                .USER_TX_D(USER_TX_D),
                .USER_TX_B(USER_TX_B),
                .USER_TX_AFULL(USER_TX_AFULL),
                .USER_RX_SIZE(USER_RX_SIZE),
                .USER_RX_RADR(USER_RX_RADR),
                .USER_RX_CLR_ENB(USER_RX_CLR_ENB),
                .USER_RX_WADR(USER_RX_WADR),
                .USER_RX_WENB(USER_RX_WENB),
                .USER_RX_WDAT(USER_RX_WDAT)
            );
        end
        else if (MODEL == 1) begin : select_bram10
            xtcp_bram10 #(
                .PROFILE(0), .G10_RX_ADDR_BITS(17), .G10_TX_ADDR_BITS(18),
                .LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP), .TCP_PORT(TCP_PORT), .RBCP_PORT(RBCP_PORT)
            ) impl (
                .APP_CLK(APP_CLK),
                .APP_RST(APP_RST),
                .LINE_CLK(LINE_CLK),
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
                .USER_SESSION_ESTABLISHED(USER_SESSION_ESTABLISHED),
                .USER_SESSION_CLOSE_REQ(USER_SESSION_CLOSE_REQ),
                .USER_SESSION_CLOSE_ACK(USER_SESSION_CLOSE_ACK),
                .USER_TX_D(USER_TX_D),
                .USER_TX_B(USER_TX_B),
                .USER_TX_AFULL(USER_TX_AFULL),
                .USER_RX_SIZE(USER_RX_SIZE),
                .USER_RX_RADR(USER_RX_RADR),
                .USER_RX_CLR_ENB(USER_RX_CLR_ENB),
                .USER_RX_WADR(USER_RX_WADR),
                .USER_RX_WENB(USER_RX_WENB),
                .USER_RX_WDAT(USER_RX_WDAT)
            );
        end
        else if (MODEL == 2) begin : select_std25
            xtcp_std25 #(
                .PROFILE(2), .RX_ADDR_BITS(19), .TX_ADDR_BITS(20), .REORDER_SLOT_BITS(8), .ENABLE_DIAGNOSTICS(0),
                .LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP), .TCP_PORT(TCP_PORT), .RBCP_PORT(RBCP_PORT)
            ) impl (
                .APP_CLK(APP_CLK),
                .APP_RST(APP_RST),
                .LINE_CLK(LINE_CLK),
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
                .USER_SESSION_ESTABLISHED(USER_SESSION_ESTABLISHED),
                .USER_SESSION_CLOSE_REQ(USER_SESSION_CLOSE_REQ),
                .USER_SESSION_CLOSE_ACK(USER_SESSION_CLOSE_ACK),
                .USER_TX_D(USER_TX_D),
                .USER_TX_B(USER_TX_B),
                .USER_TX_AFULL(USER_TX_AFULL),
                .USER_RX_SIZE(USER_RX_SIZE),
                .USER_RX_RADR(USER_RX_RADR),
                .USER_RX_CLR_ENB(USER_RX_CLR_ENB),
                .USER_RX_WADR(USER_RX_WADR),
                .USER_RX_WENB(USER_RX_WENB),
                .USER_RX_WDAT(USER_RX_WDAT)
            );
        end
        else begin : invalid_model
            // synthesis translate_off
            initial $error("Use MODEL=0, 1 or 2");
            // synthesis translate_on
        end
    endgenerate
endmodule
