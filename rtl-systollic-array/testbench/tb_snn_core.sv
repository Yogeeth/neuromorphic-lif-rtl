`timescale 1ns / 1ps

module tb_snn_core();
    localparam integer NUM_INPUTS = 16;
    localparam integer POT_WIDTH  = 24;
    localparam integer CLK_PERIOD = 10;

    reg clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    // -------------------------------------------------------------------------
    // DUT 1: Default Soft-Reset + Rounded-Leak Core (THRESHOLD=128)
    // -------------------------------------------------------------------------
    reg                              rst_n;
    reg                              program_mode;
    reg  [$clog2(NUM_INPUTS)-1:0]    prog_addr;
    reg  signed [7:0]                prog_data;
    reg                              prog_wr_en;
    reg                              start_tick;
    reg                              spike;
    wire                             neuron_fire;
    wire signed [POT_WIDTH-1:0]      monitor_potential;
    wire                             busy;

    snn_core #(
        .NUM_INPUTS(NUM_INPUTS),
        .POT_WIDTH(POT_WIDTH),
        .THRESHOLD(24'sd128),
        .LEAK_SHIFT(3),
        .SOFT_RESET(1),
        .CLAMP_NEGATIVE(0),
        .USE_ROUNDED_LEAK(1)
    ) dut (
        .clk(clk),
        .rst_n(rst_n),
        .program_mode(program_mode),
        .prog_addr(prog_addr),
        .prog_data(prog_data),
        .prog_wr_en(prog_wr_en),
        .start_tick(start_tick),
        .spike(spike),
        .neuron_fire(neuron_fire),
        .monitor_potential(monitor_potential),
        .busy(busy)
    );

    // -------------------------------------------------------------------------
    // DUT 2: 784-Input MNIST Overflow Stress Core (verifies 24-bit headroom)
    // -------------------------------------------------------------------------
    reg                         big_prog_mode;
    reg  [9:0]                  big_prog_addr;
    reg  signed [7:0]           big_prog_data;
    reg                         big_prog_we;
    reg                         big_start;
    reg                         big_spike;
    wire                        big_fire;
    wire signed [POT_WIDTH-1:0] big_pot;
    wire                        big_busy;

    snn_core #(
        .NUM_INPUTS(784),
        .POT_WIDTH(POT_WIDTH),
        .THRESHOLD(24'sd200000),
        .LEAK_SHIFT(3),
        .SOFT_RESET(0),
        .CLAMP_NEGATIVE(1),
        .USE_ROUNDED_LEAK(1)
    ) dut_mnist_overflow (
        .clk(clk),
        .rst_n(rst_n),
        .program_mode(big_prog_mode),
        .prog_addr(big_prog_addr),
        .prog_data(big_prog_data),
        .prog_wr_en(big_prog_we),
        .start_tick(big_start),
        .spike(big_spike),
        .neuron_fire(big_fire),
        .monitor_potential(big_pot),
        .busy(big_busy)
    );

    reg spike_train [0:NUM_INPUTS-1];
    reg signed [7:0] weights_tb [0:NUM_INPUTS-1];
    reg signed [POT_WIDTH-1:0] golden_pot;
    reg signed [POT_WIDTH-1:0] golden_sum;
    reg signed [POT_WIDTH-1:0] leak_val, pre_pot;
    reg golden_fire;
    integer i, tick_count, errors;
    reg observed_fire;

    // Drive aligned spike cleanly for dut
    always @(*) begin
        if (dut.state == 2'd1 && dut.synapse_idx > 0 && dut.synapse_idx <= NUM_INPUTS) begin
            spike = spike_train[dut.synapse_idx - 1];
        end else begin
            spike = 1'b0;
        end
    end

    always @(negedge clk) begin
        if (neuron_fire) observed_fire = 1'b1;
    end

    initial begin
        errors        = 0;
        rst_n         = 1'b0;
        program_mode  = 1'b0;
        prog_addr     = 0;
        prog_data     = 0;
        prog_wr_en    = 1'b0;
        start_tick    = 1'b0;

        big_prog_mode = 1'b0;
        big_prog_addr = 0;
        big_prog_data = 0;
        big_prog_we   = 1'b0;
        big_start     = 1'b0;
        big_spike     = 1'b1;

        #(CLK_PERIOD * 2);
        @(negedge clk);
        rst_n = 1'b1;
        @(negedge clk);

        // Program mixed signed weights on negedge clk (ZERO race condition!)
        // Even synapses: +(i + 10); Odd synapses: -(i + 2)
        program_mode = 1'b1;
        for (i = 0; i < NUM_INPUTS; i = i + 1) begin
            @(negedge clk);
            weights_tb[i] = (i % 2 == 0) ? (i + 10) : -(i + 2);
            prog_addr     = i;
            prog_data     = weights_tb[i];
            prog_wr_en    = 1'b1;
        end
        @(negedge clk);
        prog_wr_en   = 1'b0;
        program_mode = 1'b0;
        @(negedge clk);

        // Tick 1 & 2: Excitatory dominant (even spikes -> +sum), crosses THRESHOLD=128
        // Tick 3: Inhibitory dominant (odd spikes -> -sum), verifies signed subtraction
        golden_pot = 0;
        for (tick_count = 1; tick_count <= 4; tick_count = tick_count + 1) begin
            for (i = 0; i < NUM_INPUTS; i = i + 1) begin
                if (tick_count == 3)
                    spike_train[i] = (i % 2 == 1) ? 1'b1 : 1'b0;
                else
                    spike_train[i] = (i % 2 == 0) ? 1'b1 : 1'b0;
            end

            golden_sum = 0;
            for (i = 0; i < NUM_INPUTS; i = i + 1) begin
                if (spike_train[i]) golden_sum = golden_sum + weights_tb[i];
            end
            leak_val   = (golden_pot + 4) >>> 3;
            pre_pot    = (golden_pot - leak_val) + golden_sum;
            golden_fire = (pre_pot >= 24'sd128);
            golden_pot  = golden_fire ? (pre_pot - 24'sd128) : pre_pot;

            observed_fire = 1'b0;
            @(negedge clk);
            start_tick = 1'b1;
            @(negedge clk);
            start_tick = 1'b0;

            wait (busy == 1'b0);
            @(negedge clk);

            if (dut.current_sum !== golden_sum || monitor_potential !== golden_pot || observed_fire !== golden_fire) begin
                $display("[FAIL] tb_snn_core Tick %0d: sum=%0d(exp %0d) pot=%0d(exp %0d) fire=%b(exp %b)",
                         tick_count, dut.current_sum, golden_sum, monitor_potential, golden_pot, observed_fire, golden_fire);
                errors = errors + 1;
            end else begin
                $display("[PASS] tb_snn_core Tick %0d: sum=%0d, pot=%0d, fire=%b",
                         tick_count, dut.current_sum, monitor_potential, observed_fire);
            end
        end

        // Program & run 784-input worst-case positive sum (+127 * 784 = +99,568)
        big_prog_mode = 1'b1;
        for (i = 0; i < 784; i = i + 1) begin
            @(negedge clk);
            big_prog_addr = i[9:0];
            big_prog_data = 8'sd127;
            big_prog_we   = 1'b1;
        end
        @(negedge clk);
        big_prog_we   = 1'b0;
        big_prog_mode = 1'b0;
        @(negedge clk);

        big_start = 1'b1;
        @(negedge clk);
        big_start = 1'b0;
        wait (big_busy == 1'b0);
        @(negedge clk);

        if (big_pot !== 24'sd99568) begin
            $display("[FAIL] 784-input overflow stress expected 99568, got %0d!", big_pot);
            errors = errors + 1;
        end else begin
            $display("[PASS] 784-input stress test exact: sum=%0d (no int16 overflow).", big_pot);
        end

        if (errors == 0) begin
            $display("\n[PASS] tb_snn_core: All self-checking assertions passed.");
        end else begin
            $fatal(1, "tb_snn_core failed");
        end
        $finish;
    end
endmodule
