#include <cmath>
#include <cstdint>
#include <cstdio>

#include "verilated.h"
#include "Vba_linearization_frontend_top.h"

static uint32_t f2u(float value) { union { float f; uint32_t u; } bits{value}; return bits.u; }
static float u2f(uint32_t value) { union { float f; uint32_t u; } bits{.u=value}; return bits.f; }
static void tick(Vba_linearization_frontend_top* dut) { dut->clk_i=0; dut->eval(); dut->clk_i=1; dut->eval(); }
int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc,argv); auto* dut=new Vba_linearization_frontend_top;
  dut->reset_i=1; dut->start_valid_i=0; dut->start_use_cache_i=0; dut->start_cached_prediction_flat_i=0; for(int i=0;i<18;i++) dut->start_cached_jacobian_flat_i[i]=0; dut->result_ready_i=0; for(int i=0;i<3;i++)tick(dut); dut->reset_i=0; tick(dut);
  const float fx=517.306408f, fy=516.469215f, cx=318.64304f, cy=255.313989f;
  const float state[9]={.41741678f,.05913809f,.08906686f,-.17701466f,.5149315f,.55290824f,.04606426f,-.03407480f,.84376311f};
  const float pred0=fx*.1f+cx, pred1=fy*(-.2f)+cy;
  for(int i=0;i<9;i++) dut->start_state_flat_i[i]=f2u(state[i]);
  dut->start_intrinsics_flat_i[0]=f2u(fx); dut->start_intrinsics_flat_i[1]=f2u(fy); dut->start_intrinsics_flat_i[2]=f2u(cx); dut->start_intrinsics_flat_i[3]=f2u(cy);
  dut->start_measurement_flat_i=uint64_t(f2u(pred0+10.0f)) | (uint64_t(f2u(pred1))<<32);
  dut->start_base_variance_i=f2u(4.0f); dut->start_threshold_i=f2u(3.0f); dut->start_valid_i=1; tick(dut); dut->start_valid_i=0;
  // The frontend must use the accepted snapshot, not values changed while its children run.
  for(int i=0;i<9;i++) dut->start_state_flat_i[i]=0;
  for(int i=0;i<4;i++) dut->start_intrinsics_flat_i[i]=0;
  dut->start_measurement_flat_i=0; dut->start_base_variance_i=0; dut->start_threshold_i=0;
  int cycles=0; while(!dut->result_valid_o && cycles++<3000)tick(dut);
  bool pass=dut->result_valid_o && !dut->result_fail_o && dut->result_robust_o;
  const float residual0=u2f(uint32_t(dut->result_residual_flat_o));
  const float residual1=u2f(uint32_t(dut->result_residual_flat_o>>32));
  const float variance=u2f(dut->result_variance_o);
  // This is a nonzero-rotation latency smoke. Exact Jacobian and projection
  // numerics are covered by their dedicated unit tests.
  pass &= std::isfinite(residual0) && std::isfinite(residual1) && std::isfinite(variance);
  pass &= std::isfinite(u2f(dut->result_eta_flat_o[0])) && std::isfinite(u2f(dut->result_lambda_flat_o[0]));
  tick(dut); pass &= dut->result_valid_o; dut->result_ready_i=1; tick(dut); dut->result_ready_i=0;

  // Consecutive observations are grouped by camera in the target BA image.
  // Change only the landmark state to exercise the hot-camera R/T cache.
  const float hot_state[9]={.41741678f,.05913809f,.08906686f,-.17701466f,.5149315f,.55290824f,.10f,-.08f,1.10f};
  for(int i=0;i<9;i++) dut->start_state_flat_i[i]=f2u(hot_state[i]);
  dut->start_intrinsics_flat_i[0]=f2u(fx); dut->start_intrinsics_flat_i[1]=f2u(fy); dut->start_intrinsics_flat_i[2]=f2u(cx); dut->start_intrinsics_flat_i[3]=f2u(cy);
  dut->start_measurement_flat_i=uint64_t(f2u(pred0+10.0f)) | (uint64_t(f2u(pred1))<<32);
  dut->start_base_variance_i=f2u(4.0f); dut->start_threshold_i=f2u(3.0f);
  dut->start_valid_i=1; tick(dut); dut->start_valid_i=0;
  int hot_cycles=0; while(!dut->result_valid_o && hot_cycles++<3000)tick(dut);
  pass &= dut->result_valid_o && !dut->result_fail_o;
  if (cycles > 200 || hot_cycles > 155) {
    std::printf("FAIL: frontend latency cold=%d hot=%d limits=[200,155]\n", cycles, hot_cycles);
    pass = false;
  }
  dut->result_ready_i=1; tick(dut);
  std::printf("ba_linearization_frontend %s cold_cycles=%d hot_cycles=%d residual=[%g,%g] variance=%g\n",pass?"PASS":"FAIL",cycles,hot_cycles,residual0,residual1,variance);
  delete dut; return pass?0:1;
}
