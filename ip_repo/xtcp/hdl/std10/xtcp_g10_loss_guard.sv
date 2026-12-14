// Bounded loss confirmation after the third valid duplicate ACK.
// Uses DSP-free shift-add deadline register (0 DSP48E2) and gates telemetry
// counters behind ENABLE_DIAGNOSTICS.
module xtcp_g10_loss_guard #(
    parameter integer CLOCKS_PER_UNIT = 625,
    parameter integer ENABLE_DIAGNOSTICS = 0
)(
    input wire clk, rst, clear, clear_statistics,
    input wire [7:0] units,
    input wire arm, cancel_ack, confirm, duplicate_event,
    input wire [31:0] arm_una, arm_nxt, arm_cwnd, arm_flight,
    output reg pending,
    output wire ready,
    output reg [15:0] age,
    output reg [31:0] pending_una,
    output reg [31:0] armed_count, cancelled_count, confirmed_count, aborted_count,
    output reg [31:0] max_age, peak_duplicates,
    output reg [31:0] first_una, first_nxt, first_cwnd, first_flight
);
    (* use_dsp = "no" *) wire [15:0] deadline_comb = (CLOCKS_PER_UNIT == 625) ?
        (({8'd0, units} << 9) + ({8'd0, units} << 6) + ({8'd0, units} << 5) + ({8'd0, units} << 4) + {8'd0, units}) :
        (units * CLOCKS_PER_UNIT[15:0]);
    reg [15:0] deadline_q;
    reg [15:0] duplicates;
    assign ready = pending && (units != 8'd0) && (age >= deadline_q);

    always @(posedge clk) begin
        deadline_q <= deadline_comb;
        if (rst || clear_statistics) begin
            pending <= 1'b0;
            age <= 16'd0;
            pending_una <= 32'd0;
            duplicates <= 16'd0;
            armed_count <= 32'd0;
            cancelled_count <= 32'd0;
            confirmed_count <= 32'd0;
            aborted_count <= 32'd0;
            max_age <= 32'd0;
            peak_duplicates <= 32'd0;
            first_una <= 32'd0;
            first_nxt <= 32'd0;
            first_cwnd <= 32'd0;
            first_flight <= 32'd0;
        end else begin
            if (pending) begin
                if (age != 16'hffff) age <= age + 1'b1;
                if (ENABLE_DIAGNOSTICS != 0) begin
                    if ({16'd0, age} > max_age) max_age <= {16'd0, age};
                    if (duplicate_event && (duplicates != 16'hffff)) begin
                        duplicates <= duplicates + 1'b1;
                        if ({16'd0, duplicates} + 32'd1 > peak_duplicates)
                            peak_duplicates <= {16'd0, duplicates} + 32'd1;
                    end else if ({16'd0, duplicates} > peak_duplicates) begin
                        peak_duplicates <= {16'd0, duplicates};
                    end
                end
            end
            if (clear || (units == 8'd0)) begin
                if ((ENABLE_DIAGNOSTICS != 0) && pending) aborted_count <= aborted_count + 1'b1;
                pending <= 1'b0;
                age <= 16'd0;
                duplicates <= 16'd0;
            end else if (cancel_ack) begin
                if ((ENABLE_DIAGNOSTICS != 0) && pending) cancelled_count <= cancelled_count + 1'b1;
                pending <= 1'b0;
                age <= 16'd0;
                duplicates <= 16'd0;
            end else if (confirm && ready) begin
                if (ENABLE_DIAGNOSTICS != 0) confirmed_count <= confirmed_count + 1'b1;
                pending <= 1'b0;
                age <= 16'd0;
                duplicates <= 16'd0;
            end else if (arm && !pending) begin
                pending <= 1'b1;
                age <= 16'd0;
                pending_una <= arm_una;
                if (ENABLE_DIAGNOSTICS != 0) begin
                    duplicates <= 16'd3;
                    armed_count <= armed_count + 1'b1;
                    if (armed_count == 32'd0) begin
                        first_una <= arm_una;
                        first_nxt <= arm_nxt;
                        first_cwnd <= arm_cwnd;
                        first_flight <= arm_flight;
                    end
                end
            end
        end
    end
endmodule
