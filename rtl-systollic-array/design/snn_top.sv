`timescale 1ns / 1ps

module snn_top #(
    parameter integer NUM_INPUTS       = 256,
    parameter integer POT_WIDTH        = 24,
    parameter signed [POT_WIDTH-1:0] THRESHOLD = 24'sd128,
    parameter integer LEAK_SHIFT       = 3,
    parameter integer SOFT_RESET       = 1,
    parameter integer CLAMP_NEGATIVE   = 0,
    parameter integer USE_ROUNDED_LEAK = 1
)(
    input  wire                          clk,
    input  wire                          rst_n,

    // Programming Interface (Weights Only)
    input  wire                          program_mode,
    input  wire [$clog2(NUM_INPUTS)-1:0] prog_addr,
    input  wire signed [7:0]             prog_weight_data,
    input  wire                          prog_weight_we,

    // Inference Interface (Streaming)
    // Timing contract: drive start_tick=1 for 1 cycle, then stream pixel[0..NUM_INPUTS-1]
    // starting on the following cycle (matches network_top.sv exactly).
    input  wire                          start_tick,
    input  wire [7:0]                    pixel_val,

    output wire                          neuron_fire,
    output wire signed [POT_WIDTH-1:0]   monitor_potential,
    output wire                          busy
);
    wire [7:0] rng_val;
    wire       raw_spike;
    reg        current_spike;

    // 255 fires 100%, 0 fires 0%, intermediate p fires p/256
    assign raw_spike = (pixel_val == 8'd255) || (pixel_val > rng_val);

    // 1-cycle spike register aligns pixel[k] with synchronous BRAM read weight[k]
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            current_spike <= 1'b0;
        end else begin
            current_spike <= raw_spike;
        end
    end

    xor_shift_rng rng_inst (
        .clk(clk),
        .rst_n(rst_n),
        .random_out(rng_val)
    );

    snn_core #(
        .NUM_INPUTS(NUM_INPUTS),
        .POT_WIDTH(POT_WIDTH),
        .THRESHOLD(THRESHOLD),
        .LEAK_SHIFT(LEAK_SHIFT),
        .SOFT_RESET(SOFT_RESET),
        .CLAMP_NEGATIVE(CLAMP_NEGATIVE),
        .USE_ROUNDED_LEAK(USE_ROUNDED_LEAK)
    ) core_inst (
        .clk(clk),
        .rst_n(rst_n),
        .program_mode(program_mode),
        .prog_addr(prog_addr),
        .prog_data(prog_weight_data),
        .prog_wr_en(prog_weight_we),
        .start_tick(start_tick),
        .spike(current_spike),
        .neuron_fire(neuron_fire),
        .monitor_potential(monitor_potential),
        .busy(busy)
    );
endmodule
