`timescale 1ns / 1ps

module snn_core #(
    parameter integer NUM_INPUTS       = 256,
    parameter integer POT_WIDTH        = 24,
    parameter signed [POT_WIDTH-1:0] THRESHOLD = 24'sd128,
    parameter integer LEAK_SHIFT       = 3,
    parameter integer SOFT_RESET       = 1,
    parameter integer CLAMP_NEGATIVE   = 0,
    parameter integer USE_ROUNDED_LEAK = 1
)(
    input  wire                              clk,
    input  wire                              rst_n,

    // User Programming Interface (1 = program weights, 0 = inference)
    input  wire                              program_mode,
    input  wire [$clog2(NUM_INPUTS)-1:0]     prog_addr,
    input  wire signed [7:0]                 prog_data,
    input  wire                              prog_wr_en,

    // Inference Interface
    input  wire                              start_tick,
    input  wire                              spike,
    output wire                              neuron_fire,
    output wire signed [POT_WIDTH-1:0]       monitor_potential,
    output reg                               busy
);
    localparam integer ADDR_WIDTH = $clog2(NUM_INPUTS);

    reg  [ADDR_WIDTH:0]       synapse_idx;
    reg  signed [POT_WIDTH-1:0] current_sum;

    wire signed [7:0]         weight_from_ram;
    reg                       lif_update_en;

    wire [ADDR_WIDTH-1:0]     ram_read_addr = (synapse_idx < NUM_INPUTS) ? synapse_idx[ADDR_WIDTH-1:0] : {ADDR_WIDTH{1'b0}};
    wire [ADDR_WIDTH-1:0]     ram_addr_mux  = program_mode ? prog_addr : ram_read_addr;
    wire                      ram_we_mux    = program_mode ? prog_wr_en : 1'b0;

    synaptic_ram #(
        .NUM_SYNAPSES(NUM_INPUTS),
        .WEIGHT_WIDTH(8)
    ) syn_ram_inst (
        .clk(clk),
        .write_enable(ram_we_mux),
        .address(ram_addr_mux),
        .data_in(prog_data),
        .weight_out(weight_from_ram)
    );

    lif_neuron #(
        .POT_WIDTH(POT_WIDTH),
        .THRESHOLD(THRESHOLD),
        .LEAK_SHIFT(LEAK_SHIFT),
        .SOFT_RESET(SOFT_RESET),
        .CLAMP_NEGATIVE(CLAMP_NEGATIVE),
        .USE_ROUNDED_LEAK(USE_ROUNDED_LEAK)
    ) neuron_inst (
        .clk(clk),
        .rst_n(rst_n),
        .update_enable(lif_update_en),
        .input_sum(current_sum),
        .fire(neuron_fire),
        .potential(monitor_potential)
    );

    localparam [1:0] STATE_IDLE    = 2'd0;
    localparam [1:0] STATE_PROCESS = 2'd1;
    localparam [1:0] STATE_UPDATE  = 2'd2;
    reg [1:0] state;

    wire signed [POT_WIDTH-1:0] weight_ext = {{(POT_WIDTH-8){weight_from_ram[7]}}, weight_from_ram};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state         <= STATE_IDLE;
            synapse_idx   <= {(ADDR_WIDTH+1){1'b0}};
            current_sum   <= {POT_WIDTH{1'b0}};
            busy          <= 1'b0;
            lif_update_en <= 1'b0;
        end else if (program_mode) begin
            state         <= STATE_IDLE;
            synapse_idx   <= {(ADDR_WIDTH+1){1'b0}};
            current_sum   <= {POT_WIDTH{1'b0}};
            busy          <= 1'b0;
            lif_update_en <= 1'b0;
        end else begin
            lif_update_en <= 1'b0;

            case (state)
                STATE_IDLE: begin
                    busy <= 1'b0;
                    if (start_tick) begin
                        state       <= STATE_PROCESS;
                        synapse_idx <= {(ADDR_WIDTH+1){1'b0}};
                        current_sum <= {POT_WIDTH{1'b0}};
                        busy        <= 1'b1;
                    end
                end

                STATE_PROCESS: begin
                    // Accumulate aligned spike[k] with weight_from_ram (mem[k], 1-cycle RAM read latency)
                    if (synapse_idx > 0) begin
                        if (spike) begin
                            current_sum <= current_sum + weight_ext;
                        end
                    end

                    if (synapse_idx == NUM_INPUTS) begin
                        state <= STATE_UPDATE;
                    end else begin
                        synapse_idx <= synapse_idx + 1'b1;
                    end
                end

                STATE_UPDATE: begin
                    lif_update_en <= 1'b1;
                    state         <= STATE_IDLE;
                end

                default: state <= STATE_IDLE;
            endcase
        end
    end
endmodule
