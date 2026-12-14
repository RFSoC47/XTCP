// Copyright 2026 Tao Xue. SPDX-License-Identifier: Apache-2.0
// MODEL 0 = XTCP-10G-STD, 1 = XTCP-10G-BRAM, 2 = XTCP-25G-STD.
// Set the same MODEL and network identity on the endpoint and the reference application.
module xtcp_example_app #(
    parameter integer MODEL = 0,
    parameter [47:0] LOCAL_MAC = 48'h025100030001,
    parameter [31:0] LOCAL_IP = 32'hC0A80A0A,
    parameter [15:0] TCP_PORT = 16'd24,
    parameter [15:0] RBCP_PORT = 16'd4660
)(
    input wire clk, reset,
    input wire [31:0] rbcp_addr,
    input wire rbcp_we, rbcp_re,
    input wire [7:0] rbcp_wd,
    output wire rbcp_ack, output wire [7:0] rbcp_rd,
    input wire established, close_req, tx_afull,
    output wire close_ack,
    output wire [(MODEL==2 ? 127 : 63):0] tx_data, output wire [(MODEL==2 ? 4 : 3):0] tx_bytes,
    output wire [(MODEL==2 ? 18 : (MODEL==1 ? 16 : 17)):0] rx_size, output wire [(MODEL==2 ? 18 : (MODEL==1 ? 16 : 17)):0] rx_raddr,
    input wire rx_clear_enable, input wire [(MODEL==2 ? 18 : (MODEL==1 ? 16 : 17)):0] rx_waddr,
    input wire [(MODEL==2 ? 15 : 7):0] rx_write_enable, input wire [(MODEL==2 ? 127 : 63):0] rx_write_data,
    input wire [15:0] status_flags
);
    generate
        if (MODEL == 0) begin : select_std10
            xtcp_example_app_std10 #(
                .PROFILE(0), .TIER(1), .ADDR_BITS(18),
                .LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP), .TCP_PORT(TCP_PORT), .RBCP_PORT(RBCP_PORT)
            ) impl (
                .clk(clk),
                .reset(reset),
                .rbcp_addr(rbcp_addr),
                .rbcp_we(rbcp_we),
                .rbcp_re(rbcp_re),
                .rbcp_wd(rbcp_wd),
                .rbcp_ack(rbcp_ack),
                .rbcp_rd(rbcp_rd),
                .established(established),
                .close_req(close_req),
                .tx_afull(tx_afull),
                .close_ack(close_ack),
                .tx_data(tx_data),
                .tx_bytes(tx_bytes),
                .rx_size(rx_size),
                .rx_raddr(rx_raddr),
                .rx_clear_enable(rx_clear_enable),
                .rx_waddr(rx_waddr),
                .rx_write_enable(rx_write_enable),
                .rx_write_data(rx_write_data),
                .status_flags(status_flags)
            );
        end
        else if (MODEL == 1) begin : select_bram10
            xtcp_example_app_bram10 #(
                .PROFILE(0), .ADDR_BITS(17),
                .LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP), .TCP_PORT(TCP_PORT), .RBCP_PORT(RBCP_PORT)
            ) impl (
                .clk(clk),
                .reset(reset),
                .rbcp_addr(rbcp_addr),
                .rbcp_we(rbcp_we),
                .rbcp_re(rbcp_re),
                .rbcp_wd(rbcp_wd),
                .rbcp_ack(rbcp_ack),
                .rbcp_rd(rbcp_rd),
                .established(established),
                .close_req(close_req),
                .tx_afull(tx_afull),
                .close_ack(close_ack),
                .tx_data(tx_data),
                .tx_bytes(tx_bytes),
                .rx_size(rx_size),
                .rx_raddr(rx_raddr),
                .rx_clear_enable(rx_clear_enable),
                .rx_waddr(rx_waddr),
                .rx_write_enable(rx_write_enable),
                .rx_write_data(rx_write_data),
                .status_flags(status_flags)
            );
        end
        else if (MODEL == 2) begin : select_std25
            xtcp_example_app_std25 #(
                .PROFILE(2), .ADDR_BITS(19),
                .LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP), .TCP_PORT(TCP_PORT), .RBCP_PORT(RBCP_PORT)
            ) impl (
                .clk(clk),
                .reset(reset),
                .rbcp_addr(rbcp_addr),
                .rbcp_we(rbcp_we),
                .rbcp_re(rbcp_re),
                .rbcp_wd(rbcp_wd),
                .rbcp_ack(rbcp_ack),
                .rbcp_rd(rbcp_rd),
                .established(established),
                .close_req(close_req),
                .tx_afull(tx_afull),
                .close_ack(close_ack),
                .tx_data(tx_data),
                .tx_bytes(tx_bytes),
                .rx_size(rx_size),
                .rx_raddr(rx_raddr),
                .rx_clear_enable(rx_clear_enable),
                .rx_waddr(rx_waddr),
                .rx_write_enable(rx_write_enable),
                .rx_write_data(rx_write_data),
                .status_flags(status_flags)
            );
        end
        else begin : invalid_model
            // synthesis translate_off
            initial $error("Use MODEL=0, 1 or 2");
            // synthesis translate_on
        end
    endgenerate
endmodule
