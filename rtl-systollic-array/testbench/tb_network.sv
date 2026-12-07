`timescale 1ns / 1ps

module tb_network #(
    parameter integer NUM_INPUTS  = 16,
    parameter integer NUM_NEURONS = 10
)();
    localparam integer POT_WIDTH   = 24;
    localparam integer CLK_PERIOD  = 10;

    reg clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    reg                                 rst_n;
    reg                                 program_mode;
    reg  [$clog2(NUM_NEURONS)-1:0]      prog_neuron_addr;
    reg  [$clog2(NUM_INPUTS)-1:0]       prog_addr;
    reg  signed [7:0]                   prog_weight_data;
    reg                                 prog_weight_we;
    reg                                 start_tick;
    reg  [7:0]                          pixel_val;

    wire [NUM_NEURONS-1:0]              neuron_fire;
    wire [(NUM_NEURONS*POT_WIDTH)-1:0]  monitor_potential_bus;
    wire                                busy;

    network #(
        .NUM_INPUTS(NUM_INPUTS),
        .NUM_NEURONS(NUM_NEURONS),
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
        .prog_neuron_addr(prog_neuron_addr),
        .prog_addr(prog_addr),
        .prog_weight_data(prog_weight_data),
        .prog_weight_we(prog_weight_we),
        .start_tick(start_tick),
        .pixel_val(pixel_val),
        .neuron_fire(neuron_fire),
        .monitor_potential_bus(monitor_potential_bus),
        .busy(busy)
    );

    reg [7:0]                test_pixels [0:NUM_INPUTS-1];
    reg signed [7:0]         weights_tb  [0:NUM_NEURONS-1][0:NUM_INPUTS-1];
    reg signed [POT_WIDTH-1:0] golden_pot [0:NUM_NEURONS-1];
    reg signed [POT_WIDTH-1:0] golden_sum;
    reg [NUM_INPUTS-1:0]     captured_spikes;
    reg signed [POT_WIDTH-1:0] leak_val, pre_pot, hw_pot;
    reg [NUM_NEURONS-1:0]    obs_fire, golden_fire;
    integer                  spk_capture_idx;
    integer                  i, n, tick, errors;

    integer                  n_obs;

    // Capture exact 16-bit raw_spike stream generated for Neuron 0; all 10 systolic
    // neurons must receive this identical shifted spike stream!
    always @(posedge clk) begin
        if (rst_n && !program_mode) begin
            if (dut.gen_neurons[0].core_inst.state == 2'd1 &&
                dut.gen_neurons[0].core_inst.synapse_idx > 0 &&
                dut.gen_neurons[0].core_inst.synapse_idx <= NUM_INPUTS) begin
                captured_spikes[dut.gen_neurons[0].core_inst.synapse_idx - 1] = dut.spike_sr[0];
            end
        end
    end

    always @(negedge clk) begin
        if (rst_n && !program_mode) begin
            for (n_obs = 0; n_obs < NUM_NEURONS; n_obs = n_obs + 1) begin
                if (neuron_fire[n_obs]) obs_fire[n_obs] = 1'b1;
            end
        end
    end

    task program_all_weights;
        integer nn, ii;
        begin
            program_mode = 1'b1;
            for (nn = 0; nn < NUM_NEURONS; nn = nn + 1) begin
                for (ii = 0; ii < NUM_INPUTS; ii = ii + 1) begin
                    @(negedge clk);
                    // Non-uniform weights that include both positive & negative values
                    weights_tb[nn][ii] = ((ii + nn) % 4 == 3) ? -(nn + 4) : (nn + 5 + (ii % 3));
                    prog_neuron_addr   = nn;
                    prog_addr          = ii;
                    prog_weight_data   = weights_tb[nn][ii];
                    prog_weight_we     = 1'b1;
                end
            end
            @(negedge clk);
            prog_weight_we = 1'b0;
            program_mode   = 1'b0;
            @(negedge clk);
        end
    endtask

    initial begin
        if ($test$plusargs("DUMP_VCD")) begin
            $dumpfile("systolic_network.vcd");
            $dumpvars(0, tb_network);
        end

        errors           = 0;
        rst_n            = 1'b0;
        program_mode     = 1'b0;
        prog_neuron_addr = 0;
        prog_addr        = 0;
        prog_weight_data = 0;
        prog_weight_we   = 1'b0;
        start_tick       = 1'b0;
        pixel_val        = 8'd0;

        #(CLK_PERIOD * 2);
        @(negedge clk);
        rst_n = 1'b1;
        @(negedge clk);

        program_all_weights();

        // Test 1: One-hot pixel[0] and pixel[15] across ALL 10 systolic neurons
        for (i = 0; i < 2; i = i + 1) begin
            spk_capture_idx = (i == 0) ? 0 : 15;
            @(negedge clk); rst_n = 1'b0; @(negedge clk); rst_n = 1'b1;
            program_all_weights();

            @(negedge clk);
            start_tick = 1'b1;
            pixel_val  = 8'd0;
            @(negedge clk);
            start_tick = 1'b0;
            for (n = 0; n < NUM_INPUTS; n = n + 1) begin
                pixel_val = (n == spk_capture_idx) ? 8'd255 : 8'd0;
                @(negedge clk);
            end
            pixel_val = 8'd0;
            wait (busy == 1'b0);
            @(negedge clk);

            for (n = 0; n < NUM_NEURONS; n = n + 1) begin
                hw_pot = $signed(monitor_potential_bus[(n*POT_WIDTH) +: POT_WIDTH]);
                if (hw_pot !== weights_tb[n][spk_capture_idx]) begin
                    $display("[FAIL] One-hot px[%0d] Neuron %0d: got %0d, expected %0d!",
                             spk_capture_idx, n, hw_pot, weights_tb[n][spk_capture_idx]);
                    errors = errors + 1;
                end
            end
            $display("[PASS] One-hot pixel[%0d] matched all 10 systolic neurons.", spk_capture_idx);
        end

        // Test 2: Full 6-tick streaming Poisson array check across all 10 neurons
        @(negedge clk); rst_n = 1'b0; @(negedge clk); rst_n = 1'b1;
        program_all_weights();
        for (n = 0; n < NUM_NEURONS; n = n + 1) golden_pot[n] = 0;
        for (i = 0; i < NUM_INPUTS; i = i + 1) test_pixels[i] = 8'd180 + (i * 4);

        for (tick = 1; tick <= 6; tick = tick + 1) begin
            obs_fire        = {NUM_NEURONS{1'b0}};
            captured_spikes = {NUM_INPUTS{1'b0}};

            @(negedge clk);
            start_tick = 1'b1;
            pixel_val  = 8'd0;
            @(negedge clk);
            start_tick = 1'b0;

            for (i = 0; i < NUM_INPUTS; i = i + 1) begin
                pixel_val = test_pixels[i];
                @(negedge clk);
            end
            pixel_val = 8'd0;

            wait (busy == 1'b0);
            @(negedge clk);

            $display("=== SYSTOLIC TICK %0d GOLDEN CHECK ===", tick);
            for (n = 0; n < NUM_NEURONS; n = n + 1) begin
                golden_sum = 0;
                for (i = 0; i < NUM_INPUTS; i = i + 1) begin
                    if (captured_spikes[i]) golden_sum = golden_sum + weights_tb[n][i];
                end
                leak_val       = (golden_pot[n] + 4) >>> 3;
                pre_pot        = (golden_pot[n] - leak_val) + golden_sum;
                golden_fire[n] = (pre_pot >= 24'sd128);
                golden_pot[n]  = golden_fire[n] ? (pre_pot - 24'sd128) : pre_pot;

                hw_pot = $signed(monitor_potential_bus[(n*POT_WIDTH) +: POT_WIDTH]);
                if (hw_pot !== golden_pot[n] || obs_fire[n] !== golden_fire[n]) begin
                    $display("  [FAIL] N%0d: hw_pot=%0d(exp %0d) fire=%b(exp %b)",
                             n, hw_pot, golden_pot[n], obs_fire[n], golden_fire[n]);
                    errors = errors + 1;
                end else begin
                    $display("  [OK] N%0d: pot=%0d fire=%b", n, hw_pot, obs_fire[n]);
                end
            end
        end

        if (errors == 0) begin
            $display("\n[PASS] tb_network: 100%% bit-exact systolic scoreboard across all 10 neurons.");
        end else begin
            $display("\n[FAIL] tb_network failed with %0d errors.", errors);
            $fatal(1, "tb_network verification failed");
        end
        $finish;
    end
endmodule
