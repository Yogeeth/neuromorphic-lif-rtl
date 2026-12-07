`timescale 1ns / 1ps

module xor_shift_rng #(
    parameter [31:0] SEED = 32'd2463534242
)(
    input  wire       clk,
    input  wire       rst_n,
    output reg  [7:0] random_out
);
    localparam [31:0] SAFE_SEED = (SEED == 32'd0) ? 32'd2463534242 : SEED;

    reg [31:0] state;

    wire [31:0] shift1 = state ^ (state << 13);
    wire [31:0] shift2 = shift1 ^ (shift1 >> 17);
    wire [31:0] shift3 = shift2 ^ (shift2 << 5);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= SAFE_SEED;
            random_out <= 8'd0;
        end else begin
            state      <= shift3;
            random_out <= shift3[7:0];
        end
    end
endmodule
