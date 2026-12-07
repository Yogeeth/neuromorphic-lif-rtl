`timescale 1ns / 1ps

module stochastic_mac #(
    parameter        ROM_FILE   = "weight_0.mem",
    parameter [15:0] LFSR_SEED  = 16'hBFB6,
    parameter integer NUM_PIXELS = 784
)(
    input  wire        aclk,
    input  wire        aresetn,

    // AXI-Stream Slave (Receives pixels from PS via DMA)
    input  wire [31:0] s_axis_tdata,
    input  wire        s_axis_tvalid,
    output wire        s_axis_tready,
    input  wire        s_axis_tlast,

    // AXI-Stream Master (Sends accumulated weighted sum to LIF neuron)
    output wire [31:0] m_axis_tdata,
    output wire        m_axis_tvalid,
    input  wire        m_axis_tready,
    output wire        m_axis_tlast
);
    localparam integer ADDR_WIDTH = $clog2(NUM_PIXELS);
    localparam [15:0]  SAFE_SEED  = (LFSR_SEED == 16'd0) ? 16'hACE1 : LFSR_SEED;

    localparam STATE_RECV = 1'b0;
    localparam STATE_SEND = 1'b1;

    reg state;
    reg signed [31:0] accumulator;
    reg [ADDR_WIDTH-1:0] pixel_count;
    reg [15:0] lfsr;

    // Synchronous single-port Block ROM with zero-wait next-address prefetch
    (* rom_style = "block" *) reg signed [15:0] weight_rom [0:NUM_PIXELS-1];
    reg signed [15:0] weight_val;

    initial begin
        $readmemh(ROM_FILE, weight_rom);
    end

    wire recv_fire = (state == STATE_RECV) && s_axis_tvalid && s_axis_tready;
    wire end_of_batch = (pixel_count == NUM_PIXELS - 1) || s_axis_tlast;
    wire [ADDR_WIDTH-1:0] next_rom_addr = (!aresetn) ? {ADDR_WIDTH{1'b0}} :
                                          (recv_fire ? (end_of_batch ? {ADDR_WIDTH{1'b0}} : (pixel_count + 1'b1))
                                                     : pixel_count);

    always @(posedge aclk) begin
        weight_val <= weight_rom[next_rom_addr];
    end

    // Maximal-length 16-bit LFSR: x^16 + x^14 + x^13 + x^11 + 1 (period 65,535 >> 784)
    wire lfsr_feedback = lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10];
    wire [15:0] next_lfsr = {lfsr[14:0], lfsr_feedback};

    // Unbiased Bernoulli comparison: 0 -> 0%, 255 -> 100%, x -> x/256
    wire spike_gen = (s_axis_tdata[7:0] == 8'd255) || (s_axis_tdata[7:0] > next_lfsr[7:0]);
    wire signed [31:0] weight_ext = {{16{weight_val[15]}}, weight_val};

    assign s_axis_tready = (state == STATE_RECV);
    assign m_axis_tvalid = (state == STATE_SEND);
    assign m_axis_tlast  = (state == STATE_SEND);
    assign m_axis_tdata  = accumulator;

    always @(posedge aclk) begin
        if (!aresetn) begin
            state       <= STATE_RECV;
            accumulator <= 32'sd0;
            pixel_count <= {ADDR_WIDTH{1'b0}};
            lfsr        <= SAFE_SEED;
        end else begin
            case (state)
                STATE_RECV: begin
                    if (recv_fire) begin
                        lfsr <= next_lfsr;
                        if (spike_gen) begin
                            accumulator <= accumulator + weight_ext;
                        end

                        if (end_of_batch) begin
                            pixel_count <= {ADDR_WIDTH{1'b0}};
                            state       <= STATE_SEND;
                        end else begin
                            pixel_count <= pixel_count + 1'b1;
                        end
                    end
                end

                STATE_SEND: begin
                    if (m_axis_tready && m_axis_tvalid) begin
                        state       <= STATE_RECV;
                        accumulator <= 32'sd0;
                    end
                end
            endcase
        end
    end
endmodule
