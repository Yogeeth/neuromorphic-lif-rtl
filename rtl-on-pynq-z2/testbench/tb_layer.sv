`timescale 1ns / 1ps

module tb_layer();
    localparam CLK_PERIOD = 10;
    localparam NUM_IMAGES = 10;
    localparam NUM_PIXELS = 784;
    localparam TIMESTAMPS = 8;

    reg clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    // -------------------------------------------------------------------------
    // DUT 1: Full 784-input MNIST 10-neuron AXI-Stream Layer (T=8, THRESHOLD=128)
    // -------------------------------------------------------------------------
    reg         aresetn;
    reg  [31:0] s_axis_tdata;
    reg         s_axis_tvalid;
    wire        s_axis_tready;
    reg         s_axis_tlast;

    wire [31:0] m_axis_tdata;
    wire        m_axis_tvalid;
    reg         m_axis_tready;
    wire        m_axis_tlast;

    layer #(
        .MAX_TIMESTAMPS(TIMESTAMPS),
        .THRESHOLD(32'sd128),
        .LEAK_SHIFT(3),
        .SOFT_RESET(1),
        .USE_ROUNDED_LEAK(1),
        .NUM_PIXELS(NUM_PIXELS)
    ) dut (
        .aclk(clk),
        .aresetn(aresetn),
        .s_axis_tdata(s_axis_tdata),
        .s_axis_tvalid(s_axis_tvalid),
        .s_axis_tready(s_axis_tready),
        .s_axis_tlast(s_axis_tlast),
        .m_axis_tdata(m_axis_tdata),
        .m_axis_tvalid(m_axis_tvalid),
        .m_axis_tready(m_axis_tready),
        .m_axis_tlast(m_axis_tlast)
    );

    // -------------------------------------------------------------------------
    // DUT 2: Parameterized 20-timestep lif_neuron check (verifies ts_count fix!)
    // -------------------------------------------------------------------------
    reg         lif20_valid;
    wire        lif20_ready;
    reg  [31:0] lif20_din;
    wire [31:0] lif20_dout;
    wire        lif20_mvalid;
    reg         lif20_mready;
    wire        lif20_mlast;

    lif_neuron #(
        .MAX_TIMESTAMPS(20),
        .THRESHOLD(32'sd128),
        .LEAK_SHIFT(3),
        .SOFT_RESET(1),
        .USE_ROUNDED_LEAK(1)
    ) dut_lif20 (
        .aclk(clk),
        .aresetn(aresetn),
        .s_axis_tdata(lif20_din),
        .s_axis_tvalid(lif20_valid),
        .s_axis_tready(lif20_ready),
        .s_axis_tlast(1'b1),
        .m_axis_tdata(lif20_dout),
        .m_axis_tvalid(lif20_mvalid),
        .m_axis_tready(lif20_mready),
        .m_axis_tlast(lif20_mlast)
    );

    // Golden test vector storage
    reg [31:0] mnist_images  [0:(NUM_IMAGES * NUM_PIXELS) - 1];
    reg [31:0] golden_words  [0:(NUM_IMAGES * 10) - 1];
    reg  [7:0] mnist_labels  [0:NUM_IMAGES - 1];

    integer img_idx, ts, px, w_idx;
    integer total_errors;
    integer correct_preds;
    reg [7:0]  got_cnt, max_cnt;
    reg signed [15:0] got_pot, max_pot;
    reg [3:0]  pred_cnt_cls, pred_pot_cls, final_pred;
    reg [7:0]  cnt_arr [0:9];
    reg signed [15:0] pot_arr [0:9];
    integer timeout_cnt;

    initial begin
        if ($test$plusargs("DUMP_VCD")) begin
            $dumpfile("pynq_layer.vcd");
            $dumpvars(0, tb_layer);
        end

        $readmemh("mnist_images.mem", mnist_images);
        $readmemh("mnist_golden_words.mem", golden_words);
        $readmemh("mnist_labels.mem", mnist_labels);

        total_errors  = 0;
        correct_preds = 0;

        aresetn       = 1'b0;
        s_axis_tdata  = 32'd0;
        s_axis_tvalid = 1'b0;
        s_axis_tlast  = 1'b0;
        m_axis_tready = 1'b1;

        lif20_valid   = 1'b0;
        lif20_din     = 32'd0;
        lif20_mready  = 1'b0;

        repeat (5) @(negedge clk);
        aresetn = 1'b1;
        repeat (2) @(negedge clk);

        // =====================================================================
        // TEST 1: MAX_TIMESTAMPS = 20 non-deadlock & >8 spike count check
        // =====================================================================
        $display("[TEST 1] Verifying MAX_TIMESTAMPS=20 completes without ts_count deadlock...");
        for (ts = 0; ts < 20; ts = ts + 1) begin
            @(negedge clk);
            lif20_valid = 1'b1;
            lif20_din   = 32'sd160; // Always fires once per tick -> 20 total spikes
            @(posedge clk);
            while (!lif20_ready) @(posedge clk);
        end
        @(negedge clk);
        lif20_valid = 1'b0;

        timeout_cnt = 0;
        while (!lif20_mvalid && timeout_cnt < 50) begin
            @(posedge clk);
            timeout_cnt = timeout_cnt + 1;
        end
        if (!lif20_mvalid) begin
            $display("[FAIL] dut_lif20 deadlocked at MAX_TIMESTAMPS=20!");
            total_errors = total_errors + 1;
        end else if (lif20_dout[15:8] !== 8'd20) begin
            $display("[FAIL] dut_lif20 spike_count expected 20, got %0d (dout=%08x)", lif20_dout[15:8], lif20_dout);
            total_errors = total_errors + 1;
        end else begin
            $display("[PASS] dut_lif20 completed 20 timesteps cleanly (spike_count=%0d, train8=%02x).",
                     lif20_dout[15:8], lif20_dout[7:0]);
        end
        @(negedge clk);
        lif20_mready = 1'b1;
        @(posedge clk);
        @(negedge clk);
        lif20_mready = 1'b0;

        // =====================================================================
        // TEST 2: Bit-exact 10-image MNIST suite with AXI-Stream stalls
        // =====================================================================
        $display("\n[TEST 2] Running bit-exact 10-image MNIST AXI-Stream suite (backpressure + gaps)...");
        for (img_idx = 0; img_idx < NUM_IMAGES; img_idx = img_idx + 1) begin
            for (ts = 0; ts < TIMESTAMPS; ts = ts + 1) begin
                for (px = 0; px < NUM_PIXELS; px = px + 1) begin
                    // Inject deterministic tvalid idle gap every 97th pixel on image 0
                    if ((img_idx == 0) && (px % 97 == 15)) begin
                        @(negedge clk);
                        s_axis_tvalid = 1'b0;
                        @(posedge clk);
                    end

                    @(negedge clk);
                    s_axis_tvalid = 1'b1;
                    s_axis_tdata  = mnist_images[img_idx * NUM_PIXELS + px];
                    s_axis_tlast  = (px == NUM_PIXELS - 1);
                    @(posedge clk);
                    while (!s_axis_tready) @(posedge clk);
                end
                @(negedge clk);
                s_axis_tvalid = 1'b0;
                s_axis_tlast  = 1'b0;
            end

            // Deassert m_axis_tready until serializer enters active sending state
            @(negedge clk);
            m_axis_tready = 1'b0;
            timeout_cnt = 0;
            while (!m_axis_tvalid && timeout_cnt < 100) begin
                @(posedge clk);
                timeout_cnt = timeout_cnt + 1;
            end
            if (!m_axis_tvalid) begin
                $display("[FAIL] Image %0d timed out waiting for m_axis_tvalid!", img_idx);
                $fatal(1, "AXI-Stream output timeout");
            end

            w_idx = 0;
            while (w_idx < 10) begin
                // Stall m_axis_tready on word 3 and word 7 of every odd frame to prove backpressure
                if ((img_idx % 2 == 1) && ((w_idx == 3) || (w_idx == 7))) begin
                    @(negedge clk);
                    m_axis_tready = 1'b0;
                    @(posedge clk);
                end

                @(negedge clk);
                m_axis_tready = 1'b1;
                #1; // Sample combinational m_axis_tdata/tvalid/tlast prior to handshake edge
                if (m_axis_tvalid !== 1'b1) begin
                    $display("[FAIL] Img %0d word %0d m_axis_tvalid dropped prematurely!", img_idx, w_idx);
                    total_errors = total_errors + 1;
                end
                if (m_axis_tdata !== golden_words[img_idx * 10 + w_idx]) begin
                    $display("[FAIL] Img %0d Neuron %0d mismatch! got=%08x golden=%08x",
                             img_idx, w_idx, m_axis_tdata, golden_words[img_idx * 10 + w_idx]);
                    total_errors = total_errors + 1;
                end
                if ((w_idx == 9 && m_axis_tlast !== 1'b1) || (w_idx < 9 && m_axis_tlast !== 1'b0)) begin
                    $display("[FAIL] Img %0d word %0d bad m_axis_tlast=%b", img_idx, w_idx, m_axis_tlast);
                    total_errors = total_errors + 1;
                end
                cnt_arr[w_idx] = m_axis_tdata[15:8];
                pot_arr[w_idx] = $signed(m_axis_tdata[31:16]);
                w_idx = w_idx + 1;
                @(posedge clk);
            end
            @(negedge clk);
            m_axis_tready = 1'b0;

            // Argmax with residual-potential tie-breaker (mirrors upgraded driver.ipynb)
            max_cnt      = cnt_arr[0];
            max_pot      = pot_arr[0];
            pred_cnt_cls = 4'd0;
            pred_pot_cls = 4'd0;
            for (w_idx = 1; w_idx < 10; w_idx = w_idx + 1) begin
                if (cnt_arr[w_idx] > max_cnt) begin
                    max_cnt      = cnt_arr[w_idx];
                    pred_cnt_cls = w_idx[3:0];
                end
                if (pot_arr[w_idx] > max_pot) begin
                    max_pot      = pot_arr[w_idx];
                    pred_pot_cls = w_idx[3:0];
                end
            end
            final_pred = (max_cnt > 0) ? pred_cnt_cls : pred_pot_cls;
            if (final_pred == mnist_labels[img_idx][3:0]) begin
                correct_preds = correct_preds + 1;
            end
            $display("  Image %0d | True=%0d | Pred=%0d | Spikes=[%0d %0d %0d %0d %0d %0d %0d %0d %0d %0d]",
                     img_idx, mnist_labels[img_idx], final_pred,
                     cnt_arr[0], cnt_arr[1], cnt_arr[2], cnt_arr[3], cnt_arr[4],
                     cnt_arr[5], cnt_arr[6], cnt_arr[7], cnt_arr[8], cnt_arr[9]);
        end

        if (total_errors == 0) begin
            $display("\n[PASS] tb_layer: 100/100 telemetry words matched Python golden bit-exact! MNIST sample acc=%0d/%0d",
                     correct_preds, NUM_IMAGES);
        end else begin
            $display("\n[FAIL] tb_layer failed with %0d errors.", total_errors);
            $fatal(1, "tb_layer verification failed");
        end
        $finish;
    end
endmodule
