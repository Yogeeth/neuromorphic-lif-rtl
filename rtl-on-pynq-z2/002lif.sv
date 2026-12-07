`timescale 1ns / 1ps

module lif_neuron #(
    parameter integer MAX_TIMESTAMPS   = 8,
    parameter signed [31:0] THRESHOLD  = 32'sd128,
    parameter integer LEAK_SHIFT       = 3,
    parameter integer SOFT_RESET       = 1,
    parameter integer USE_ROUNDED_LEAK = 1
)(
    input  wire        aclk,
    input  wire        aresetn,

    // AXI-Stream Slave (Receives MAC results from stochastic_mac)
    input  wire [31:0] s_axis_tdata,
    input  wire        s_axis_tvalid,
    output wire        s_axis_tready,
    input  wire        s_axis_tlast,

    // AXI-Stream Master (Sends packed telemetry: {pot_sat16, spike_count8, spike_train8})
    output wire [31:0] m_axis_tdata,
    output wire        m_axis_tvalid,
    input  wire        m_axis_tready,
    output wire        m_axis_tlast
);
    localparam integer TS_BITS = (MAX_TIMESTAMPS > 1) ? $clog2(MAX_TIMESTAMPS) : 1;
    localparam STATE_INTEGRATE = 1'b0;
    localparam STATE_SEND      = 1'b1;

    reg state;
    reg signed [31:0] potential;
    reg [TS_BITS-1:0] ts_count;
    reg [7:0]         spike_train;
    reg [7:0]         spike_count;

    localparam signed [31:0] ROUND_HALF = (USE_ROUNDED_LEAK && (LEAK_SHIFT > 0))
                                          ? (32'sd1 <<< (LEAK_SHIFT - 1))
                                          : 32'sd0;

    wire signed [31:0] pot_rounded          = potential + ROUND_HALF;
    wire signed [31:0] leak_shifted         = pot_rounded >>> LEAK_SHIFT;
    wire signed [31:0] leak_val             = (LEAK_SHIFT > 0) ? leak_shifted : 32'sd0;
    wire signed [31:0] leaked_potential     = potential - leak_val;
    wire signed [31:0] integrated_potential = leaked_potential + $signed(s_axis_tdata);

    wire signed [15:0] pot_sat16 = (potential > 32'sd32767)  ? 16'sd32767 :
                                   (potential < -32'sd32768) ? -16'sd32768 :
                                   potential[15:0];

    assign s_axis_tready = (state == STATE_INTEGRATE);
    assign m_axis_tvalid = (state == STATE_SEND);
    assign m_axis_tdata  = {pot_sat16, spike_count, spike_train};
    assign m_axis_tlast  = (state == STATE_SEND);

    always @(posedge aclk) begin
        if (!aresetn) begin
            state       <= STATE_INTEGRATE;
            potential   <= 32'sd0;
            ts_count    <= {TS_BITS{1'b0}};
            spike_train <= 8'd0;
            spike_count <= 8'd0;
        end else begin
            case (state)
                STATE_INTEGRATE: begin
                    if (s_axis_tvalid && s_axis_tready) begin
                        if (integrated_potential >= THRESHOLD) begin
                            potential   <= (SOFT_RESET != 0) ? (integrated_potential - THRESHOLD) : 32'sd0;
                            spike_train <= {spike_train[6:0], 1'b1};
                            spike_count <= spike_count + 8'd1;
                        end else begin
                            potential   <= integrated_potential;
                            spike_train <= {spike_train[6:0], 1'b0};
                        end

                        if (ts_count == MAX_TIMESTAMPS - 1) begin
                            state    <= STATE_SEND;
                            ts_count <= {TS_BITS{1'b0}};
                        end else begin
                            ts_count <= ts_count + 1'b1;
                        end
                    end
                end

                STATE_SEND: begin
                    if (m_axis_tvalid && m_axis_tready) begin
                        state       <= STATE_INTEGRATE;
                        potential   <= 32'sd0;
                        spike_train <= 8'd0;
                        spike_count <= 8'd0;
                    end
                end
            endcase
        end
    end
endmodule
