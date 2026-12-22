// SPDX-License-Identifier: Apache-2.0
// bus_pkg.sv - Trimmed Internal CSR Bus Package for HyperPIO-TT ASIC

package bus_pkg;

  typedef struct packed {
    logic        valid;
    logic        write;
    logic [31:0] addr;
    logic [31:0] wdata;
    logic [3:0]  wstrb;
  } csr_req_t;

  typedef struct packed {
    logic        ready;
    logic [31:0] rdata;
    logic        err;
  } csr_rsp_t;

endpackage : bus_pkg
