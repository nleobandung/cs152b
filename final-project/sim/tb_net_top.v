`timescale 1ns / 1ps

// Full-stack test of net_top through the real UART pins:
//   testbench "PC" --RsRx--> uart -> slip_rx -> buffers -> processor -> slip_tx -> uart --RsTx--> testbench
//
// Pick a processor and vector set with a define:
//   -DECHO_MODE   pkt_echo (PROC 0), build/echo_*  SLIP edge cases
//   -DPING_ONLY   ip_icmp  (PROC 1), build/ping_*  the ping milestone
//   (default)     ip_tcp   (PROC 2), build/ping_*  ping still works with TCP added
//   -DTCP_SET     ip_tcp   (PROC 2), build/tcp_*   TCP echo server + port-23 console
//   -DCLIENT_SET  ip_tcp   (PROC 2), build/client_*  the board as a chat client
//                 (the testbench plays the server at 10.0.0.1:5023)
//
// Stimulus comes from tools/gen_net_vectors.py. A behavioural Pmod KYPD and
// buttons let the vectors press keys (tokens 110-11F; 120 btnC, 121 btnL)
// and check the display (102 + 4 characters).
// Runs at 3.125 Mbaud (32 clocks per bit) instead of 115200 to keep the
// simulation fast; the logic is identical, only the divider constants change.
module tb_net_top;
    localparam integer CLK_HZ = 100_000_000;
    localparam integer BAUD   = 3_125_000;
    localparam real    BIT_NS = 1.0e9 / BAUD;      // 320 ns
`ifdef ECHO_MODE
    localparam PROC = 0;
    localparam [8*16-1:0] F_IN = "echo_in.hex", F_EXP = "echo_exp.hex", F_META = "echo_meta.txt";
    localparam [8*8-1:0]  NAME = "echo";
`elsif PING_ONLY
    localparam PROC = 1;
    localparam [8*16-1:0] F_IN = "ping_in.hex", F_EXP = "ping_exp.hex", F_META = "ping_meta.txt";
    localparam [8*8-1:0]  NAME = "ping";
`elsif CLIENT_SET
    localparam PROC = 2;
    localparam [8*16-1:0] F_IN = "client_in.hex", F_EXP = "client_exp.hex", F_META = "client_meta.txt";
    localparam [8*8-1:0]  NAME = "client";
`elsif TCP_SET
    localparam PROC = 2;
    localparam [8*16-1:0] F_IN = "tcp_in.hex", F_EXP = "tcp_exp.hex", F_META = "tcp_meta.txt";
    localparam [8*8-1:0]  NAME = "tcp";
`else
    localparam PROC = 2;
    localparam [8*16-1:0] F_IN = "ping_in.hex", F_EXP = "ping_exp.hex", F_META = "ping_meta.txt";
    localparam [8*8-1:0]  NAME = "ping+tcp";
`endif

    // TCP timer scaled down for simulation: 100 us ticks, 15 ms first timeout.
    // Must match the "101" wait below and tools/gen_net_vectors.py.
    localparam integer TICK_CLKS = 10_000;
    localparam integer RTO_TICKS = 150;
    localparam real    RTO_NS    = 1.0e9 * TICK_CLKS * RTO_TICKS / CLK_HZ;

    // Chat client: only in the client set; reconnects 20 ms after a connection
    // ends (inside one "101" wait). Lines never scroll during a test.
`ifdef CLIENT_SET
    localparam [31:0] SERVER_IP = 32'h0A00_0001;
