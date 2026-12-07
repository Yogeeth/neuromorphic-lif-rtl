`timescale 1ns / 1ps

module network #(
    parameter integer NUM_INPUTS       = 256,
    parameter integer NUM_NEURONS      = 10,
    parameter integer POT_WIDTH        = 24,
    parameter signed [POT_WIDTH-1:0] THRESHOLD = 24'sd128,
    parameter integer LEAK_SHIFT       = 3,
    parameter integer SOFT_RESET       = 1,
    parameter integer CLAMP_NEGATIVE   = 0,
    parameter integer USE_ROUNDED_LEAK = 1
)(
    input  wire                                 clk,
    input  wire                                 rst_n,

    // Programming interface
    input  wire                                 program_mode,
    input  wire [$clog2(NUM_NEURONS)-1:0]       prog_neuron_addr,
    input  wire [$clog2(NUM_INPUTS)-1:0]        prog_addr,
    input  wire signed [7:0]                    prog_weight_data,
    input  wire                                 prog_weight_we,

    // Inference interface (start_tick=1 on cycle k, pixel_val[0..N-1] on cycles k+1..k+N)
    input  wire                                 start_tick,
    input  wire [7:0]                           pixel_val,

    // Outputs
    output wire [NUM_NEURONS-1:0]               neuron_fire,
    output wire [(NUM_NEURONS*POT_WIDTH)-1:0]   monitor_potential_bus,
    output wire                                 busy
);
    wire [7:0]             rng_val;
    wire                   raw_spike;

    reg  [NUM_NEURONS-1:0] spike_sr;
    reg  [NUM_NEURONS-1:0] start_tick_sr;
    wire [NUM_NEURONS-1:0] busy_array;

    assign busy = |busy_array;

    // 255 fires 100%, 0 fires 0%, intermediate p fires p/256
    assign raw_spike = (pixel_val == 8'd255) || (pixel_val > rng_val);

    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            spike_sr      <= {NUM_NEURONS{1'b0}};
            start_tick_sr <= {NUM_NEURONS{1'b0}};
        end else begin
            spike_sr[0]      <= raw_spike;
            start_tick_sr[0] <= start_tick;

            for (i = 1; i < NUM_NEURONS; i = i + 1) begin
                spike_sr[i]      <= spike_sr[i-1];
                start_tick_sr[i] <= start_tick_sr[i-1];
            end
        end
    end

    xor_shift_rng rng_inst (
        .clk(clk),
        .rst_n(rst_n),
        .random_out(rng_val)
    );

    genvar n;
    generate
        for (n = 0; n < NUM_NEURONS; n = n + 1) begin : gen_neurons
            wire local_we = (program_mode && (prog_neuron_addr == n)) ? prog_weight_we : 1'b0;
            wire local_start_tick = (n == 0) ? start_tick : start_tick_sr[n-1];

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
                .prog_wr_en(local_we),
                .start_tick(local_start_tick),
                .spike(spike_sr[n]),
                .neuron_fire(neuron_fire[n]),
                .monitor_potential(monitor_potential_bus[(n*POT_WIDTH) +: POT_WIDTH]),
                .busy(busy_array[n])
            );
        end
    endgenerate
endmodule
