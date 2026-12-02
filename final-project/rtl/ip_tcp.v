`timescale 1ns / 1ps

// IPv4 + ICMP echo + TCP server (RFC 791 / 792 / 793).
// Drop-in replacement for ip_icmp: same buffer ports, more status outputs.
//
// ICMP is handled exactly like ip_icmp: echo requests get echo replies.
//
// TCP: one connection at a time, server side only, on one of two ports:
//   TCP_PORT (7)       echo: every byte received is sent back.
//   CONSOLE_PORT (23)  console: bytes received are not echoed; they are passed
//                      to the app (app_rx_*), and bytes from the app
//                      (app_tx_*) are sent to the PC. 0 disables the console.
//
// Client: while no connection is open, app_connect opens one to
// SERVER_IP:SERVER_PORT (from local ports CLIENT_PORT and up). Once
// established it behaves exactly like a console connection.
//
//   App port  app_tx_data/valid/ready appends one byte to the send stream
//             (console connection only). While app_hold is high, queued app
//             bytes are not sent yet, so a multi-byte message goes out as one
//             segment instead of trickling out a byte at a time.
//             app_rx_data/valid streams out each accepted console segment's
//             payload, one byte per cycle, in order.
//
//   States    LISTEN -> SYN_RCVD -> ESTABLISHED -> CLOSE_WAIT -> LAST_ACK -> LISTEN
//             LISTEN -> SYN_SENT -> ESTABLISHED (client)
//             (the other side always closes first; we send what is left, then our FIN)
//   Send buffer   received bytes go straight into a 2**SB_W byte circular
//             buffer indexed by our own sequence number. Each byte stays there
//             until the PC ACKs its echo, so it can be retransmitted.
//   Flow control  the window we advertise is the free space in that buffer;
//             we never send past the window the PC advertises (no window
//             scaling: we don't send the option, so neither side uses it).
//   Retransmission  one timer. If anything is unacknowledged (or waiting for
//             the PC's window to open) for RTO_TICKS ms, go back to the oldest
//             unacknowledged byte and resend from there (go-back-N), doubling
//             the timeout each time. After MAX_RETRIES the connection is dropped.
//   RST       sent for segments that belong to no connection (wrong port,
//             stale connection). A RST from the PC closes the connection.
//   A new SYN replaces the current connection, so a PC that vanished without
//   closing can't lock the board up.
//
// Structure: one FSM, one thing at a time.
//   IDLE      pick work: timeout > something to send > a received packet.
//   READ ...  one pass over a received packet: parse IP + TCP/ICMP headers,
//             verify checksums, copy ICMP bodies into the TX buffer and TCP
//             payload into the send buffer (only committed if the segment is
//             accepted).
//   TCP_EVAL / TCP_APPLY   the RFC 793 segment rules, updating the connection.
//   O_SETUP .. COMMIT      build one outgoing packet: payload, header, checksums.
//
// Checksum conventions are the same as ip_icmp (32-bit ones' complement sums,
// folded twice; even byte offsets are the high half of a 16-bit word).
module ip_tcp #(
    parameter        ADDR_W      = 11,
    parameter [31:0] MY_IP       = 32'h0A00_0002,   // 10.0.0.2
    parameter [15:0] TCP_PORT    = 16'd7,           // echo
    parameter [15:0] CONSOLE_PORT = 16'd23,         // console (0 = none)
    parameter [31:0] SERVER_IP   = 32'h0A00_0001,   // client: where app_connect connects
    parameter [15:0] SERVER_PORT = 16'd5023,
    parameter [15:0] CLIENT_PORT = 16'd49152,       // first local port for client connections
    parameter        SB_W        = 11,              // send buffer: 2**SB_W bytes
    parameter        SEND_MSS    = 536,             // largest segment we send
    parameter [15:0] RECV_MSS    = 16'd1460,        // advertised in SYN-ACK (1500 MTU)
    parameter        TICK_CLKS   = 100_000,         // timer tick: 1 ms at 100 MHz
    parameter        RTO_TICKS   = 1000,            // first retransmission timeout
    parameter        MAX_RETRIES = 6,
    parameter        FIXED_ISS   = 0,               // 1: deterministic ISS for simulation
    parameter [31:0] ISS_VALUE   = 32'h0
)(
    input  wire              clk,
    input  wire              rst,

    // RX buffer read side
    input  wire              rx_valid,
    input  wire [ADDR_W-1:0] rx_len,
    output wire [ADDR_W-1:0] rx_addr,
    input  wire [7:0]        rx_data,       // mem[rx_addr], one cycle later
    output wire              rx_release,

    // TX buffer write side
    input  wire              tx_wr_ready,
    output reg               tx_wr_en,
    output reg  [ADDR_W-1:0] tx_wr_addr,
    output reg  [7:0]        tx_wr_data,
    output wire              tx_commit,
    output wire [ADDR_W-1:0] tx_len,

    // Status pulses (one cycle each)
    output reg               replied,       // ICMP echo reply queued
    output reg               drop_bad_ip,   // malformed / bad checksum / options / fragment
    output reg               drop_not_me,   // destination is not MY_IP
    output reg               drop_proto,    // neither ICMP nor TCP
    output reg               drop_icmp,     // not an echo request, or bad ICMP checksum
    output reg               drop_tcp,      // bad TCP header or checksum
    output reg               tcp_sent,      // TCP segment queued (any kind)
    output reg               tcp_retx,      // retransmission timeout fired
    output reg               tcp_rst_sent,  // RST queued
    output wire [2:0]        tcp_state,

    // Console application
    output wire              app_conn,      // console connection established
    output wire              app_client,    // ... and it is our client connection
    input  wire              app_connect,   // open a client connection (when none is open)
    input  wire [7:0]        app_tx_data,   // byte to send to the PC
    input  wire              app_tx_valid,
    output wire              app_tx_ready,  // byte taken this cycle when valid && ready
    input  wire              app_hold,      // don't send queued app bytes yet
    output reg  [7:0]        app_rx_data,   // console bytes received, in order
    output reg               app_rx_valid
);
    // ---------------- FSM states ----------------
    localparam IDLE      = 5'd0,
               READ      = 5'd1,
               DRAIN     = 5'd2,
               PSEUDO    = 5'd3,
               FOLD1     = 5'd4,
               FOLD2     = 5'd5,
               CHECK     = 5'd6,
               TCP_EVAL  = 5'd7,
               TCP_APPLY = 5'd8,
               RELEASE   = 5'd9,
               SETTLE    = 5'd10,
               O_SETUP   = 5'd11,
               O_PAY     = 5'd12,
               O_DRAIN   = 5'd13,
               HDR       = 5'd14,
               HFOLD1    = 5'd15,
               HFOLD2    = 5'd16,
               CSUM      = 5'd17,
               COMMIT    = 5'd18,
               DROP      = 5'd19,
               RXOUT     = 5'd20,
               RXDRAIN   = 5'd21;

    // ---------------- TCP connection states ----------------
    localparam T_LISTEN = 3'd0,
               T_SYNRCV = 3'd1,
               T_EST    = 3'd2,
               T_CLWAIT = 3'd3,
               T_LASTAK = 3'd4,
               T_SYNSNT = 3'd5;

    // TCP flag bits
    localparam F_FIN = 0, F_SYN = 1, F_RST = 2, F_PSH = 3, F_ACK = 4;

    localparam MIN_LEN = 28;                    // IP header + ICMP header
    localparam SB_SIZE = 1 << SB_W;
    localparam [SB_W:0] SB_SIZE_V = SB_SIZE;

    reg [4:0]        state = IDLE;
    reg [ADDR_W-1:0] ridx  = 0;
    reg [5:0]        widx  = 0;

    // Read pipeline: address issued last cycle, byte arrives now
    reg              pend  = 0;
    reg [ADDR_W-1:0] paddr = 0;
    reg              opend = 0;             // same, for the send buffer
    reg [ADDR_W-1:0] opaddr = 0;

    // ---------------- Parsed request fields ----------------
    reg [7:0]  ver_ihl;
    reg [15:0] tot_len, ident, flags_frag;
    reg [7:0]  proto, icmp_type, icmp_code;
    reg [31:0] src_ip, dst_ip;
    reg [15:0] t_sport, t_dport, t_wnd;
    reg [31:0] t_seq, t_ack;
    reg [3:0]  t_doff;
    reg [7:0]  t_flags;

    // ---------------- Ones' complement sums ----------------
    reg [31:0] ip_sum;      // received IP header
    reg [31:0] l4_sum;      // received ICMP message / TCP segment (+ pseudo-header)
    reg [31:0] rep_sum;     // ICMP reply body (type 0, checksum 0)
    reg [31:0] hdr_sum;     // outgoing IP header
    reg [31:0] out_sum;     // outgoing ICMP / TCP checksum

    function [31:0] word_part(input lsb, input [7:0] b);
        word_part = lsb ? {24'b0, b} : {16'b0, b, 8'b0};
    endfunction

    function [31:0] fold(input [31:0] s);
        fold = {16'b0, s[15:0]} + {16'b0, s[31:16]};
    endfunction

    // ---------------- Connection ----------------
    reg [2:0]  tstate = T_LISTEN;
    reg [15:0] c_port = TCP_PORT;   // our port for this connection
    reg        c_echo = 1'b1;       // echo connection (else console)
    reg        c_client = 1'b0;     // we opened it
    reg [15:0] lport = CLIENT_PORT; // next local port for a client connection
    reg        apend = 0;           // RXOUT read pipeline
    reg [31:0] r_ip;                // remote address / port
    reg [15:0] r_port;
    reg [31:0] iss;                 // our initial sequence number
    reg [31:0] snd_una;             // oldest unacknowledged sequence number
    reg [31:0] snd_nxt;             // next sequence number to send
    reg [31:0] snd_max;             // highest sequence number sent so far
    reg [31:0] buf_end;             // end of the data in the send buffer
    reg [15:0] snd_wnd;             // PC's advertised window
    reg [31:0] rcv_nxt;             // next byte we expect from the PC
    reg        ack_pending = 0;     // must send an ACK even if there is no data
    reg        force_probe = 0;     // after a timeout: may send 1 byte into a zero window
    reg [15:0] ip_id = 0;           // IP ID for packets we originate

    // Pending RST (for a segment that matches no connection)
    reg        rst_pending = 0;
    reg [31:0] rst_ip, rst_seq, rst_ack;
    reg [15:0] rst_sport, rst_dport;
    reg [7:0]  rst_flags;

    // ISS: a free-running counter (RFC 793 suggests a 4 us clock; 10 ns is fine)
    // (FIXED_ISS: ISS_VALUE, then + 0x01000000 for each new connection)
    reg [31:0] iss_ctr = ISS_VALUE;
    reg        new_conn = 0;
    always @(posedge clk)
        if (FIXED_ISS == 0) iss_ctr <= iss_ctr + 1'b1;
        else if (new_conn)  iss_ctr <= iss_ctr + 32'h0100_0000;

    // Retransmission timer
    reg [$clog2(TICK_CLKS+1)-1:0] tick_cnt = 0;
    reg        tick = 0;
    reg [31:0] rto_ticks = 0;
    reg [3:0]  retries = 0;
    reg        rto_fire = 0;

    // ---------------- Send buffer (block RAM) ----------------
    reg [7:0]      sb [0:SB_SIZE-1];
    reg            sb_we = 0;
    reg [SB_W-1:0] sb_waddr;
    reg [7:0]      sb_wdata;
    reg [7:0]      sb_rdata;
    reg [ADDR_W-1:0] oidx = 0;          // payload byte index while sending
    reg [31:0]     o_seq;
    wire [SB_W-1:0] sb_raddr = o_seq[SB_W-1:0] + oidx[SB_W-1:0];

    always @(posedge clk) begin
        if (sb_we) sb[sb_waddr] <= sb_wdata;
        sb_rdata <= sb[sb_raddr];
    end

    // ---------------- What would we send next? (registered every cycle) ----------------
    // The FSM passes through SETTLE after changing connection state, so these
    // are always up to date when IDLE looks at them.
    wire        data_state = (tstate == T_EST) || (tstate == T_CLWAIT) || (tstate == T_LASTAK);
    wire        closing    = (tstate == T_CLWAIT) || (tstate == T_LASTAK);
    wire        syn_state  = (tstate == T_SYNRCV) || (tstate == T_SYNSNT);
    wire        fin_sent   = closing && (snd_nxt == buf_end + 1'b1);
    wire [31:0] unsent     = buf_end - snd_nxt;
    wire [31:0] in_buf     = buf_end - snd_una;
    wire [31:0] wnd_left   = snd_una + {16'b0, snd_wnd} - snd_nxt;     // < 0: window shrank

    reg  [ADDR_W-1:0] cand_plen = 0;    // payload bytes for the next segment
    reg               cand_fin  = 0;    // next segment carries our FIN
    reg               cand_synack = 0;  // next segment is our SYN (SYN-ACK, or SYN as client)
    reg               cand_want = 0;    // there is a segment to send
    reg  [SB_W:0]     cand_free = SB_SIZE_V;   // free send-buffer bytes = our window
    reg               cand_unsent = 0;  // data waiting (for the timer)

    reg [16:0] c_avail, c_wnd, c_len;
    always @(posedge clk) begin
        c_avail = (data_state && !fin_sent && !(app_hold && !c_echo)) ? unsent[16:0] : 17'd0;
        c_wnd   = wnd_left[31] ? 17'd0 : wnd_left[16:0];
        if (c_wnd == 0 && force_probe && snd_nxt == snd_una) c_wnd = 17'd1;
        c_len   = c_avail;
        if (c_len > SEND_MSS) c_len = SEND_MSS;
        if (c_len > c_wnd)    c_len = c_wnd;

        cand_plen   <= c_len[ADDR_W-1:0];
        cand_fin    <= closing && !fin_sent && (c_len == c_avail);
        cand_synack <= syn_state && (snd_nxt == iss);
        cand_want   <= (tstate != T_LISTEN) &&
                       ((syn_state && (snd_nxt == iss)) || c_len != 0 ||
                        (closing && !fin_sent && (c_len == c_avail)) || ack_pending);
        cand_free   <= data_state ? SB_SIZE_V - in_buf[SB_W:0] : SB_SIZE_V;
        cand_unsent <= c_avail != 0;
    end

    // Window we advertise: echo data waits in the send buffer; console data doesn't
    wire [SB_W:0] rx_free = c_echo ? cand_free : SB_SIZE_V;

    // App bytes go into the send buffer from IDLE only (nothing else touches
    // buf_end or the buffer's write port then), at most every other cycle so
    // cand_free is up to date each time.
    reg  app_wr_d = 0;
    assign app_conn     = (tstate == T_EST) && !c_echo;
    assign app_client   = c_client;
    assign app_tx_ready = app_conn && (state == IDLE) && !app_wr_d && (cand_free != 0);
    wire   app_wr       = app_tx_valid && app_tx_ready;

    // Something is waiting on the PC: unacked data/SYN/FIN, or data the window holds back
    wire outstanding = (tstate != T_LISTEN) && ((snd_nxt != snd_una) || cand_unsent);

    // ---------------- Outgoing packet description ----------------
    reg [7:0]        o_proto;           // 1 = ICMP reply, 6 = TCP
    reg [15:0]       o_ident;
    reg [7:0]        o_ff_hi;           // IP flags (DF)
    reg [31:0]       o_dst;
    reg [15:0]       o_totlen;
    reg [5:0]        o_hlen;            // IP + TCP header bytes (20 for ICMP)
    reg [15:0]       o_sport, o_dport, o_win;
    reg [31:0]       o_ack;
    reg [7:0]        o_tflags;
    reg              o_syn, o_fin, o_rst;
    reg [ADDR_W-1:0] o_plen;
    wire [31:0]      o_end = o_seq + o_plen + o_syn + o_fin;
    wire [31:0]      max_d = snd_max - o_end;
    wire             snd_max_ahead = !max_d[31] && max_d != 0;   // snd_max > o_end

    // Outgoing header byte i: IP header (0-19), then TCP header (20-39, +MSS option)
    function [7:0] hdr_byte(input [5:0] i);
        case (i)
            6'd0:  hdr_byte = 8'h45;
            6'd1:  hdr_byte = 8'h00;
            6'd2:  hdr_byte = o_totlen[15:8];
            6'd3:  hdr_byte = o_totlen[7:0];
            6'd4:  hdr_byte = o_ident[15:8];
            6'd5:  hdr_byte = o_ident[7:0];
            6'd6:  hdr_byte = o_ff_hi;
            6'd8:  hdr_byte = 8'd64;                // TTL
            6'd9:  hdr_byte = o_proto;
            6'd12: hdr_byte = MY_IP[31:24];
            6'd13: hdr_byte = MY_IP[23:16];
            6'd14: hdr_byte = MY_IP[15:8];
            6'd15: hdr_byte = MY_IP[7:0];
            6'd16: hdr_byte = o_dst[31:24];
            6'd17: hdr_byte = o_dst[23:16];
            6'd18: hdr_byte = o_dst[15:8];
            6'd19: hdr_byte = o_dst[7:0];
            6'd20: hdr_byte = o_sport[15:8];
            6'd21: hdr_byte = o_sport[7:0];
            6'd22: hdr_byte = o_dport[15:8];
            6'd23: hdr_byte = o_dport[7:0];
            6'd24: hdr_byte = o_seq[31:24];
            6'd25: hdr_byte = o_seq[23:16];
            6'd26: hdr_byte = o_seq[15:8];
            6'd27: hdr_byte = o_seq[7:0];
            6'd28: hdr_byte = o_ack[31:24];
            6'd29: hdr_byte = o_ack[23:16];
            6'd30: hdr_byte = o_ack[15:8];
            6'd31: hdr_byte = o_ack[7:0];
            6'd32: hdr_byte = o_syn ? 8'h60 : 8'h50;  // data offset: 24 or 20 bytes
            6'd33: hdr_byte = o_tflags;
            6'd34: hdr_byte = o_win[15:8];
            6'd35: hdr_byte = o_win[7:0];
            6'd40: hdr_byte = 8'h02;                // MSS option (SYN-ACK only)
            6'd41: hdr_byte = 8'h04;
            6'd42: hdr_byte = RECV_MSS[15:8];
            6'd43: hdr_byte = RECV_MSS[7:0];
            default: hdr_byte = 8'h00;              // 7, 10, 11, 36-39: zero / checksums
        endcase
    endfunction

    // ---------------- Received packet checks ----------------
    wire [ADDR_W+1:0] t_hlen   = {t_doff, 2'b00} + 6'd20;    // IP + TCP header length
    wire [ADDR_W-1:0] pay_off  = t_hlen[ADDR_W-1:0];

    wire ip_ok    = (ver_ihl == 8'h45)
                 && (tot_len == {{(16-ADDR_W){1'b0}}, rx_len})
                 && (ip_sum[15:0] == 16'hFFFF)
                 && (flags_frag[13:0] == 14'd0);
    wire me_ok    = (dst_ip == MY_IP);
    wire icmp_ok  = (icmp_type == 8'd8) && (icmp_code == 8'd0)
                 && (l4_sum[15:0] == 16'hFFFF);
    wire tcp_ok   = (t_doff >= 4'd5)
                 && ({{(16-ADDR_W){1'b0}}, rx_len} >= {{(14-ADDR_W){1'b0}}, t_hlen})
                 && (l4_sum[15:0] == 16'hFFFF);

    // ---------------- TCP segment evaluation (TCP_EVAL registers these) ----------------
    reg              e_match, e_seq_ok, e_fits, e_ack_new, e_ack_dup, e_ack_far;
    reg              e_synack_ok, e_fin_acked, e_dup_syn, e_ack_below_nxt;
    reg [ADDR_W-1:0] e_plen;
    reg [31:0]       e_seg_end;

    wire f_fin = t_flags[F_FIN], f_syn = t_flags[F_SYN], f_rst = t_flags[F_RST], f_ack = t_flags[F_ACK];
    wire [31:0] ack_d1 = t_ack - snd_una;
    wire [31:0] ack_d2 = snd_max - snd_una;
    wire [31:0] ack_nxt_d = t_ack - snd_nxt;
    wire [ADDR_W-1:0] plen_now = rx_len - pay_off;

    // Decisions used by TCP_APPLY
    wire est_after  = (tstate == T_EST) || (tstate == T_SYNRCV);   // SYN_RCVD + good ACK -> EST
    wire accept     = est_after && e_plen != 0 && e_seq_ok && e_fits;
    wire fin_ok     = est_after && f_fin && e_seq_ok && (e_plen == 0 || e_fits);
    wire [31:0] iss_new = iss_ctr;
    wire listen_port = (t_dport == TCP_PORT) || (CONSOLE_PORT != 0 && t_dport == CONSOLE_PORT);

    assign tcp_state  = tstate;
    assign rx_addr    = ridx;
    assign tx_len     = o_totlen[ADDR_W-1:0];
    assign tx_commit  = (state == COMMIT) && !tx_wr_en;
    assign rx_release = (tx_commit && o_proto == 8'd1) || (state == DROP) || (state == RELEASE);

    wire [7:0] b = rx_data;
    wire [ADDR_W-1:0] pay_i = paddr - pay_off;

    always @(posedge clk) begin
        tx_wr_en     <= 1'b0;
        sb_we        <= 1'b0;
        pend         <= 1'b0;
        opend        <= 1'b0;
        replied      <= 1'b0;
        drop_bad_ip  <= 1'b0;
        drop_not_me  <= 1'b0;
        drop_proto   <= 1'b0;
        drop_icmp    <= 1'b0;
        drop_tcp     <= 1'b0;
        tcp_sent     <= 1'b0;
        tcp_retx     <= 1'b0;
        tcp_rst_sent <= 1'b0;
        new_conn     <= 1'b0;
        apend        <= 1'b0;
        app_rx_valid <= apend;
        app_rx_data  <= rx_data;
        app_wr_d     <= app_wr;

        // ---------- Retransmission timer ----------
        tick <= 1'b0;
        if (tick_cnt == TICK_CLKS - 1) begin tick_cnt <= 0; tick <= 1'b1; end
        else                                 tick_cnt <= tick_cnt + 1'b1;

        if (!outstanding) begin
            rto_ticks <= 0;
            rto_fire  <= 1'b0;
        end else if (tick && !rto_fire) begin
            rto_ticks <= rto_ticks + 1'b1;
            if (rto_ticks + 1'b1 >= (RTO_TICKS << retries)) rto_fire <= 1'b1;
        end

        if (rst) begin
            state       <= IDLE;
            ridx        <= 0;
            tstate      <= T_LISTEN;
            ack_pending <= 1'b0;
            rst_pending <= 1'b0;
            force_probe <= 1'b0;
            retries     <= 0;
            rto_ticks   <= 0;
            rto_fire    <= 1'b0;
            ip_id       <= 0;
        end else begin
            // ---------- Received byte processing (READ pipeline stage 2) ----------
            if (pend) begin
                if (paddr < 20) begin
                    ip_sum <= ip_sum + word_part(paddr[0], b);
                    case (paddr[4:0])
                        5'd0:  ver_ihl          <= b;
                        5'd2:  tot_len[15:8]    <= b;
                        5'd3:  tot_len[7:0]     <= b;
                        5'd4:  ident[15:8]      <= b;
                        5'd5:  ident[7:0]       <= b;
                        5'd6:  flags_frag[15:8] <= b;
                        5'd7:  flags_frag[7:0]  <= b;
                        5'd9:  proto            <= b;
                        5'd12: src_ip[31:24]    <= b;
                        5'd13: src_ip[23:16]    <= b;
                        5'd14: src_ip[15:8]     <= b;
                        5'd15: src_ip[7:0]      <= b;
                        5'd16: dst_ip[31:24]    <= b;
                        5'd17: dst_ip[23:16]    <= b;
                        5'd18: dst_ip[15:8]     <= b;
                        5'd19: dst_ip[7:0]      <= b;
                        default: ;
                    endcase
                end else begin
                    l4_sum <= l4_sum + word_part(paddr[0], b);

                    // TCP header fields (harmless for ICMP)
                    case (paddr)
                        20: t_sport[15:8] <= b;
                        21: t_sport[7:0]  <= b;
                        22: t_dport[15:8] <= b;
                        23: t_dport[7:0]  <= b;
                        24: t_seq[31:24]  <= b;
                        25: t_seq[23:16]  <= b;
                        26: t_seq[15:8]   <= b;
                        27: t_seq[7:0]    <= b;
                        28: t_ack[31:24]  <= b;
                        29: t_ack[23:16]  <= b;
                        30: t_ack[15:8]   <= b;
                        31: t_ack[7:0]    <= b;
                        32: t_doff        <= b[7:4];
                        33: t_flags       <= b;
                        34: t_wnd[15:8]   <= b;
                        35: t_wnd[7:0]    <= b;
                        default: ;
                    endcase

                    // TCP payload -> send buffer, just past the data already there.
                    // Only bytes that fit in the free space are written, so this
                    // never touches unacknowledged data; buf_end only moves if
                    // TCP_APPLY accepts the segment.
                    if (proto == 8'd6 && paddr > 8'd33 && paddr >= pay_off
                        && c_echo && {1'b0, pay_i} < cand_free) begin
                        sb_we    <= 1'b1;
                        sb_waddr <= buf_end[SB_W-1:0] + pay_i[SB_W-1:0];
                        sb_wdata <= b;
                    end

                    // ICMP: copy into the reply, type 8 -> 0, checksum -> 0 for now
                    tx_wr_en   <= 1'b1;
                    tx_wr_addr <= paddr;
                    if (paddr == 20) begin
                        icmp_type  <= b;
                        tx_wr_data <= 8'h00;
                    end else if (paddr == 22 || paddr == 23) begin
                        tx_wr_data <= 8'h00;
                    end else begin
                        if (paddr == 21) icmp_code <= b;
                        tx_wr_data <= b;
                        rep_sum    <= rep_sum + word_part(paddr[0], b);
                    end
                end
            end

            // ---------- Control ----------
            case (state)
                IDLE: begin
                    if (app_wr) begin                   // app byte -> end of the send stream
                        sb_we    <= 1'b1;
                        sb_waddr <= buf_end[SB_W-1:0];
                        sb_wdata <= app_tx_data;
                        buf_end  <= buf_end + 1'b1;
                    end
                    if (rto_fire) begin
                        // Retransmission timeout: go back to the oldest unacked byte
                        tcp_retx  <= 1'b1;
                        rto_fire  <= 1'b0;
                        rto_ticks <= 0;
                        if (retries == MAX_RETRIES) begin
                            tstate      <= T_LISTEN;        // give up on this connection
                            ack_pending <= 1'b0;
                            retries     <= 0;
                        end else begin
                            retries     <= retries + 1'b1;
                            snd_nxt     <= snd_una;
                            force_probe <= 1'b1;
                        end
                        state <= SETTLE;
                    end else if (app_connect && tstate == T_LISTEN && SERVER_IP != 0) begin
                        // Open a client connection; the SYN goes out next
                        tstate      <= T_SYNSNT;
                        c_port      <= lport;
                        c_echo      <= 1'b0;
                        c_client    <= 1'b1;
                        lport       <= (lport == 16'hFFFF) ? CLIENT_PORT : lport + 1'b1;
                        r_ip        <= SERVER_IP;
                        r_port      <= SERVER_PORT;
                        rcv_nxt     <= 0;
                        iss         <= iss_new;
                        snd_una     <= iss_new;
                        snd_nxt     <= iss_new;
                        snd_max     <= iss_new;
                        new_conn    <= 1'b1;
                        buf_end     <= iss_new + 1'b1;
                        snd_wnd     <= 0;
                        ack_pending <= 1'b0;
                        force_probe <= 1'b0;
                        retries     <= 0;
                        rto_ticks   <= 0;
                        rto_fire    <= 1'b0;
                        state       <= SETTLE;
                    end else if (tx_wr_ready && (rst_pending || cand_want)) begin
                        state <= O_SETUP;
                    end else if (rx_valid && tx_wr_ready) begin
                        if (rx_len < MIN_LEN) begin
                            drop_bad_ip <= 1'b1;
                            state       <= DROP;
                        end else begin
                            ridx    <= 0;
                            ip_sum  <= 0;
                            l4_sum  <= 0;
                            rep_sum <= 0;
                            proto   <= 0;
                            state   <= READ;
                        end
                    end
                end

                // ===== Receive =====
                READ: begin
                    pend  <= 1'b1;
                    paddr <= ridx;
                    if (ridx == rx_len - 1'b1) state <= DRAIN;
                    else                       ridx  <= ridx + 1'b1;
                end

                DRAIN: state <= PSEUDO;             // last byte is processed this cycle

                PSEUDO: begin                       // TCP: add the pseudo-header
                    if (proto == 8'd6)
                        l4_sum <= l4_sum + src_ip[31:16] + src_ip[15:0]
                                         + dst_ip[31:16] + dst_ip[15:0]
                                         + 32'd6 + (rx_len - 32'd20);
                    state <= FOLD1;
                end

                FOLD1, FOLD2: begin
                    ip_sum  <= fold(ip_sum);
                    l4_sum  <= fold(l4_sum);
                    rep_sum <= fold(rep_sum);
                    state   <= (state == FOLD1) ? FOLD2 : CHECK;
                end

                CHECK: begin
                    if (!ip_ok)      begin drop_bad_ip <= 1'b1; state <= DROP; end
                    else if (!me_ok) begin drop_not_me <= 1'b1; state <= DROP; end
                    else if (proto == 8'd1) begin
                        if (!icmp_ok) begin drop_icmp <= 1'b1; state <= DROP; end
                        else begin
                            // Echo reply: body is already in the TX buffer
                            o_proto  <= 8'd1;
                            o_ident  <= ident;
                            o_ff_hi  <= flags_frag[15:8];
                            o_dst    <= src_ip;
                            o_totlen <= tot_len;
                            o_hlen   <= 6'd20;
                            out_sum  <= rep_sum;
                            widx     <= 0;
                            hdr_sum  <= 0;
                            state    <= HDR;
                        end
                    end else if (proto == 8'd6) begin
                        if (!tcp_ok) begin drop_tcp <= 1'b1; state <= DROP; end
                        else state <= TCP_EVAL;
                    end else begin
                        drop_proto <= 1'b1;
                        state      <= DROP;
                    end
                end

                TCP_EVAL: begin
                    e_match     <= (tstate != T_LISTEN) && (src_ip == r_ip)
                                && (t_sport == r_port) && (t_dport == c_port);
                    e_plen      <= plen_now;
                    e_seq_ok    <= (t_seq == rcv_nxt);
                    e_fits      <= {1'b0, plen_now} <= rx_free;
                    e_ack_new   <= !ack_d1[31] && ack_d1 != 0 && ack_d1 <= ack_d2;
                    e_ack_dup   <= (ack_d1 == 0);
                    e_ack_far   <= !ack_d1[31] && ack_d1 > ack_d2;
                    e_ack_below_nxt <= ack_nxt_d[31];        // t_ack < snd_nxt: leave snd_nxt
                    e_synack_ok <= (t_ack == iss + 1'b1);
                    e_fin_acked <= (tstate == T_LASTAK) && (t_ack == buf_end + 1'b1);
                    e_dup_syn   <= (tstate == T_SYNRCV) && (t_seq + 1'b1 == rcv_nxt);
                    e_seg_end   <= t_seq + plen_now + f_syn + f_fin;
                    state       <= TCP_APPLY;
                end

                TCP_APPLY: begin
                    state <= RELEASE;
                    if (!e_match || (f_syn && !f_ack && !f_rst && !e_dup_syn)) begin
                        if (listen_port && f_syn && !f_ack && !f_rst) begin
                            // New connection (replaces any current one)
                            tstate      <= T_SYNRCV;
                            c_port      <= t_dport;
                            c_echo      <= (t_dport == TCP_PORT);
                            c_client    <= 1'b0;
                            r_ip        <= src_ip;
                            r_port      <= t_sport;
                            rcv_nxt     <= t_seq + 1'b1;
                            iss         <= iss_new;
                            snd_una     <= iss_new;
                            snd_nxt     <= iss_new;         // SYN-ACK not sent yet
                            snd_max     <= iss_new;
                            new_conn    <= 1'b1;
                            buf_end     <= iss_new + 1'b1;
                            snd_wnd     <= t_wnd;
                            ack_pending <= 1'b0;
                            force_probe <= 1'b0;
                            retries     <= 0;
                            rto_ticks   <= 0;
                            rto_fire    <= 1'b0;
                        end else if (!f_rst) begin
                            // No such connection: reset (RFC 793 p. 36)
                            rst_pending <= 1'b1;
                            rst_ip      <= src_ip;
                            rst_sport   <= t_dport;
                            rst_dport   <= t_sport;
                            if (f_ack) begin
                                rst_seq   <= t_ack;
                                rst_ack   <= 0;
                                rst_flags <= 8'h04;             // RST
                            end else begin
                                rst_seq   <= 0;
                                rst_ack   <= e_seg_end;
                                rst_flags <= 8'h14;             // RST + ACK
                            end
                        end
                        // A RST for no connection is ignored
                    end else if (tstate == T_SYNSNT) begin
                        // Client waiting for the SYN-ACK (RFC 793 p. 66)
                        if (f_ack && !e_synack_ok) begin
                            if (!f_rst) begin                   // ACKs something else: reset it
                                rst_pending <= 1'b1;
                                rst_ip      <= src_ip;
                                rst_sport   <= t_dport;
                                rst_dport   <= t_sport;
                                rst_seq     <= t_ack;
                                rst_ack     <= 0;
                                rst_flags   <= 8'h04;
                            end
                        end else if (f_rst) begin
                            if (f_ack) tstate <= T_LISTEN;      // refused
                        end else if (f_syn && f_ack) begin
                            tstate      <= T_EST;
                            rcv_nxt     <= t_seq + 1'b1;
                            snd_una     <= iss + 1'b1;
                            snd_wnd     <= t_wnd;
                            ack_pending <= 1'b1;                // completes the handshake
                            retries     <= 0;
                            rto_ticks   <= 0;
                            rto_fire    <= 1'b0;
                            force_probe <= 1'b0;
                        end
                    end else if (f_rst) begin
                        if (e_seq_ok) begin                     // exact match only (RFC 5961)
                            tstate      <= T_LISTEN;
                            ack_pending <= 1'b0;
                        end
                    end else if (f_syn) begin
                        if (e_dup_syn && !f_ack) snd_nxt <= iss;    // our SYN-ACK was lost: resend
                        else                     ack_pending <= 1'b1;
                    end else if (!f_ack) begin
                        // every segment after the SYN must carry ACK: ignore
                    end else if (tstate == T_SYNRCV && !e_synack_ok) begin
                        rst_pending <= 1'b1;                    // bad ACK of our SYN
                        rst_ip      <= src_ip;
                        rst_sport   <= t_dport;
                        rst_dport   <= t_sport;
                        rst_seq     <= t_ack;
                        rst_ack     <= 0;
                        rst_flags   <= 8'h04;
                    end else if (tstate != T_SYNRCV && e_ack_far) begin
                        ack_pending <= 1'b1;                    // ACKs data we never sent
                    end else begin
                        // ---- ACK ----
                        if (tstate == T_SYNRCV) begin
                            tstate  <= T_EST;
                            snd_una <= iss + 1'b1;
                            snd_wnd <= t_wnd;
                            retries <= 0;
                            rto_ticks <= 0;
                        end else if (e_ack_new || e_ack_dup) begin
                            snd_wnd <= t_wnd;
                            if (e_ack_new) begin
                                snd_una     <= t_ack;
                                // after a go-back-N the original copy may get ACKed
                                if (!e_ack_below_nxt) snd_nxt <= t_ack;
                                retries     <= 0;
                                rto_ticks   <= 0;
                                rto_fire    <= 1'b0;
                                force_probe <= 1'b0;
                            end
                        end
                        if (e_fin_acked) begin
                            tstate      <= T_LISTEN;            // closed
                            ack_pending <= 1'b0;
                        end

                        // ---- Data and FIN ----
                        if (est_after) begin
                            if (accept && c_echo) buf_end <= buf_end + e_plen;
                            if (accept && !c_echo) begin    // pass the payload to the app
                                ridx  <= pay_off;
                                state <= RXOUT;
                            end
                            if (accept || fin_ok)
                                rcv_nxt <= rcv_nxt + (accept ? e_plen : {ADDR_W{1'b0}}) + fin_ok;
                            if (fin_ok) tstate <= T_CLWAIT;
                            if (e_plen != 0 || f_fin) ack_pending <= 1'b1;
                        end else if (!e_fin_acked && (e_plen != 0 || f_fin)) begin
                            ack_pending <= 1'b1;                // retransmitted data/FIN: re-ACK
                        end
                    end
                end

                RXOUT: begin                        // RX buffer -> app_rx_* (accepted payload)
                    apend <= 1'b1;
                    if (ridx == rx_len - 1'b1) state <= RXDRAIN;
                    else                       ridx  <= ridx + 1'b1;
                end

                RXDRAIN: state <= RELEASE;          // last byte goes out this cycle

                RELEASE: state <= SETTLE;           // rx_release is high this cycle

                SETTLE: state <= IDLE;              // let cand_* catch up

                // ===== Transmit a TCP segment =====
                O_SETUP: begin
                    o_proto <= 8'd6;
                    o_ident <= ip_id;
                    o_ff_hi <= 8'h40;               // DF
                    oidx    <= 0;
                    hdr_sum <= 0;
                    widx    <= 0;
                    if (rst_pending) begin
                        o_rst    <= 1'b1;
                        o_syn    <= 1'b0;
                        o_fin    <= 1'b0;
                        o_dst    <= rst_ip;
                        o_sport  <= rst_sport;
                        o_dport  <= rst_dport;
                        o_seq    <= rst_seq;
                        o_ack    <= rst_ack;
                        o_tflags <= rst_flags;
                        o_win    <= 0;
                        o_plen   <= 0;
                        o_hlen   <= 6'd40;
                        o_totlen <= 16'd40;
                        out_sum  <= rst_ip[31:16] + rst_ip[15:0]
                                  + MY_IP[31:16] + MY_IP[15:0] + 32'd6 + 32'd20;
                        state    <= HDR;
                    end else begin
                        o_rst    <= 1'b0;
                        o_syn    <= cand_synack;
                        o_fin    <= cand_fin;
                        o_dst    <= r_ip;
                        o_sport  <= c_port;
                        o_dport  <= r_port;
                        o_seq    <= cand_synack ? iss : snd_nxt;
                        o_ack    <= (tstate == T_SYNSNT) ? 32'd0 : rcv_nxt;
                        o_tflags <= {3'b000, (tstate != T_SYNSNT), (cand_plen != 0), 1'b0,
                                     cand_synack, cand_fin};
                        o_win    <= {{(15-SB_W){1'b0}}, rx_free};
                        o_plen   <= cand_plen;
                        o_hlen   <= cand_synack ? 6'd44 : 6'd40;
                        o_totlen <= (cand_synack ? 16'd44 : 16'd40) + cand_plen;
                        out_sum  <= r_ip[31:16] + r_ip[15:0]
                                  + MY_IP[31:16] + MY_IP[15:0] + 32'd6
                                  + (cand_synack ? 32'd24 : 32'd20) + cand_plen;
                        state    <= (cand_plen != 0) ? O_PAY : HDR;
                    end
                end

                O_PAY: begin                        // send buffer -> TX buffer
                    opend  <= 1'b1;
                    opaddr <= oidx;
                    if (oidx == o_plen - 1'b1) state <= O_DRAIN;
                    else                       oidx  <= oidx + 1'b1;
                end

                O_DRAIN: state <= HDR;

                HDR: begin
                    tx_wr_en   <= 1'b1;
                    tx_wr_addr <= widx;
                    tx_wr_data <= hdr_byte(widx);
                    if (widx < 20) hdr_sum <= hdr_sum + word_part(widx[0], hdr_byte(widx));
                    else           out_sum <= out_sum + word_part(widx[0], hdr_byte(widx));
                    if (widx == o_hlen - 1'b1) state <= HFOLD1;
                    else                       widx  <= widx + 1'b1;
                end

                HFOLD1, HFOLD2: begin
                    hdr_sum <= fold(hdr_sum);
                    out_sum <= fold(out_sum);
                    widx    <= 0;
                    state   <= (state == HFOLD1) ? HFOLD2 : CSUM;
                end

                CSUM: begin
                    tx_wr_en <= 1'b1;
                    case (widx[1:0])
                        2'd0: begin tx_wr_addr <= 10; tx_wr_data <= ~hdr_sum[15:8]; end
                        2'd1: begin tx_wr_addr <= 11; tx_wr_data <= ~hdr_sum[7:0];  end
                        2'd2: begin tx_wr_addr <= (o_proto == 8'd1) ? 22 : 36; tx_wr_data <= ~out_sum[15:8]; end
                        2'd3: begin tx_wr_addr <= (o_proto == 8'd1) ? 23 : 37; tx_wr_data <= ~out_sum[7:0];  end
                    endcase
                    if (widx[1:0] == 2'd3) state <= COMMIT;
                    else                   widx  <= widx + 1'b1;
                end

                COMMIT: if (!tx_wr_en) begin        // last write has landed; tx_commit is high
                    if (o_proto == 8'd1) begin
                        replied <= 1'b1;            // rx_release is high too
                    end else begin
                        tcp_sent <= 1'b1;
                        ip_id    <= ip_id + 1'b1;
                        if (o_rst) begin
                            rst_pending  <= 1'b0;
                            tcp_rst_sent <= 1'b1;
                        end else begin
                            snd_nxt     <= o_end;
                            if (!snd_max_ahead) snd_max <= o_end;
                            ack_pending <= 1'b0;
                            if (o_fin) tstate <= T_LASTAK;
                        end
                    end
                    state <= SETTLE;
                end

                DROP: state <= IDLE;                // rx_release is high this cycle

                default: state <= IDLE;
            endcase

            // ---------- Payload copy (O_PAY pipeline stage 2) ----------
            if (opend) begin
                tx_wr_en   <= 1'b1;
                tx_wr_addr <= 6'd40 + opaddr;
                tx_wr_data <= sb_rdata;
                out_sum    <= out_sum + word_part(opaddr[0], sb_rdata);
            end
        end
    end
endmodule
