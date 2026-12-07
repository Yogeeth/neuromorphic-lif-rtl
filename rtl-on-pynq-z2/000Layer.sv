`timescale 1ns / 1ps
// =============================================================================
//  layer - 10-neuron SNN layer for Xilinx Zynq-7000 (PYNQ-Z2) AXI-Stream DMA
//
//  Data flow:
//    DMA --> [broadcast] --> MAC[0..9] --> LIF[0..9] --> [serialize] --> DMA
//
//  PS sends MAX_TIMESTAMPS batches of NUM_PIXELS; after the final batch the
//  serializer streams 10 x 32-bit telemetry words back to DMA (neuron 0..9):
//    bits [7:0]   = trailing 8-timestep binary spike history (legacy compatible)
//    bits [15:8]  = exact 8-bit spike count over all MAX_TIMESTAMPS steps
//    bits [31:16] = signed 16-bit residual membrane potential (silent tie-break)
// =============================================================================
module layer #(
    parameter integer MAX_TIMESTAMPS   = 8,
    parameter signed [31:0] THRESHOLD  = 32'sd128,
    parameter integer LEAK_SHIFT       = 3,
    parameter integer SOFT_RESET       = 1,
    parameter integer USE_ROUNDED_LEAK = 1,
    parameter integer NUM_PIXELS       = 784,
    parameter ROM_0 = "weight_0.mem",
    parameter ROM_1 = "weight_1.mem",
    parameter ROM_2 = "weight_2.mem",
    parameter ROM_3 = "weight_3.mem",
    parameter ROM_4 = "weight_4.mem",
    parameter ROM_5 = "weight_5.mem",
    parameter ROM_6 = "weight_6.mem",
    parameter ROM_7 = "weight_7.mem",
    parameter ROM_8 = "weight_8.mem",
    parameter ROM_9 = "weight_9.mem"
)(
    input  wire        aclk,
    input  wire        aresetn,

    // AXI-Stream Slave - pixel stream in (broadcast to all 10 MACs)
    input  wire [31:0] s_axis_tdata,
    input  wire        s_axis_tvalid,
    output wire        s_axis_tready,
    input  wire        s_axis_tlast,

    // AXI-Stream Master - 10 serialized 32-bit neuron outputs per frame
    output wire [31:0] m_axis_tdata,
    output wire        m_axis_tvalid,
    input  wire        m_axis_tready,
    output wire        m_axis_tlast
);
    localparam integer NUM_NEURONS = 10;

    wire [NUM_NEURONS-1:0] mac_s_tready;
    wire [31:0]            mac_m_tdata  [0:NUM_NEURONS-1];
    wire [NUM_NEURONS-1:0] mac_m_tvalid;
    wire [NUM_NEURONS-1:0] mac_m_tready;
    wire [NUM_NEURONS-1:0] mac_m_tlast;

    wire [31:0]            lif_m_tdata  [0:NUM_NEURONS-1];
    wire [NUM_NEURONS-1:0] lif_m_tvalid;
    wire [NUM_NEURONS-1:0] lif_m_tready;
    wire [NUM_NEURONS-1:0] lif_m_tlast;

    // Serializer state declared before combinational mux usage
    reg        sending;
    reg [3:0]  send_idx;
    reg [31:0] mux_tdata;
    reg        mux_tvalid;

    assign s_axis_tready = &mac_s_tready;

    // Decorrelated maximal-length 16-bit LFSR seeds across the 10 neurons
    function automatic [15:0] get_seed(input integer idx);
        case (idx)
            0:       get_seed = 16'hBFB6;
            1:       get_seed = 16'h8A4F;
            2:       get_seed = 16'h96E4;
            3:       get_seed = 16'hE1BD;
            4:       get_seed = 16'hCC52;
            5:       get_seed = 16'hD8EB;
            6:       get_seed = 16'h2B80;
            7:       get_seed = 16'h3659;
            8:       get_seed = 16'h02EE;
            default: get_seed = 16'h6D87;
        endcase
    endfunction

    // Macro helper to bind per-neuron ROM_X cleanly for Vivado + Icarus Verilog
`define INST_NEURON(IDX, ROM_PARAM) \
    stochastic_mac #( \
        .ROM_FILE(ROM_PARAM), \
        .LFSR_SEED(get_seed(IDX)), \
        .NUM_PIXELS(NUM_PIXELS) \
    ) u_mac_``IDX ( \
        .aclk(aclk), .aresetn(aresetn), \
        .s_axis_tdata(s_axis_tdata), .s_axis_tvalid(s_axis_tvalid), \
        .s_axis_tready(mac_s_tready[IDX]), .s_axis_tlast(s_axis_tlast), \
        .m_axis_tdata(mac_m_tdata[IDX]), .m_axis_tvalid(mac_m_tvalid[IDX]), \
        .m_axis_tready(mac_m_tready[IDX]), .m_axis_tlast(mac_m_tlast[IDX]) \
    ); \
    lif_neuron #( \
        .MAX_TIMESTAMPS(MAX_TIMESTAMPS), \
        .THRESHOLD(THRESHOLD), \
        .LEAK_SHIFT(LEAK_SHIFT), \
        .SOFT_RESET(SOFT_RESET), \
        .USE_ROUNDED_LEAK(USE_ROUNDED_LEAK) \
    ) u_lif_``IDX ( \
        .aclk(aclk), .aresetn(aresetn), \
        .s_axis_tdata(mac_m_tdata[IDX]), .s_axis_tvalid(mac_m_tvalid[IDX]), \
        .s_axis_tready(mac_m_tready[IDX]), .s_axis_tlast(mac_m_tlast[IDX]), \
        .m_axis_tdata(lif_m_tdata[IDX]), .m_axis_tvalid(lif_m_tvalid[IDX]), \
        .m_axis_tready(lif_m_tready[IDX]), .m_axis_tlast(lif_m_tlast[IDX]) \
    );

    `INST_NEURON(0, ROM_0)
    `INST_NEURON(1, ROM_1)
    `INST_NEURON(2, ROM_2)
    `INST_NEURON(3, ROM_3)
    `INST_NEURON(4, ROM_4)
    `INST_NEURON(5, ROM_5)
    `INST_NEURON(6, ROM_6)
    `INST_NEURON(7, ROM_7)
    `INST_NEURON(8, ROM_8)
    `INST_NEURON(9, ROM_9)
`undef INST_NEURON

    always @(*) begin
        if (send_idx < NUM_NEURONS) begin
            mux_tdata  = lif_m_tdata[send_idx];
            mux_tvalid = lif_m_tvalid[send_idx];
        end else begin
            mux_tdata  = 32'd0;
            mux_tvalid = 1'b0;
        end
    end

    assign m_axis_tdata  = mux_tdata;
    assign m_axis_tvalid = sending & mux_tvalid;
    assign m_axis_tlast  = sending & (send_idx == 4'd9);

    genvar k;
    generate
        for (k = 0; k < NUM_NEURONS; k = k + 1) begin : gen_ready
            assign lif_m_tready[k] = sending & (send_idx == k) & m_axis_tready;
        end
    endgenerate

    always @(posedge aclk) begin
        if (!aresetn) begin
            sending  <= 1'b0;
            send_idx <= 4'd0;
        end else if (!sending) begin
            if (&lif_m_tvalid) begin
                sending  <= 1'b1;
                send_idx <= 4'd0;
            end
        end else if (m_axis_tready && mux_tvalid) begin
            if (send_idx == 4'd9) begin
                sending  <= 1'b0;
                send_idx <= 4'd0;
            end else begin
                send_idx <= send_idx + 1'b1;
            end
        end
    end
endmodule