`else
    localparam [31:0] SERVER_IP = 32'h0;
`endif

    reg  clk = 0, btnU = 0, btnC = 0, btnL = 0, RsRx = 1;
    wire RsTx;
    wire [15:0] led;
    wire [3:0]  kp_col, kp_row, an;
    wire [6:0]  seg;
    wire        dp;

    always #5 clk = ~clk;

    // Keypad and button timing scaled down: 1 us per keypad column, 10 us debounce
    localparam real PRESS_NS = 40_000;

    net_top #(.CLK_HZ(CLK_HZ), .BAUD(BAUD), .PROC(PROC),
              .TCP_TICK_CLKS(TICK_CLKS), .TCP_RTO_TICKS(RTO_TICKS),
              .TCP_FIXED_ISS(1), .TCP_ISS(32'hFFFF_FF00),
              .KP_COL_CLKS(100), .KP_DEB_SCANS(4), .BTN_CLKS(1000),
              .SERVER_IP(SERVER_IP), .SERVER_PORT(16'd5023), .RECONNECT_CLKS(2_000_000),
              .SCROLL_CLKS(32'hFFFF_FFFF), .SEG_REFRESH_W(6)) dut(
        .clk(clk), .btnU(btnU), .btnC(btnC), .btnL(btnL), .RsRx(RsRx), .RsTx(RsTx), .led(led),
        .kp_col(kp_col), .kp_row(kp_row), .seg(seg), .dp(dp), .an(an)
    );

    // ---------------- Keypad model (Pmod KYPD) ----------------
    // A pressed key connects its column to its row; rows are pulled up.
    reg       kp_down = 0;
    reg [1:0] kp_c = 0, kp_r = 0;
    genvar gr;
    generate for (gr = 0; gr < 4; gr = gr + 1) begin : g_row
        assign kp_row[gr] = (kp_down && kp_r == gr && kp_col[kp_c] === 1'b0) ? 1'b0 : 1'b1;
    end endgenerate

    task press_key(input [3:0] k);     // layout: 1 2 3 A / 4 5 6 B / 7 8 9 C / 0 F E D
        begin
            case (k)
                4'h1: begin kp_c = 0; kp_r = 0; end  4'h2: begin kp_c = 1; kp_r = 0; end
                4'h3: begin kp_c = 2; kp_r = 0; end  4'hA: begin kp_c = 3; kp_r = 0; end
                4'h4: begin kp_c = 0; kp_r = 1; end  4'h5: begin kp_c = 1; kp_r = 1; end
                4'h6: begin kp_c = 2; kp_r = 1; end  4'hB: begin kp_c = 3; kp_r = 1; end
                4'h7: begin kp_c = 0; kp_r = 2; end  4'h8: begin kp_c = 1; kp_r = 2; end
                4'h9: begin kp_c = 2; kp_r = 2; end  4'hC: begin kp_c = 3; kp_r = 2; end
                4'h0: begin kp_c = 0; kp_r = 3; end  4'hF: begin kp_c = 1; kp_r = 3; end
                4'hE: begin kp_c = 2; kp_r = 3; end  4'hD: begin kp_c = 3; kp_r = 3; end
            endcase
            kp_down = 1; #(PRESS_NS);
            kp_down = 0; #(PRESS_NS);
        end
    endtask

    integer errors = 0, tests = 0;
    task check(input cond, input [8*64-1:0] name);
        begin
            tests = tests + 1;
            if (cond) $display("PASS %0s", name);
            else begin errors = errors + 1; $display("FAIL %0s", name); end
        end
    endtask

    // ---------------- PC side ----------------
    task pc_send(input [7:0] b);
        integer i;
        begin
            RsRx = 0; #(BIT_NS);
            for (i = 0; i < 8; i = i + 1) begin RsRx = b[i]; #(BIT_NS); end
            RsRx = 1; #(BIT_NS);
        end
    endtask

    reg [7:0] got [0:65535];
    integer   ngot = 0, bad_stop = 0;

    initial begin : monitor
        integer i;
        reg [7:0] b;
        forever begin
            @(negedge RsTx);
            #(BIT_NS * 1.5);
            for (i = 0; i < 8; i = i + 1) begin b[i] = RsTx; #(BIT_NS); end
            if (RsTx !== 1'b1) bad_stop = bad_stop + 1;
            got[ngot] = b;
            ngot = ngot + 1;
            #(BIT_NS * 0.25);
        end
    end

    // ---------------- Expected output ----------------
    reg [7:0] exp [0:65535];
    integer   nexp = 0;
    integer   n_rx, n_tx, n_slip_bad, n_ip_drop, n_tcp_state;
    reg [31:0] n_display;

    task load_expected;
        integer fd, r;
        reg [8:0] v;
        begin
            fd = $fopen(F_EXP, "r");
            if (fd == 0) begin $display("ERROR: run tools/gen_net_vectors.py first"); $finish; end
            while (!$feof(fd)) begin
                r = $fscanf(fd, "%h\n", v);
                if (r == 1) begin exp[nexp] = v[7:0]; nexp = nexp + 1; end
            end
            $fclose(fd);
            fd = $fopen(F_META, "r");
            r = $fscanf(fd, "%d %d %d %d %d %h", n_rx, n_tx, n_slip_bad, n_ip_drop, n_tcp_state,
                        n_display);
            $fclose(fd);
        end
    endtask

    // Wait until the FPGA has finished replying (output quiet for 40 byte times)
    task wait_quiet;
        integer last, idle;
        begin
            last = -1; idle = 0;
            while (idle < 40) begin                // 40 byte times with no output
                #(BIT_NS * 10);
                if (ngot == last) idle = idle + 1;
                else begin idle = 0; last = ngot; end
            end
        end
    endtask

    integer fd, r, i, first_bad, nin;
    reg [8:0] tok;
    reg [31:0] want;

    initial begin
        load_expected;

        #(BIT_NS * 20);                             // power-on reset

        fd = $fopen(F_IN, "r");
        nin = 0;
        while (!$feof(fd)) begin
            r = $fscanf(fd, "%h\n", tok);
            if (r == 1) begin
                if (tok == 9'h100) wait_quiet;
                else if (tok == 9'h101) begin       // past the first timeout, not the second
                    #(RTO_NS * 1.6);
                    wait_quiet;
                end
                else if (tok[8:4] == 5'h11) begin   // keypad key
                    press_key(tok[3:0]);
                    wait_quiet;
                end
                else if (tok == 9'h120) begin       // btnC
                    btnC = 1; #(PRESS_NS);
                    btnC = 0; #(PRESS_NS);
                    wait_quiet;
                end
                else if (tok == 9'h121) begin       // btnL
                    btnL = 1; #(PRESS_NS);
                    btnL = 0; #(PRESS_NS);
                    wait_quiet;
                end
                else if (tok == 9'h102) begin       // check the display: 4 chars follow
                    for (i = 0; i < 4; i = i + 1) begin
                        r = $fscanf(fd, "%h\n", tok);
                        want[31 - 8*i -: 8] = tok[7:0];
                    end
                    check(dut.disp_chars === want, "display mid-test");
                    if (dut.disp_chars !== want)
                        $display("  display shows \"%0s\" (%h), expected \"%0s\"",
                                 dut.disp_chars, dut.disp_chars, want);
                end
                else begin pc_send(tok[7:0]); nin = nin + 1; end
            end
        end
        $fclose(fd);
        wait_quiet;

        // Save what came back (tools/decode_got.py compares it with the expected stream)
        fd = $fopen({NAME, "_got.hex"}, "w");
        for (i = 0; i < ngot; i = i + 1) $fdisplay(fd, "%02h", got[i]);
        $fclose(fd);

        // Compare the output stream
        first_bad = -1;
        for (i = 0; i < nexp && i < ngot; i = i + 1)
            if (got[i] !== exp[i] && first_bad < 0) first_bad = i;
        if (first_bad >= 0)
            $display("  first mismatch at output byte %0d: expected %02h, got %02h",
                     first_bad, exp[first_bad], got[first_bad]);
        if (ngot != nexp)
            $display("  expected %0d output bytes, got %0d", nexp, ngot);

        check(ngot == nexp && first_bad < 0, "output stream matches byte for byte");
        check(dut.rx_pkts == n_rx, "frames received");
        check(dut.tx_pkts == n_tx, "packets sent");
        check(dut.drops_bad == n_slip_bad, "malformed SLIP frames dropped");
        check(dut.ip_drops == n_ip_drop, "packets dropped by IPv4/ICMP/TCP checks");
        check(dut.drops_no_buf == 0, "no drops for lack of buffer space");
        check(led[15:14] == 2'b00 && bad_stop == 0, "no UART framing errors / overflows");
        if (n_tcp_state >= 0) begin
            check(dut.tcp_state == n_tcp_state, "TCP connection state at the end");
            check(dut.disp_chars === n_display, "console text on the display");
            if (dut.disp_chars !== n_display)
                $display("  display shows \"%0s\", expected \"%0s\"", dut.disp_chars, n_display);
        end

        $display("  %0d bytes in, %0d bytes out; %0d frames in, %0d packets out, %0d SLIP drops, %0d IP drops",
                 nin, ngot, dut.rx_pkts, dut.tx_pkts, dut.drops_bad, dut.ip_drops);
        $display("tb_net_top (%0s): %0d/%0d tests passed", NAME, tests - errors, tests);
        $finish;
    end
endmodule
