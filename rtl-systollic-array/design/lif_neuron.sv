`timescale 1ns / 1ps

module lif_neuron #(
    parameter integer POT_WIDTH        = 24,
    parameter signed [POT_WIDTH-1:0] THRESHOLD = 24'sd128,
    parameter integer LEAK_SHIFT       = 3,
    parameter integer SOFT_RESET       = 1,
    parameter integer CLAMP_NEGATIVE   = 0,
    parameter integer USE_ROUNDED_LEAK = 1
)(
    input  wire                        clk,
    input  wire                        rst_n,
    input  wire                        update_enable,
    input  wire signed [POT_WIDTH-1:0] input_sum,
    output reg                         fire,
    output reg  signed [POT_WIDTH-1:0] potential
);
    localparam signed [POT_WIDTH:0] THRESH_EXT = {THRESHOLD[POT_WIDTH-1], THRESHOLD};
    localparam signed [POT_WIDTH:0] ZERO_EXT   = {(POT_WIDTH+1){1'b0}};
    localparam signed [POT_WIDTH:0] ROUND_HALF = (USE_ROUNDED_LEAK && (LEAK_SHIFT > 0))
                                                 ? $signed({{POT_WIDTH{1'b0}}, 1'b1} <<< (LEAK_SHIFT - 1))
                                                 : ZERO_EXT;

    wire signed [POT_WIDTH:0] pot_ext     = {potential[POT_WIDTH-1], potential};
    wire signed [POT_WIDTH:0] pot_rounded = pot_ext + ROUND_HALF;
    wire signed [POT_WIDTH:0] shifted     = pot_rounded >>> LEAK_SHIFT;
    wire signed [POT_WIDTH:0] leak_val    = (LEAK_SHIFT > 0) ? shifted : ZERO_EXT;
    wire signed [POT_WIDTH:0] sum_ext     = {input_sum[POT_WIDTH-1], input_sum};
    wire signed [POT_WIDTH:0] calc_potential = pot_ext - leak_val + sum_ext;
    wire signed [POT_WIDTH:0] post_soft      = calc_potential - THRESH_EXT;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            potential <= {POT_WIDTH{1'b0}};
            fire      <= 1'b0;
        end else if (update_enable) begin
            if (calc_potential >= THRESH_EXT) begin
                fire <= 1'b1;
                if (SOFT_RESET != 0) begin
                    potential <= post_soft[POT_WIDTH-1:0];
                end else begin
                    potential <= {POT_WIDTH{1'b0}};
                end
            end else if ((CLAMP_NEGATIVE != 0) && (calc_potential < 0)) begin
                fire      <= 1'b0;
                potential <= {POT_WIDTH{1'b0}};
            end else begin
                fire      <= 1'b0;
                potential <= calc_potential[POT_WIDTH-1:0];
            end
        end else begin
            fire <= 1'b0;
        end
    end
endmodule
