`timescale 1ns / 1ps

module tb_snn_top();
    localparam integer NUM_INPUTS = 16;
    localparam integer POT_WIDTH  = 24;
    localparam integer CLK_PERIOD = 10;

    reg clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    reg                          rst_n;
    reg                          program_mode;
    reg  [$clog2(NUM_INPUTS)-1:0] prog_addr;
    reg  signed [7:0]            prog_weight_data;
    reg                          prog_weight_we;
    reg                          start_tick;
    reg  [7:0]                   pixel_val;

    wire                         neuron_fire;
    wire signed [POT_WIDTH-1:0]  monitor_potential;
    wire                         busy;

    snn_top #(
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
        .prog_weight_data(prog_weight_data),
        .prog_weight_we(prog_weight_we),
        .start_tick(start_tick),
        .pixel_val(pixel_val),
        .neuron_fire(neuron_fire),
        .monitor_potential(monitor_potential),
        .busy(busy)
    );

    reg [7:0]         test_pixels [0:NUM_INPUTS-1];
    reg signed [7:0]  weights_tb  [0:NUM_INPUTS-1];
    reg signed [POT_WIDTH-1:0] golden_pot, golden_sum, leak_val, pre_pot;
    reg               golden_fire, obs_fire;
    integer           i, j, tick, errors;

    // Capture exact 1-bit spikes at core boundary and sample fire on negedge
    always @(posedge clk) begin
        if (rst_n && !program_mode && (dut.core_inst.state == 2'd1) && (dut.core_inst.synapse_idx > 0)) begin
            if (dut.core_inst.spike) begin
                golden_sum = golden_sum + weights_tb[dut.core_inst.synapse_idx - 1];
            end
        end
    end

    always @(negedge clk) begin
        if (neuron_fire) obs_fire = 1'b1;
    end

    task reset_and_program_distinct;
        integer k;
        begin
            rst_n        = 1'b0;
            program_mode = 1'b0;
            prog_weight_we = 1'b0;
            start_tick   = 1'b0;
            pixel_val    = 8'd0;
            #(CLK_PERIOD * 2);
            @(negedge clk);
            rst_n = 1'b1;
            @(negedge clk);

            program_mode = 1'b1;
            for (k = 0; k < NUM_INPUTS; k = k + 1) begin
                @(negedge clk);
                weights_tb[k]    = (k + 1) * 5; // 5, 10, ..., 80
                prog_addr        = k;
                prog_weight_data = weights_tb[k];
                prog_weight_we   = 1'b1;
            end
            @(negedge clk);
            prog_weight_we = 1'b0;
            program_mode   = 1'b0;
            @(negedge clk);
        end
    endtask

    task run_one_hot_check(input integer hot_idx);
        integer k;
        begin
            reset_and_program_distinct();
            golden_sum = 0;
            @(negedge clk);
            start_tick = 1'b1;
            pixel_val  = 8'd0;
            @(negedge clk);
            start_tick = 1'b0;
            for (k = 0; k < NUM_INPUTS; k = k + 1) begin
                pixel_val = (k == hot_idx) ? 8'd255 : 8'd0;
                @(negedge clk);
            end
            pixel_val = 8'd0;
            wait (busy == 1'b0);
            @(negedge clk);
            if (monitor_potential !== weights_tb[hot_idx]) begin
                $display("[FAIL] One-hot pixel %0d alignment error: got %0d, expected %0d!",
                         hot_idx, monitor_potential, weights_tb[hot_idx]);
                errors = errors + 1;
            end else begin
                $display("[PASS] One-hot pixel %0d aligned cleanly: weight=%0d, pot=%0d.",
                         hot_idx, weights_tb[hot_idx], monitor_potential);
            end
        end
    endtask

    initial begin
        errors = 0;

        // Test 1: One-hot pixel alignment proves 0-cycle drop / 1-cycle shift is fixed!
        run_one_hot_check(0);
        run_one_hot_check(1);
        run_one_hot_check(15);

        // Test 2: Multi-tick streaming Poisson verification with non-uniform pixels & weights
        reset_and_program_distinct();
        for (i = 0; i < NUM_INPUTS; i = i + 1) begin
            test_pixels[i] = 8'd100 + (i * 10);
        end

        golden_pot = 0;
        for (tick = 1; tick <= 6; tick = tick + 1) begin
            golden_sum = 0;
            obs_fire   = 1'b0;
            @(negedge clk);
            start_tick = 1'b1;
            pixel_val  = 8'd0;
            @(negedge clk);
            start_tick = 1'b0;

            for (j = 0; j < NUM_INPUTS; j = j + 1) begin
                pixel_val = test_pixels[j];
                @(negedge clk);
            end
            pixel_val = 8'd0;

            wait (busy == 1'b0);
            @(negedge clk);

            leak_val    = (golden_pot + 4) >>> 3;
            pre_pot     = (golden_pot - leak_val) + golden_sum;
            golden_fire = (pre_pot >= 24'sd128);
            golden_pot  = golden_fire ? (pre_pot - 24'sd128) : pre_pot;

            if (monitor_potential !== golden_pot || obs_fire !== golden_fire) begin
                $display("[FAIL] Streaming Tick %0d mismatch: pot=%0d(exp %0d) fire=%b(exp %b)",
                         tick, monitor_potential, golden_pot, obs_fire, golden_fire);
                errors = errors + 1;
            end else begin
                $display("[PASS] Streaming Tick %0d: sum=%0d, pot=%0d, fire=%b",
                         tick, golden_sum, monitor_potential, obs_fire);
            end
        end

        if (errors == 0) begin
            $display("\n[PASS] tb_snn_top: All alignment and streaming assertions passed.");
        end else begin
            $fatal(1, "tb_snn_top failed");
        end
        $finish;
    end
endmodule
