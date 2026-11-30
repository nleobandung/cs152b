`timescale 1ns / 1ps

// Scanner for the Digilent Pmod KYPD (4x4 hex keypad).
//
//   1 2 3 A        col[0..3] = COL1..COL4 (FPGA outputs)
//   4 5 6 B        row[0..3] = ROW1..ROW4 (FPGA inputs, pulled up)
//   7 8 9 C
//   0 F E D
//
// One column at a time is pulled low (the others float, so two keys pressed
// in one row can never short two driven outputs); a pressed key pulls its
// row low. Each column is held for COL_CLKS so the lines settle, then the rows
// are sampled. A full 4-column scan has to read the same for DEB_SCANS scans
// in a row before it counts (debounce). Each newly pressed key produces one
// key_valid pulse with its value in key_code (0-F); if several go down
// together they come out on successive cycles.
module kypd #(
    parameter COL_CLKS  = 100_000,      // 1 ms per column at 100 MHz
    parameter DEB_SCANS = 4             // 4 scans x 4 ms = 16 ms debounce
)(
    input  wire       clk,
    input  wire       rst,
    output wire [3:0] col,
    input  wire [3:0] row,
    output reg        key_valid,
    output reg  [3:0] key_code
);
    reg [$clog2(COL_CLKS+1)-1:0] cnt = 0;
    reg [1:0]  sel = 0;                 // column being driven
    reg [3:0]  row_m = 4'hF, row_s = 4'hF;
    reg [15:0] raw = 0, scan = 0;       // bit 4*col + row: key down
    reg [15:0] keys = 0;                // debounced
    reg [15:0] todo = 0;                // new presses not reported yet
    reg [$clog2(DEB_SCANS+1)-1:0] same = 0;

    genvar i;
    generate for (i = 0; i < 4; i = i + 1) begin : g_col
        assign col[i] = (sel == i) ? 1'b0 : 1'bz;
    end endgenerate

    // Key value at bit 4*col + row
    function [3:0] code(input [3:0] idx);
        case (idx)
            4'd0:  code = 4'h1;  4'd1:  code = 4'h4;  4'd2:  code = 4'h7;  4'd3:  code = 4'h0;
            4'd4:  code = 4'h2;  4'd5:  code = 4'h5;  4'd6:  code = 4'h8;  4'd7:  code = 4'hF;
            4'd8:  code = 4'h3;  4'd9:  code = 4'h6;  4'd10: code = 4'h9;  4'd11: code = 4'hE;
            4'd12: code = 4'hA;  4'd13: code = 4'hB;  4'd14: code = 4'hC;  default: code = 4'hD;
        endcase
    endfunction

    // Lowest set bit of todo
    reg [3:0] first;
    integer k;
    always @* begin
        first = 0;
        for (k = 15; k >= 0; k = k - 1)
            if (todo[k]) first = k;
    end

    always @(posedge clk) begin
        row_m     <= row;
        row_s     <= row_m;
        key_valid <= 1'b0;

        if (rst) begin
            cnt  <= 0;
            sel  <= 0;
            keys <= 0;
            todo <= 0;
            same <= 0;
        end else begin
            if (cnt == COL_CLKS - 1) begin
                cnt <= 0;
                sel <= sel + 1'b1;
                // sample this column's rows (low = pressed)
                case (sel)
                    2'd0: scan[3:0]   = ~row_s;
                    2'd1: scan[7:4]   = ~row_s;
                    2'd2: scan[11:8]  = ~row_s;
                    2'd3: scan[15:12] = ~row_s;
                endcase
                if (sel == 2'd3) begin          // full scan done
                    if (scan != raw) begin
                        raw  <= scan;
                        same <= 0;
                    end else if (same != DEB_SCANS - 1) begin
                        same <= same + 1'b1;
                    end else begin
                        todo <= todo | (scan & ~keys);
                        keys <= scan;
                    end
                end
            end else begin
                cnt <= cnt + 1'b1;
            end

            if (todo != 0) begin
                key_valid <= 1'b1;
                key_code  <= code(first);
                todo[first] <= 1'b0;
            end
        end
    end
endmodule
