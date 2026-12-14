// Two-slot RBCP transaction engine with per-slot 256x8b single-write-port
// distributed RAM (64 LUTRAM total, 4x smaller than the 16-bank 256-LUTRAM
// multi-writer array). Request body loads stream at 1 byte/cycle while the
// other slot may execute or publish independently without RAM contention.
module xtcp_g10_rbcp_engine #(
    parameter integer ENABLE_DIAGNOSTICS = 0
)(
    input wire clk, rst,
    input wire request_valid,
    output wire request_ready,
    input wire [47:0] request_mac,
    input wire [31:0] request_ip, request_address,
    input wire [15:0] request_port,
    input wire [7:0] request_command, request_id, request_length,
    input wire body_valid,
    input wire [7:0] body_data,
    input wire request_reject,
    output wire response_valid,
    input wire response_grant, response_published, response_abort,
    output wire [47:0] response_mac,
    output wire [31:0] response_ip,
    output wire [15:0] response_port,
    output wire [8:0] response_length,
    input wire [8:0] response_read_addr,
    output reg [7:0] response_read_data,
    output reg RBCP_ACT,
    output reg [31:0] RBCP_ADDR,
    output reg RBCP_WE, RBCP_RE,
    output reg [7:0] RBCP_WD,
    input wire RBCP_ACK,
    input wire [7:0] RBCP_RD,
    output wire internal_commit,
    output wire internal_write,
    input wire [7:0] internal_read_data,
    output reg [31:0] admitted_count, published_count, aborted_count, rejected_count,
    output wire [1:0] occupied,
    output reg input_contract_error
);
    localparam C_IDLE=0, C_REQUEST=1, C_WAIT=2, C_GAP=3, C_REPLY=4, C_PUBLISH=5;
    reg [2:0] state;
    reg [1:0] producer, consumer, valid_slots;
    wire head = consumer[0];
    wire tail = producer[0];
    reg loading, load_slot;
    reg [7:0] load_index;
    reg [47:0] mac[0:1];
    reg [31:0] ip[0:1], address[0:1];
    reg [15:0] port[0:1];
    reg [7:0] command[0:1], id[0:1], length[0:1];
    reg [7:0] bus_index;
    reg [5:0] wait_count;
    reg bus_error;

    assign occupied = producer - consumer;
    assign request_ready = (occupied < 2'd2) && !loading && !rst;
    wire accept = request_valid && request_ready;
    wire body_ok = loading && ({1'b0, load_index} < {1'b0, length[load_slot]});
    wire body_last = body_valid && body_ok &&
        ({1'b0, load_index} + 9'd1 == {1'b0, length[load_slot]});
    wire internal_page = (RBCP_ADDR[31:8] == 24'h000002) || (RBCP_ADDR[31:8] == 24'h000003);
    wire byte_complete = (state == C_WAIT) && (internal_page || RBCP_ACK || (wait_count == 6'd31));
    wire byte_timeout = byte_complete && !internal_page && !RBCP_ACK;
    wire reply_write = byte_complete && ((command[head] == 8'hc0) || byte_timeout);
    wire [7:0] reply_byte = internal_page ? internal_read_data : (RBCP_ACK ? RBCP_RD : 8'd0);
    wire retire = (state == C_PUBLISH) && (response_abort || response_published);

    assign internal_commit = (state == C_WAIT) && internal_page && !rst;
    assign internal_write = (command[head] == 8'h80);
    assign response_valid = (state == C_REPLY) && !rst;
    assign response_mac = mac[head];
    assign response_ip = ip[head];
    assign response_port = port[head];
    assign response_length = 9'd8 + {1'b0, length[head]};

    // Within any slot, FILL (valid_slots[slot]==0) and EXECUTE (valid_slots[slot]==1)
    // are strictly disjoint, so one 256x8b SDP distributed RAM per slot (32 LUTRAMs)
    // serves both without multi-writer arbitration.
    wire [7:0] read_index = (state == C_PUBLISH) ? (response_read_addr[7:0] - 8'd8) : bus_index;
    wire [7:0] body_read[0:1];
    generate
        for (genvar slot = 0; slot < 2; slot = slot + 1) begin : slots
            (* ram_style = "distributed" *) reg [7:0] mem[0:255];
            wire slot_fill = !rst && body_valid && body_ok && (load_slot == slot);
            wire slot_reply = !rst && reply_write && (head == slot);
            wire [7:0] slot_waddr = slot_fill ? load_index : bus_index;
            wire [7:0] slot_wdata = slot_fill ? body_data : reply_byte;
            always @(posedge clk) begin
                if (slot_fill || slot_reply)
                    mem[slot_waddr] <= slot_wdata;
            end
            assign body_read[slot] = mem[read_index];
        end
    endgenerate

    always @* begin
        response_read_data = 8'd0;
        case (response_read_addr)
            9'd0: response_read_data = 8'hff;
            9'd1: response_read_data = command[head] | 8'h08 | {7'd0, bus_error};
            9'd2: response_read_data = id[head];
            9'd3: response_read_data = length[head];
            9'd4: response_read_data = address[head][31:24];
            9'd5: response_read_data = address[head][23:16];
            9'd6: response_read_data = address[head][15:8];
            9'd7: response_read_data = address[head][7:0];
            default: if (response_read_addr < response_length) response_read_data = body_read[head];
        endcase
    end

    reg [1:0] next_valid;
    always @* begin
        next_valid = valid_slots;
        if (accept) next_valid[tail] = (request_command == 8'hc0) || (request_length == 8'd0);
        if (body_last) next_valid[load_slot] = 1'b1;
        if (retire) next_valid[head] = 1'b0;
    end

    always @(posedge clk) begin
        RBCP_WE <= 1'b0;
        RBCP_RE <= 1'b0;
        if (rst) begin
            state <= C_IDLE;
            producer <= 2'd0;
            consumer <= 2'd0;
            valid_slots <= 2'd0;
            loading <= 1'b0;
            load_slot <= 1'b0;
            load_index <= 8'd0;
            bus_index <= 8'd0;
            wait_count <= 6'd0;
            bus_error <= 1'b0;
            RBCP_ACT <= 1'b0;
            RBCP_ADDR <= 32'd0;
            RBCP_WD <= 8'd0;
            admitted_count <= 32'd0;
            published_count <= 32'd0;
            aborted_count <= 32'd0;
            rejected_count <= 32'd0;
            input_contract_error <= 1'b0;
            for (integer s = 0; s < 2; s = s + 1) begin
                mac[s] <= 48'd0;
                ip[s] <= 32'd0;
                port[s] <= 16'd0;
                address[s] <= 32'd0;
                command[s] <= 8'd0;
                id[s] <= 8'd0;
                length[s] <= 8'd0;
            end
        end else begin
            valid_slots <= next_valid;
            if (ENABLE_DIAGNOSTICS != 0) begin
                if (request_reject) rejected_count <= rejected_count + 1'b1;
                if (body_valid && !body_ok) input_contract_error <= 1'b1;
            end
            if (accept) begin
                mac[tail] <= request_mac;
                ip[tail] <= request_ip;
                port[tail] <= request_port;
                address[tail] <= request_address;
                command[tail] <= request_command;
                id[tail] <= request_id;
                length[tail] <= request_length;
                producer <= producer + 1'b1;
                if (ENABLE_DIAGNOSTICS != 0) admitted_count <= admitted_count + 1'b1;
                if ((request_command == 8'h80) && (request_length != 8'd0)) begin
                    loading <= 1'b1;
                    load_slot <= tail;
                    load_index <= 8'd0;
                end
            end
            if (body_valid && body_ok) begin
                load_index <= load_index + 8'd1;
                if (body_last) loading <= 1'b0;
            end
            case (state)
                C_IDLE: if (valid_slots[head] && (occupied != 2'd0)) begin
                    RBCP_ACT <= 1'b1;
                    bus_index <= 8'd0;
                    bus_error <= 1'b0;
                    state <= (length[head] == 8'd0) ? C_REPLY : C_REQUEST;
                end
                C_REQUEST: begin
                    RBCP_ADDR <= address[head] + {24'd0, bus_index};
                    RBCP_WD <= body_read[head];
                    wait_count <= 6'd0;
                    if (((address[head] + {24'd0, bus_index}) >> 8 != 24'h000002) &&
                        ((address[head] + {24'd0, bus_index}) >> 8 != 24'h000003)) begin
                        RBCP_WE <= (command[head] == 8'h80);
                        RBCP_RE <= (command[head] == 8'hc0);
                    end
                    state <= C_WAIT;
                end
                C_WAIT: begin
                    wait_count <= wait_count + 1'b1;
                    if (byte_complete) begin
                        if (byte_timeout) bus_error <= 1'b1;
                        bus_index <= bus_index + 8'd1;
                        state <= C_GAP;
                        if ((command[head] == 8'hc0) &&
                            ({1'b0, bus_index} + 9'd1 < {1'b0, length[head]}) &&
                            ((RBCP_ADDR[31:8] == 24'h000002) ||
                             ((RBCP_ADDR[31:8] == 24'h000003) && (RBCP_ADDR[7:0] != 8'hff)))) begin
                            RBCP_ADDR <= RBCP_ADDR + 32'd1;
                            wait_count <= 6'd0;
                            state <= C_WAIT;
                        end
                    end
                end
                C_GAP: state <= (bus_index == length[head]) ? C_REPLY : C_REQUEST;
                C_REPLY: begin
                    RBCP_ACT <= 1'b0;
                    if (response_grant) state <= C_PUBLISH;
                end
                C_PUBLISH: if (retire) begin
                    consumer <= consumer + 1'b1;
                    state <= C_IDLE;
                    if (ENABLE_DIAGNOSTICS != 0) begin
                        if (response_abort) aborted_count <= aborted_count + 1'b1;
                        else published_count <= published_count + 1'b1;
                    end
                end
                default: state <= C_IDLE;
            endcase
        end
    end
endmodule
