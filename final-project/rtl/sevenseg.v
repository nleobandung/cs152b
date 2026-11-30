`timescale 1ns / 1ps

// Basys3 four-digit seven-segment display showing four ASCII characters.
// chars[31:24] is the leftmost digit. Digits are lit one at a time, each for
// 2**(REFRESH_W-2) clocks (about 0.66 ms at 100 MHz), faster than the eye sees.
// Segments and anodes are active low. Characters with no sensible
// seven-segment shape show as a dash.
module sevenseg #(
    parameter REFRESH_W = 18
)(
    input  wire        clk,
    input  wire [31:0] chars,
    input  wire [3:0]  dots,        // decimal points, dots[3] = leftmost
    output reg  [6:0]  seg,         // {g, f, e, d, c, b, a}
    output reg         dp,
    output reg  [3:0]  an
);
    reg [REFRESH_W-1:0] cnt = 0;
    wire [1:0] digit = cnt[REFRESH_W-1:REFRESH_W-2];

    //    a
    //  f   b
    //    g
    //  e   c
    //    d
    // Bits {g,f,e,d,c,b,a}, 1 = lit
    function [6:0] glyph(input [7:0] c);
        case (c)
            "0": glyph = 7'b0111111;  "1": glyph = 7'b0000110;  "2": glyph = 7'b1011011;
            "3": glyph = 7'b1001111;  "4": glyph = 7'b1100110;  "5": glyph = 7'b1101101;
            "6": glyph = 7'b1111101;  "7": glyph = 7'b0000111;  "8": glyph = 7'b1111111;
            "9": glyph = 7'b1101111;
            "A", "a": glyph = 7'b1110111;  "B", "b": glyph = 7'b1111100;
            "C":      glyph = 7'b0111001;  "c":      glyph = 7'b1011000;
            "D", "d": glyph = 7'b1011110;  "E", "e": glyph = 7'b1111001;
            "F", "f": glyph = 7'b1110001;  "G", "g": glyph = 7'b0111101;
            "H":      glyph = 7'b1110110;  "h":      glyph = 7'b1110100;
            "I", "i": glyph = 7'b0000110;  "J", "j": glyph = 7'b0011110;
            "L", "l": glyph = 7'b0111000;  "N", "n": glyph = 7'b1010100;
            "O":      glyph = 7'b0111111;  "o":      glyph = 7'b1011100;
            "P", "p": glyph = 7'b1110011;  "Q", "q": glyph = 7'b1100111;
            "R", "r": glyph = 7'b1010000;  "S", "s": glyph = 7'b1101101;
            "T", "t": glyph = 7'b1111000;  "U":      glyph = 7'b0111110;
            "u":      glyph = 7'b0011100;  "Y", "y": glyph = 7'b1101110;
            " ":      glyph = 7'b0000000;  "_":      glyph = 7'b0001000;
            "=":      glyph = 7'b1001000;  "\"":     glyph = 7'b0100010;
            "'":      glyph = 7'b0000010;  "?":      glyph = 7'b1010011;
            default:  glyph = 7'b1000000;          // dash
        endcase
    endfunction

    reg [7:0] c;
    always @* begin
        case (digit)
            2'd0: c = chars[7:0];
            2'd1: c = chars[15:8];
            2'd2: c = chars[23:16];
            default: c = chars[31:24];
        endcase
    end

    always @(posedge clk) begin
        cnt <= cnt + 1'b1;
        seg <= ~glyph(c);
        dp  <= ~dots[digit];
        an  <= ~(4'b0001 << digit);
    end
endmodule
