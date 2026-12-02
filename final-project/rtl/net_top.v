`timescale 1ns / 1ps

// Network stack top level.
//
//   RsRx -> uart -> slip_rx -> [RX pkt_buf] -> processor -> [TX pkt_buf] -> slip_tx -> uart -> RsTx
//
// The processor is chosen with PROC:
//   2  ip_tcp    (default) ping + TCP echo server on port 7 + console on port 23
//                + chat client: keeps a connection open to SERVER_IP:SERVER_PORT
//                (SERVER_IP = 0: no client)
//   1  ip_icmp   ping only (smaller; the fallback if TCP misbehaves)
//   0  pkt_echo  sends every packet back unchanged: tests UART + SLIP alone
//
//   btnU      -> reset (also automatic at power-up)
//   Pmod KYPD on JA -> console: type a message (0-9, A-F)
//   btnC      -> console: send the message (plus a newline)
//   btnL      -> console: delete the last character
//   seven-segment <- console: the message being typed (leftmost dot lit), else
//                    the last line received (scrolling if longer than 4);
//                    rightmost dot = console / chat connected
//   led[7:0]  <- packets received (low 8 bits)
//   led[8]    <- toggles on each packet sent
//   led[9]    <- TCP connection established (data can flow)
//   led[10]   <- TCP connection open (any state but LISTEN)
//   led[11]   <- sticky: packet dropped by IPv4/ICMP/TCP checks
//   led[12]   <- sticky: packet dropped, no free RX buffer slot
//   led[13]   <- sticky: packet dropped, bad SLIP escape or too long
//   led[14]   <- sticky: UART framing error
//   led[15]   <- sticky: UART RX FIFO overflow
module net_top #(
    parameter CLK_HZ  = 100_000_000,
    parameter BAUD    = 115_200,
    parameter ADDR_W  = 11,             // 2 KB per packet slot
    parameter MAX_LEN = 1500,           // match: ip link set sl0 mtu 1500
    parameter [31:0] MY_IP = 32'h0A00_0002,   // 10.0.0.2
    parameter PROC    = 2,              // 0 echo, 1 ping only, 2 ping + TCP
    // TCP timing; the testbench shortens these
    parameter TCP_TICK_CLKS = 100_000,  // 1 ms
    parameter TCP_RTO_TICKS = 1000,     // 1 s first retransmission timeout
    parameter TCP_FIXED_ISS = 0,        // 1: predictable sequence numbers (simulation)
    parameter [31:0] TCP_ISS = 32'h0,
    // Console inputs / display timing; the testbench shortens these
    // Chat server: the cloud VM 34.172.7.53, on port 443 because restrictive
    // networks (campus Wi-Fi) block uncommon ports like 5023. To use a server
    // on the Mac instead: 32'h0A00_0001 (10.0.0.1). 0 turns the client off.
    parameter [31:0] SERVER_IP = 32'h22AC_0735,
    parameter [15:0] SERVER_PORT = 16'd443,
    parameter RECONNECT_CLKS = 300_000_000,     // 3 s between connection attempts
    parameter SCROLL_CLKS  = 30_000_000, // display: 0.3 s per scroll step
    parameter KP_COL_CLKS  = 100_000,   // keypad: 1 ms per column
    parameter KP_DEB_SCANS = 4,         // keypad: 16 ms debounce
    parameter BTN_CLKS     = 1_000_000, // btnC: 10 ms debounce
    parameter SEG_REFRESH_W = 18        // display: 0.66 ms per digit
)(
    input  wire        clk,
    input  wire        btnU,
    input  wire        btnC,
    input  wire        btnL,
    input  wire        RsRx,
    output wire        RsTx,
    output wire [15:0] led,
    output wire [3:0]  kp_col,          // Pmod KYPD columns (COL1..COL4)
    input  wire [3:0]  kp_row,          // Pmod KYPD rows (ROW1..ROW4)
    output wire [6:0]  seg,
    output wire        dp,
    output wire [3:0]  an
);
    // ---------------- Reset ----------------
    reg [7:0] por_cnt = 0;
    reg       btn_meta = 0, btn_sync = 0;
    reg       rst = 1'b1;

    always @(posedge clk) begin
        btn_meta <= btnU;
        btn_sync <= btn_meta;
        if (por_cnt != 8'hFF)
            por_cnt <= por_cnt + 1'b1;
        rst <= (por_cnt != 8'hFF) || btn_sync;
    end

    // ---------------- UART ----------------
    wire [7:0] urx_data, utx_data;
    wire       urx_valid, urx_ready, utx_valid, utx_ready;
    wire       uart_overflow, uart_frame_err;

    uart #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) u_uart(
        .clk(clk), .rst(rst),
        .rx_pin(RsRx), .tx_pin(RsTx),
        .rx_data(urx_data), .rx_valid(urx_valid), .rx_ready(urx_ready),
        .tx_data(utx_data), .tx_valid(utx_valid), .tx_ready(utx_ready),
        .rx_overflow(uart_overflow), .rx_frame_err(uart_frame_err)
    );

    // ---------------- SLIP RX -> RX buffer ----------------
    wire              rxb_wr_ready, rxb_wr_en, rxb_commit;
    wire [ADDR_W-1:0] rxb_wr_addr, rxb_wr_len;
    wire [7:0]        rxb_wr_data;
    wire              slip_rx_pkt, slip_err_escape, slip_err_too_long, slip_err_no_buf;

    slip_rx #(.ADDR_W(ADDR_W), .MAX_LEN(MAX_LEN)) u_slip_rx(
        .clk(clk), .rst(rst),
        .in_data(urx_data), .in_valid(urx_valid), .in_ready(urx_ready),
        .wr_ready(rxb_wr_ready), .wr_en(rxb_wr_en), .wr_addr(rxb_wr_addr),
        .wr_data(rxb_wr_data), .wr_commit(rxb_commit), .wr_len(rxb_wr_len),
        .pkt_done(slip_rx_pkt), .err_escape(slip_err_escape),
        .err_too_long(slip_err_too_long), .err_no_buf(slip_err_no_buf)
    );

    wire              rxb_rd_valid, rxb_release;
    wire [ADDR_W-1:0] rxb_rd_len, rxb_rd_addr;
    wire [7:0]        rxb_rd_data;

    pkt_buf #(.ADDR_W(ADDR_W), .SLOTS(2)) u_rx_buf(
        .clk(clk), .rst(rst),
        .wr_ready(rxb_wr_ready), .wr_en(rxb_wr_en), .wr_addr(rxb_wr_addr),
        .wr_data(rxb_wr_data), .wr_commit(rxb_commit), .wr_len(rxb_wr_len),
        .rd_valid(rxb_rd_valid), .rd_len(rxb_rd_len), .rd_addr(rxb_rd_addr),
        .rd_data(rxb_rd_data), .rd_release(rxb_release)
    );

    // ---------------- Packet processor ----------------
    wire              txb_wr_ready, txb_wr_en, txb_commit;
    wire [ADDR_W-1:0] txb_wr_addr, txb_wr_len;
    wire [7:0]        txb_wr_data;
    wire              ip_drop_bad, ip_drop_not_me, ip_drop_proto, ip_drop_icmp, ip_drop_tcp;
    wire              tcp_retx, tcp_rst_sent;
    wire [2:0]        tcp_state;
    wire [31:0]       disp_chars;
    wire              app_conn, composing;

    generate if (PROC == 0) begin : g_echo
        pkt_echo #(.ADDR_W(ADDR_W)) u_proc(
            .clk(clk), .rst(rst),
            .rx_valid(rxb_rd_valid), .rx_len(rxb_rd_len), .rx_addr(rxb_rd_addr),
            .rx_data(rxb_rd_data), .rx_release(rxb_release),
            .tx_wr_ready(txb_wr_ready), .tx_wr_en(txb_wr_en), .tx_wr_addr(txb_wr_addr),
            .tx_wr_data(txb_wr_data), .tx_commit(txb_commit), .tx_len(txb_wr_len)
        );
        assign {ip_drop_bad, ip_drop_not_me, ip_drop_proto, ip_drop_icmp, ip_drop_tcp} = 5'b0;
        assign {tcp_retx, tcp_rst_sent, tcp_state} = 5'b0;
        assign disp_chars = "ECHO";
        assign {app_conn, composing} = 2'b00;
        assign kp_col     = 4'bzzzz;
    end else if (PROC == 1) begin : g_ip
        wire replied;
        ip_icmp #(.ADDR_W(ADDR_W), .MY_IP(MY_IP)) u_proc(
            .clk(clk), .rst(rst),
            .rx_valid(rxb_rd_valid), .rx_len(rxb_rd_len), .rx_addr(rxb_rd_addr),
            .rx_data(rxb_rd_data), .rx_release(rxb_release),
            .tx_wr_ready(txb_wr_ready), .tx_wr_en(txb_wr_en), .tx_wr_addr(txb_wr_addr),
            .tx_wr_data(txb_wr_data), .tx_commit(txb_commit), .tx_len(txb_wr_len),
            .replied(replied), .drop_bad_ip(ip_drop_bad), .drop_not_me(ip_drop_not_me),
            .drop_proto(ip_drop_proto), .drop_icmp(ip_drop_icmp)
        );
        assign ip_drop_tcp = 1'b0;
        assign {tcp_retx, tcp_rst_sent, tcp_state} = 5'b0;
        assign disp_chars = "PING";
        assign {app_conn, composing} = 2'b00;
        assign kp_col     = 4'bzzzz;
    end else begin : g_tcp
        wire replied, tcp_sent;
        wire       key_valid, app_tx_valid, app_tx_ready, app_hold;
        wire       app_client, app_connect, app_rx_valid;
        wire [3:0] key_code;
        wire [7:0] app_tx_data, app_rx_data;

        kypd #(.COL_CLKS(KP_COL_CLKS), .DEB_SCANS(KP_DEB_SCANS)) u_kypd(
            .clk(clk), .rst(rst), .col(kp_col), .row(kp_row),
            .key_valid(key_valid), .key_code(key_code)
        );

        console_app #(.BTN_CLKS(BTN_CLKS), .SCROLL_CLKS(SCROLL_CLKS),
                      .CLIENT(SERVER_IP != 0), .RECONNECT_CLKS(RECONNECT_CLKS)) u_app(
            .clk(clk), .rst(rst), .conn(app_conn), .client(app_client),
            .tcp_idle(tcp_state == 3'd0), .connect(app_connect),
            .rx_data(app_rx_data), .rx_valid(app_rx_valid),
            .key_valid(key_valid), .key_code(key_code), .btn_send(btnC), .btn_del(btnL),
            .tx_data(app_tx_data), .tx_valid(app_tx_valid), .tx_ready(app_tx_ready),
            .hold(app_hold), .composing(composing), .disp(disp_chars)
        );

        ip_tcp #(.ADDR_W(ADDR_W), .MY_IP(MY_IP),
                 .SERVER_IP(SERVER_IP), .SERVER_PORT(SERVER_PORT),
                 .TICK_CLKS(TCP_TICK_CLKS), .RTO_TICKS(TCP_RTO_TICKS),
                 .FIXED_ISS(TCP_FIXED_ISS), .ISS_VALUE(TCP_ISS)) u_proc(
            .clk(clk), .rst(rst),
            .rx_valid(rxb_rd_valid), .rx_len(rxb_rd_len), .rx_addr(rxb_rd_addr),
            .rx_data(rxb_rd_data), .rx_release(rxb_release),
            .tx_wr_ready(txb_wr_ready), .tx_wr_en(txb_wr_en), .tx_wr_addr(txb_wr_addr),
            .tx_wr_data(txb_wr_data), .tx_commit(txb_commit), .tx_len(txb_wr_len),
            .replied(replied), .drop_bad_ip(ip_drop_bad), .drop_not_me(ip_drop_not_me),
            .drop_proto(ip_drop_proto), .drop_icmp(ip_drop_icmp), .drop_tcp(ip_drop_tcp),
            .tcp_sent(tcp_sent), .tcp_retx(tcp_retx), .tcp_rst_sent(tcp_rst_sent),
            .tcp_state(tcp_state),
            .app_conn(app_conn), .app_client(app_client), .app_connect(app_connect),
            .app_tx_data(app_tx_data), .app_tx_valid(app_tx_valid),
            .app_tx_ready(app_tx_ready), .app_hold(app_hold),
            .app_rx_data(app_rx_data), .app_rx_valid(app_rx_valid)
        );
    end endgenerate

    // ---------------- TX buffer -> SLIP TX ----------------
    wire              txb_rd_valid, txb_release;
    wire [ADDR_W-1:0] txb_rd_len, txb_rd_addr;
    wire [7:0]        txb_rd_data;
    wire              slip_tx_pkt;

    pkt_buf #(.ADDR_W(ADDR_W), .SLOTS(2)) u_tx_buf(
        .clk(clk), .rst(rst),
        .wr_ready(txb_wr_ready), .wr_en(txb_wr_en), .wr_addr(txb_wr_addr),
        .wr_data(txb_wr_data), .wr_commit(txb_commit), .wr_len(txb_wr_len),
        .rd_valid(txb_rd_valid), .rd_len(txb_rd_len), .rd_addr(txb_rd_addr),
        .rd_data(txb_rd_data), .rd_release(txb_release)
    );

    slip_tx #(.ADDR_W(ADDR_W)) u_slip_tx(
        .clk(clk), .rst(rst),
        .rd_valid(txb_rd_valid), .rd_len(txb_rd_len), .rd_addr(txb_rd_addr),
        .rd_data(txb_rd_data), .rd_release(txb_release),
        .out_data(utx_data), .out_valid(utx_valid), .out_ready(utx_ready),
        .pkt_done(slip_tx_pkt)
    );

    // ---------------- Seven-segment display ----------------
    sevenseg #(.REFRESH_W(SEG_REFRESH_W)) u_seg(
        .clk(clk), .chars(disp_chars), .dots({composing, 2'b00, app_conn}),
        .seg(seg), .dp(dp), .an(an)
    );

    // ---------------- Status ----------------
    // Counters (rx_pkts, ip_drops, tcp_retx_cnt etc. will feed the seven-segment display)
    reg [15:0] rx_pkts = 0, tx_pkts = 0;
    reg [15:0] drops_no_buf = 0, drops_bad = 0, ip_drops = 0;
    reg [15:0] tcp_retx_cnt = 0, tcp_rst_cnt = 0;
    reg        tx_toggle = 0, saw_no_buf = 0, saw_bad = 0, saw_frame_err = 0, saw_overflow = 0;
    reg        saw_ip_drop = 0;

    wire ip_drop = ip_drop_bad || ip_drop_not_me || ip_drop_proto || ip_drop_icmp || ip_drop_tcp;

    always @(posedge clk) begin
        if (rst) begin
            rx_pkts <= 0;  tx_pkts <= 0;  drops_no_buf <= 0;  drops_bad <= 0;  ip_drops <= 0;
            tcp_retx_cnt <= 0;  tcp_rst_cnt <= 0;
            tx_toggle <= 0;  saw_no_buf <= 0;  saw_bad <= 0;  saw_ip_drop <= 0;
            saw_frame_err <= 0;  saw_overflow <= 0;
        end else begin
            if (tcp_retx)     tcp_retx_cnt <= tcp_retx_cnt + 1'b1;
            if (tcp_rst_sent) tcp_rst_cnt  <= tcp_rst_cnt + 1'b1;
            if (ip_drop) begin ip_drops <= ip_drops + 1'b1; saw_ip_drop <= 1'b1; end
            if (slip_rx_pkt) rx_pkts <= rx_pkts + 1'b1;
            if (slip_tx_pkt) begin tx_pkts <= tx_pkts + 1'b1; tx_toggle <= ~tx_toggle; end
            if (slip_err_no_buf) begin drops_no_buf <= drops_no_buf + 1'b1; saw_no_buf <= 1'b1; end
            if (slip_err_escape || slip_err_too_long) begin drops_bad <= drops_bad + 1'b1; saw_bad <= 1'b1; end
            if (uart_frame_err) saw_frame_err <= 1'b1;
            if (uart_overflow)  saw_overflow  <= 1'b1;
        end
    end

    assign led = {saw_overflow, saw_frame_err, saw_bad, saw_no_buf, saw_ip_drop,
                  tcp_state != 3'd0, tcp_state == 3'd2, tx_toggle, rx_pkts[7:0]};
endmodule
