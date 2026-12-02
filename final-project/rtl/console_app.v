`timescale 1ns / 1ps

// The board side of the console: the port-23 console (the PC connects to us)
// and the chat client (we connect to the server). Both work the same way:
//
//   Sending   keypad keys (0-9, A-F) go into a draft of up to DRAFT_MAX
//             characters, shown on the display while it is being typed. btnL
//             deletes the last character; btnC sends the draft plus a newline
//             as one TCP segment. On the port-23 console a greeting line goes
//             out first.
//   Receiving text arrives a line at a time (up to LINE_MAX printable
//             characters; the rest of a longer line is dropped). Each
//             complete line is shown on the display: right-aligned if it
//             fits, else scrolling past one character every SCROLL_CLKS.
//   Client    with CLIENT = 1, whenever no connection is open, wait
//             RECONNECT_CLKS and ask ip_tcp to connect to the server.
//
// hold is high while a message (or the greeting) is being queued, so it
// leaves as one segment instead of a byte at a time. Key presses while not
// connected, or while a message is going out, are ignored.
module console_app #(
    parameter BTN_CLKS       = 1_000_000,       // button debounce: 10 ms at 100 MHz
    parameter DRAFT_MAX      = 16,
    parameter LINE_MAX       = 32,
    parameter SCROLL_CLKS    = 30_000_000,      // 0.3 s per scroll step
    parameter CLIENT         = 0,
    parameter RECONNECT_CLKS = 300_000_000      // 3 s between connection attempts
)(
    input  wire        clk,
    input  wire        rst,
    input  wire        conn,                // console connection established
    input  wire        client,              // ... and it is our client connection
    input  wire        tcp_idle,            // no connection open at all
    output wire        connect,             // to ip_tcp: open the client connection
    input  wire [7:0]  rx_data,             // console bytes received
    input  wire        rx_valid,
    input  wire        key_valid,
    input  wire [3:0]  key_code,
    input  wire        btn_send,            // btnC (raw)
    input  wire        btn_del,             // btnL (raw)
    output reg  [7:0]  tx_data,
    output reg         tx_valid,
    input  wire        tx_ready,
    output wire        hold,
    output wire        composing,           // the draft is not empty
    output reg  [31:0] disp                 // what the display shows
);
    localparam GREET_LEN = 110;
    localparam [8*GREET_LEN-1:0] GREET =
        "Hello from the Basys3! Type on the keypad, btnC sends, btnL deletes. Lines you type here show on the display.\n";

    localparam IDLE = 2'd0, GREETING = 2'd1, SENDING = 2'd2;
    reg [1:0] mode = IDLE;
    reg [6:0] gi = 0;                       // next greeting / draft byte to offer
    reg       conn_d = 0;

    reg [7:0] draft [0:DRAFT_MAX-1];
    reg [$clog2(DRAFT_MAX+1)-1:0] dlen = 0;

    assign hold      = (mode != IDLE);
    assign composing = (dlen != 0);

    // ---- Buttons: synchronise, debounce, rising edge ----
    wire send_press, del_press;
    debounce #(.CLKS(BTN_CLKS)) u_send(.clk(clk), .in(btn_send), .press(send_press));
    debounce #(.CLKS(BTN_CLKS)) u_del (.clk(clk), .in(btn_del),  .press(del_press));

    function [7:0] hex_char(input [3:0] v);
        hex_char = (v < 10) ? 8'h30 + v : 8'h37 + v;     // '0'-'9', 'A'-'F'
    endfunction

    function [7:0] greet_byte(input [6:0] i);
        greet_byte = GREET[8 * (GREET_LEN - 1 - i) +: 8];
    endfunction

    // ---- Received lines ----
    localparam LW = $clog2(LINE_MAX + 1);
    reg [8*LINE_MAX-1:0] line = 0, msg = 0;   // char i at [8*i +: 8]
    reg [LW-1:0]         llen = 0, mlen = 0;
    reg [LW:0]           pos = 0;             // scroll position: first char shown
    reg [31:0]           scnt = 0;

    wire printable = rx_data >= 8'h20 && rx_data < 8'h7F;
    wire eol       = rx_data == 8'h0A || rx_data == 8'h0D;

    always @(posedge clk) begin
        if (rst) begin
            llen <= 0;
            mlen <= 0;
        end else if (conn && !conn_d) begin           // new connection: blank
            llen <= 0;
            mlen <= 0;
        end else if (rx_valid) begin
            if (eol) begin
                if (llen != 0) begin
                    msg  <= line;
                    mlen <= llen;
                    llen <= 0;
                    pos  <= 0;
                    scnt <= 0;
                end
            end else if (printable && llen != LINE_MAX) begin
                line[8*llen +: 8] <= rx_data;
                llen <= llen + 1'b1;
            end
        end
        if (!(rx_valid && eol && llen != 0)) begin
            // scroll: the message, then 4 blanks, round and round
            if (scnt >= SCROLL_CLKS - 1) begin
                scnt <= 0;
                pos  <= (pos >= mlen + 3) ? 0 : pos + 1'b1;
            end else begin
                scnt <= scnt + 1'b1;
            end
        end
    end

    // Character i of the scrolling text: the message, then 4 blanks
    function [7:0] scroll_char(input [LW+1:0] i);
        scroll_char = (i < mlen) ? msg[8*i +: 8] : 8'h20;
    endfunction

    // Display: the draft (right-aligned) while composing, else the last line
    integer j;
    reg [LW+1:0] k;
    always @(posedge clk) begin
        for (j = 0; j < 4; j = j + 1) begin
            if (dlen != 0)
                disp[8*j +: 8] <= (dlen > j) ? draft[dlen - 1 - j] : 8'h20;
            else if (mlen <= 4)
                disp[8*j +: 8] <= (mlen > j) ? msg[8*(mlen - 1 - j) +: 8] : 8'h20;
            else begin
                k = pos + (3 - j);                       // digit j: char pos + 3 - j
                if (k >= mlen + 4) k = k - (mlen + 4);
                disp[8*j +: 8] <= scroll_char(k);
            end
        end
    end

    // ---- Client: (re)connect while nothing is open ----
    reg [31:0] rc_cnt = 0;
    always @(posedge clk)
        if (rst || !CLIENT || !tcp_idle) rc_cnt <= 0;
        else if (rc_cnt != RECONNECT_CLKS) rc_cnt <= rc_cnt + 1'b1;
    assign connect = CLIENT && tcp_idle && (rc_cnt == RECONNECT_CLKS);

    wire taken = tx_valid && tx_ready;
    wire free  = !tx_valid || taken;        // nothing on offer next cycle

    always @(posedge clk) begin
        conn_d <= conn;
        if (rst || !conn) begin
            mode     <= IDLE;
            dlen     <= 0;
            tx_valid <= 1'b0;
        end else if (!conn_d) begin                 // just connected: greet (port 23)
            mode     <= client ? IDLE : GREETING;
            gi       <= 0;
            tx_valid <= 1'b0;
        end else begin
            if (taken) tx_valid <= 1'b0;
            case (mode)
                GREETING: begin
                    if (free && gi != GREET_LEN) begin
                        tx_data  <= greet_byte(gi);
                        tx_valid <= 1'b1;
                        gi       <= gi + 1'b1;
                    end
                    if (taken && gi == GREET_LEN) mode <= IDLE;     // last byte gone
                end

                SENDING: begin                      // draft bytes, then '\n'
                    if (free && gi <= dlen) begin
                        tx_data  <= (gi == dlen) ? 8'h0A : draft[gi];
                        tx_valid <= 1'b1;
                        gi       <= gi + 1'b1;
                    end
                    if (taken && gi == dlen + 1) begin                // newline gone
                        mode <= IDLE;
                        dlen <= 0;
                    end
                end

                default: begin                      // composing
                    if (key_valid && dlen != DRAFT_MAX) begin
                        draft[dlen] <= hex_char(key_code);
                        dlen        <= dlen + 1'b1;
                    end else if (del_press && dlen != 0) begin
                        dlen <= dlen - 1'b1;
                    end else if (send_press && dlen != 0) begin
                        mode <= SENDING;
                        gi   <= 0;
                    end
                end
            endcase
        end
    end
endmodule

// Button: two-flop synchroniser, then the level must hold for CLKS cycles to
// count; press pulses for one cycle when the debounced level goes high.
module debounce #(
    parameter CLKS = 1_000_000
)(
    input  wire clk,
    input  wire in,
    output wire press
);
    reg m = 0, s = 0, level = 0, level_d = 0;
    reg [$clog2(CLKS+1)-1:0] cnt = 0;
    always @(posedge clk) begin
        m       <= in;
        s       <= m;
        level_d <= level;
        if (s == level)            cnt <= 0;
        else if (cnt == CLKS - 1)  begin cnt <= 0; level <= s; end
        else                       cnt <= cnt + 1'b1;
    end
    assign press = level && !level_d;
endmodule
