// Unified 25G 128-bit Out-of-Order Payload Memory with 2 KiB Dynamic Page-Pool URAM (READ_LATENCY_B=2).
// Rev 36 (512 KiB / 16 URAM288 Edition, SLOT_BITS = 8 -> 256 physical slots, 255 usable 2-KiB pages):
//   - IP_MTU <= 1500: 256 x 2 KiB = 512 KiB (16 URAM288 when SLOT_BITS=8), direct 1:1 slot-to-page mapping.
//   - IP_MTU >  1500: 256 x 2 KiB = 512 KiB (16 URAM288), split into dual symmetric 128-page load-balanced
//     allocation pools (Pool 0: pages 0..127 = 128 pages; Pool 1: pages 128..254 = 127 usable pages, page 255 reserved)
//     preserving Rev 35's fast 128-bit priority-encoder depth while providing 255 usable 2-KiB pages:
//       * Supports 51 full 8,960 B Jumbo OOO frames (51 x 5 = 255 pages = 456,960 B, 0 wasted Jumbo pages, +104% vs Rev 35!)
//       * Supports 255 standard 1,460 B 1500-MTU OOO frames (372,300 B, +99.2% vs Rev 35!)
//       * Keeps free_pages_out (0..255) & used_pages (0..255) exact 8-bit u8 integers for 0x037C..0x037F compatibility!
module xtcp_g25_rx_reorder_mem #(
    parameter integer SLOT_BITS = 8,
    parameter integer IP_MTU = 1500,
    localparam integer OFFSET_BITS = (IP_MTU > 1500) ? 14 : 11
)(
    input wire clk, rst, clear_all,
    input wire alloc_req,
    input wire [SLOT_BITS-1:0] alloc_slot,
    input wire [2:0] alloc_req_pages,
    input wire [15:0] alloc_bytes,
    output wire alloc_can_fit,
    output wire alloc_busy,
    input wire retire_req,
    input wire [SLOT_BITS-1:0] retire_slot,
    output wire retire_busy,
    input wire write_en,
    input wire [SLOT_BITS-1:0] write_slot, read_slot,
    input wire [OFFSET_BITS-1:0] write_addr, read_addr,
    input wire [127:0] write_data,
    input wire [15:0] write_keep,
    output wire [127:0] read_data,
    output wire [7:0] free_pages_out
);
    localparam integer PAGE_BITS = (IP_MTU > 1500) ? ((SLOT_BITS >= 8) ? 8 : 7) : SLOT_BITS;
    localparam integer BANK_ADDR_BITS = PAGE_BITS + 6; // 64 row-pairs (2 KiB) per page
    localparam integer BANK_WORDS = 1 << BANK_ADDR_BITS;

    wire [PAGE_BITS-1:0] wr_phys_page;
    wire [PAGE_BITS-1:0] odd_phys_page;
    wire [PAGE_BITS-1:0] even_phys_page;
    wire [5:0] wr_intra_pair = write_addr[10:5];
    wire [5:0] odd_intra_pair = read_addr[10:5];
    wire [5:0] even_intra_pair;

    generate
        if (IP_MTU <= 1500) begin : gen_direct_1500
            assign alloc_can_fit = 1'b1;
            assign alloc_busy = 1'b0;
            assign retire_busy = 1'b0;
            assign free_pages_out = (SLOT_BITS >= 8) ? 8'd255 : 8'd128;
            assign wr_phys_page = write_slot;
            assign odd_phys_page = read_slot;
            assign even_phys_page = read_slot;
            assign even_intra_pair = read_addr[10:5] + {5'd0, read_addr[4]};
        end else if (PAGE_BITS == 7) begin : gen_paged_jumbo_128
            localparam integer NUM_PAGES = 128;
            localparam integer SLOTS = 1 << SLOT_BITS;

            reg [NUM_PAGES-1:0] page_used;
            reg [7:0] free_pages;
            reg [2:0] slot_npages[0:SLOTS-1];
            reg [PAGE_BITS-1:0] active_wr_pages[0:7];
            reg [SLOT_BITS-1:0] alloc_owner_slot, free_owner_slot;
            reg [2:0] alloc_idx, alloc_left, free_idx, free_left;

            wire [3:0] probe_pages_full = (alloc_bytes == 16'd0) ? 4'd0 : ((alloc_bytes + 16'd2047) >> 11);
            wire [2:0] probe_pages = probe_pages_full[2:0];
            wire retire_slot_conflict = (free_left != 3'd0) && (alloc_slot == free_owner_slot);

            assign alloc_busy = (alloc_left != 3'd0) || retire_slot_conflict;
            assign retire_busy = (free_left != 3'd0);
            assign alloc_can_fit = !alloc_busy && (free_pages >= {5'd0, probe_pages});
            assign free_pages_out = free_pages;

            function automatic [6:0] find_first_free128_single(input [127:0] used_vec);
                reg found;
                begin
                    find_first_free128_single = 7'd0;
                    found = 1'b0;
                    for (integer p = 0; p < 128; p = p + 1) begin
                        if (!found && !used_vec[p]) begin
                            find_first_free128_single = p[6:0];
                            found = 1'b1;
                        end
                    end
                end
            endfunction

            wire [PAGE_BITS-1:0] next_free_page = find_first_free128_single(page_used);
            wire do_alloc_first = alloc_req && (alloc_req_pages != 3'd0);
            wire do_alloc_cont = !alloc_req && (alloc_left != 3'd0);
            wire slot_table_we = do_alloc_first || do_alloc_cont;
            wire [SLOT_BITS+3-1:0] slot_table_waddr = do_alloc_first ?
                {alloc_slot, 3'd0} : {alloc_owner_slot, alloc_idx};

            wire [8:0] odd_pair9 = read_addr[13:5];
            wire [8:0] even_pair9 = read_addr[13:5] + {8'd0, read_addr[4]};
            assign even_intra_pair = even_pair9[5:0];

            (* ram_style = "distributed" *) reg [PAGE_BITS-1:0] page_tab_odd[0:SLOTS*8-1];
            (* ram_style = "distributed" *) reg [PAGE_BITS-1:0] page_tab_even[0:SLOTS*8-1];
            (* ram_style = "distributed" *) reg [PAGE_BITS-1:0] page_tab_free[0:SLOTS*8-1];

            initial begin
                for (integer idx = 0; idx < SLOTS; idx = idx + 1) slot_npages[idx] = 3'd0;
                for (integer idx = 0; idx < SLOTS * 8; idx = idx + 1) begin
                    page_tab_odd[idx] = {PAGE_BITS{1'b0}};
                    page_tab_even[idx] = {PAGE_BITS{1'b0}};
                    page_tab_free[idx] = {PAGE_BITS{1'b0}};
                end
            end

            always @(posedge clk) begin
                if (slot_table_we) begin
                    page_tab_odd[slot_table_waddr] <= next_free_page;
                    page_tab_even[slot_table_waddr] <= next_free_page;
                    page_tab_free[slot_table_waddr] <= next_free_page;
                end
            end

            assign odd_phys_page = page_tab_odd[{read_slot, odd_pair9[8:6]}];
            assign even_phys_page = page_tab_even[{read_slot, even_pair9[8:6]}];
            assign wr_phys_page = active_wr_pages[write_addr[13:11]];

            wire do_free_step = (free_left != 3'd0);
            wire [PAGE_BITS-1:0] freed_phys_page = page_tab_free[{free_owner_slot, free_idx}];

            always @(posedge clk) begin
                if (rst || clear_all) begin
                    page_used <= {NUM_PAGES{1'b0}};
                    free_pages <= 8'd128;
                    alloc_owner_slot <= {SLOT_BITS{1'b0}};
                    alloc_idx <= 3'd0; alloc_left <= 3'd0;
                    free_owner_slot <= {SLOT_BITS{1'b0}};
                    free_idx <= 3'd0; free_left <= 3'd0;
                    for (integer k = 0; k < 8; k = k + 1) active_wr_pages[k] <= {PAGE_BITS{1'b0}};
                end else begin
                    if (alloc_req) begin
                        slot_npages[alloc_slot] <= alloc_req_pages;
                        alloc_owner_slot <= alloc_slot;
                        if (alloc_req_pages != 3'd0) begin
                            page_used[next_free_page] <= 1'b1;
                            active_wr_pages[0] <= next_free_page;
                            alloc_idx <= 3'd1;
                            alloc_left <= alloc_req_pages - 3'd1;
                        end else begin
                            alloc_idx <= 3'd0; alloc_left <= 3'd0;
                        end
                    end else if (do_alloc_cont) begin
                        page_used[next_free_page] <= 1'b1;
                        active_wr_pages[alloc_idx] <= next_free_page;
                        alloc_idx <= alloc_idx + 3'd1;
                        alloc_left <= alloc_left - 3'd1;
                    end

                    if (do_free_step) begin
                        page_used[freed_phys_page] <= 1'b0;
                        free_idx <= free_idx + 3'd1;
                        free_left <= free_left - 3'd1;
                    end else if (retire_req && (slot_npages[retire_slot] != 3'd0)) begin
                        free_owner_slot <= retire_slot;
                        free_idx <= 3'd0;
                        free_left <= slot_npages[retire_slot];
                        slot_npages[retire_slot] <= 3'd0;
                    end

                    case ({slot_table_we, do_free_step})
                        2'b10: free_pages <= free_pages - 8'd1;
                        2'b01: free_pages <= free_pages + 8'd1;
                        default: free_pages <= free_pages;
                    endcase
                end
            end
        end else begin : gen_paged_jumbo
            localparam integer HALF_PAGES = 128;
            localparam integer USABLE_PAGES = 255; // 51 x 5 Jumbo pages = 255, fits u8 [0..255] with 0 wrap!
            localparam integer SLOTS = 1 << SLOT_BITS;

            reg [HALF_PAGES-1:0] page_used_0;
            reg [HALF_PAGES-1:0] page_used_1;
            reg [7:0] free_pages_0;
            reg [7:0] free_pages_1;
            reg [7:0] free_pages;
            reg prefer_pool1_q;
            reg [2:0] slot_npages[0:SLOTS-1];

            // Active BG writer's up to 5 allocated physical pages (latched as they allocate).
            reg [PAGE_BITS-1:0] active_wr_pages[0:7];
            reg [SLOT_BITS-1:0] alloc_owner_slot;
            reg [2:0] alloc_idx, alloc_left;

            reg [SLOT_BITS-1:0] free_owner_slot;
            reg [2:0] free_idx, free_left;

            wire [3:0] probe_pages_full = (alloc_bytes == 16'd0) ? 4'd0 : ((alloc_bytes + 16'd2047) >> 11);
            wire [2:0] probe_pages = probe_pages_full[2:0];
            wire retire_slot_conflict = (free_left != 3'd0) && (alloc_slot == free_owner_slot);

            assign alloc_busy = (alloc_left != 3'd0) || retire_slot_conflict;
            assign retire_busy = (free_left != 3'd0);
            assign alloc_can_fit = !alloc_busy && (free_pages >= {5'd0, probe_pages});
            assign free_pages_out = free_pages;

            function automatic [6:0] find_first_free128(input [127:0] used_vec);
                reg found;
                begin
                    find_first_free128 = 7'd0;
                    found = 1'b0;
                    for (integer p = 0; p < 128; p = p + 1) begin
                        if (!found && !used_vec[p]) begin
                            find_first_free128 = p[6:0];
                            found = 1'b1;
                        end
                    end
                end
            endfunction

            wire [6:0] fff_0 = find_first_free128(page_used_0);
            wire [6:0] fff_1 = find_first_free128(page_used_1);
            wire pool0_has_free = (free_pages_0 != 8'd0);
            wire pool1_has_free = (free_pages_1 != 8'd0);
            wire use_pool1 = pool1_has_free && (!pool0_has_free || prefer_pool1_q);
            wire [PAGE_BITS-1:0] next_free_page = use_pool1 ? {1'b1, fff_1} : {1'b0, fff_0};

            wire do_alloc_first = alloc_req && (alloc_req_pages != 3'd0);
            wire do_alloc_cont = !alloc_req && (alloc_left != 3'd0);
            wire slot_table_we = do_alloc_first || do_alloc_cont;
            wire [SLOT_BITS+3-1:0] slot_table_waddr = do_alloc_first ?
                {alloc_slot, 3'd0} : {alloc_owner_slot, alloc_idx};

            // 9-bit pair index across the 0..8960 B logical frame: top 3 bits are 2 KiB sub-page (0..4),
            // bottom 6 bits are intra-page row-pair (0..63). Carry cleanly crosses page boundary!
            wire [8:0] odd_pair9 = read_addr[13:5];
            wire [8:0] even_pair9 = read_addr[13:5] + {8'd0, read_addr[4]};
            assign even_intra_pair = even_pair9[5:0];

            (* ram_style = "distributed" *) reg [PAGE_BITS-1:0] page_tab_odd[0:SLOTS*8-1];
            (* ram_style = "distributed" *) reg [PAGE_BITS-1:0] page_tab_even[0:SLOTS*8-1];
            (* ram_style = "distributed" *) reg [PAGE_BITS-1:0] page_tab_free[0:SLOTS*8-1];

            initial begin
                for (integer idx = 0; idx < SLOTS; idx = idx + 1) slot_npages[idx] = 3'd0;
                for (integer idx = 0; idx < SLOTS * 8; idx = idx + 1) begin
                    page_tab_odd[idx] = {PAGE_BITS{1'b0}};
                    page_tab_even[idx] = {PAGE_BITS{1'b0}};
                    page_tab_free[idx] = {PAGE_BITS{1'b0}};
                end
            end

            always @(posedge clk) begin
                if (slot_table_we) begin
                    page_tab_odd[slot_table_waddr] <= next_free_page;
                    page_tab_even[slot_table_waddr] <= next_free_page;
                    page_tab_free[slot_table_waddr] <= next_free_page;
                end
            end

            assign odd_phys_page = page_tab_odd[{read_slot, odd_pair9[8:6]}];
            assign even_phys_page = page_tab_even[{read_slot, even_pair9[8:6]}];
            assign wr_phys_page = active_wr_pages[write_addr[13:11]];

            wire do_free_step = (free_left != 3'd0);
            wire [PAGE_BITS-1:0] freed_phys_page = page_tab_free[{free_owner_slot, free_idx}];
            wire alloc_p0 = slot_table_we && !use_pool1;
            wire alloc_p1 = slot_table_we &&  use_pool1;
            wire free_p0  = do_free_step && !freed_phys_page[7];
            wire free_p1  = do_free_step &&  freed_phys_page[7];

            always @(posedge clk) begin
                if (rst || clear_all) begin
                    page_used_0 <= 128'd0;
                    page_used_1 <= {1'b1, 127'd0}; // Reserve physical page 255 -> exact 255 usable pages (51 x 5 Jumbo)
                    free_pages_0 <= 8'd128;
                    free_pages_1 <= 8'd127;
                    free_pages   <= USABLE_PAGES[7:0];
                    prefer_pool1_q <= 1'b0;
                    alloc_owner_slot <= {SLOT_BITS{1'b0}};
                    alloc_idx <= 3'd0;
                    alloc_left <= 3'd0;
                    free_owner_slot <= {SLOT_BITS{1'b0}};
                    free_idx <= 3'd0;
                    free_left <= 3'd0;
                    for (integer k = 0; k < 8; k = k + 1) active_wr_pages[k] <= {PAGE_BITS{1'b0}};
                end else begin
                    if (alloc_req) begin
                        slot_npages[alloc_slot] <= alloc_req_pages;
                        alloc_owner_slot <= alloc_slot;
                        if (alloc_req_pages != 3'd0) begin
                            if (use_pool1) page_used_1[fff_1] <= 1'b1;
                            else           page_used_0[fff_0] <= 1'b1;
                            active_wr_pages[0] <= next_free_page;
                            alloc_idx <= 3'd1;
                            alloc_left <= alloc_req_pages - 3'd1;
                        end else begin
                            alloc_idx <= 3'd0;
                            alloc_left <= 3'd0;
                        end
                    end else if (do_alloc_cont) begin
                        if (use_pool1) page_used_1[fff_1] <= 1'b1;
                        else           page_used_0[fff_0] <= 1'b1;
                        active_wr_pages[alloc_idx] <= next_free_page;
                        alloc_idx <= alloc_idx + 3'd1;
                        alloc_left <= alloc_left - 3'd1;
                    end

                    if (do_free_step) begin
                        if (freed_phys_page[7]) page_used_1[freed_phys_page[6:0]] <= 1'b0;
                        else                    page_used_0[freed_phys_page[6:0]] <= 1'b0;
                        free_idx <= free_idx + 3'd1;
                        free_left <= free_left - 3'd1;
                    end else if (retire_req && (slot_npages[retire_slot] != 3'd0)) begin
                        free_owner_slot <= retire_slot;
                        free_idx <= 3'd0;
                        free_left <= slot_npages[retire_slot];
                        slot_npages[retire_slot] <= 3'd0;
                    end

                    case ({alloc_p0, free_p0})
                        2'b10: free_pages_0 <= free_pages_0 - 8'd1;
                        2'b01: free_pages_0 <= free_pages_0 + 8'd1;
                        default: free_pages_0 <= free_pages_0;
                    endcase
                    case ({alloc_p1, free_p1})
                        2'b10: free_pages_1 <= free_pages_1 - 8'd1;
                        2'b01: free_pages_1 <= free_pages_1 + 8'd1;
                        default: free_pages_1 <= free_pages_1;
                    endcase
                    case ({slot_table_we, do_free_step})
                        2'b10: free_pages <= free_pages - 8'd1;
                        2'b01: free_pages <= free_pages + 8'd1;
                        default: free_pages <= free_pages;
                    endcase

                    // Ping-pong load balance between Pool 0 and Pool 1
                    if (slot_table_we)
                        prefer_pool1_q <= !use_pool1;
                    else
                        prefer_pool1_q <= (free_pages_1 > free_pages_0);
                end
            end
        end
    endgenerate

    wire [143:0] packed_write;
    wire [127:0] row_data[0:1];
    reg [4:0] read_offset_s1, read_offset_s2;
    always @(posedge clk) begin
        read_offset_s1 <= read_addr[4:0];
        read_offset_s2 <= read_offset_s1;
    end

    generate
        for (genvar lane = 0; lane < 16; lane = lane + 1) begin : pack_data
            assign packed_write[lane*9 +: 9] = {1'b0, write_data[lane*8 +: 8]};
        end
        for (genvar bank = 0; bank < 2; bank = bank + 1) begin : row_bank
            wire [BANK_ADDR_BITS-1:0] wr_index = {wr_phys_page, wr_intra_pair};
            wire [BANK_ADDR_BITS-1:0] rd_index = (bank == 0) ?
                {even_phys_page, even_intra_pair} : {odd_phys_page, odd_intra_pair};
            wire [143:0] raw_row;

            xpm_memory_sdpram #(
                .ADDR_WIDTH_A(BANK_ADDR_BITS), .ADDR_WIDTH_B(BANK_ADDR_BITS),
                .AUTO_SLEEP_TIME(0), .BYTE_WRITE_WIDTH_A(9), .CLOCKING_MODE("common_clock"),
                .ECC_MODE("no_ecc"), .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
                .MEMORY_OPTIMIZATION("true"), .MEMORY_PRIMITIVE("ultra"),
                .MEMORY_SIZE(BANK_WORDS * 144),
                .MESSAGE_CONTROL(0), .READ_DATA_WIDTH_B(144), .READ_LATENCY_B(2),
                .READ_RESET_VALUE_B("0"), .RST_MODE_B("SYNC"), .SIM_ASSERT_CHK(1),
                .USE_EMBEDDED_CONSTRAINT(0), .USE_MEM_INIT(0), .WAKEUP_TIME("disable_sleep"),
                .WRITE_DATA_WIDTH_A(144), .WRITE_MODE_B("read_first")
            ) storage (
                .clka(clk), .clkb(clk),
                .ena(write_en && (write_addr[4] == bank[0])), .enb(1'b1),
                .wea(write_keep), .addra(wr_index), .addrb(rd_index),
                .dina(packed_write), .doutb(raw_row),
                .regceb(1'b1), .rstb(1'b0), .sleep(1'b0),
                .injectdbiterra(1'b0), .injectsbiterra(1'b0), .dbiterrb(), .sbiterrb()
            );

            for (genvar lane = 0; lane < 16; lane = lane + 1) begin : unpack_data
                assign row_data[bank][lane*8 +: 8] = raw_row[lane*9 +: 8];
            end
        end
    endgenerate

    wire [255:0] ordered = read_offset_s2[4] ? {row_data[0], row_data[1]} : {row_data[1], row_data[0]};
    wire [255:0] shifted = ordered >> {read_offset_s2[3:0], 3'b000};
    assign read_data = shifted[127:0];
endmodule
