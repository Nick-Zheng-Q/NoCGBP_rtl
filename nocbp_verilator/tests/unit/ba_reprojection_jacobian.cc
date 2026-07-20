#include <cmath>
#include <cstdint>
#include <cstdio>

#include "verilated.h"
#include "Vba_reprojection_jacobian_top.h"

static uint32_t f2u(float value) { union { float f; uint32_t u; } bits{value}; return bits.u; }
static int last_cycles = 0;
static float u2f(uint32_t value) { union { float f; uint32_t u; } bits{.u = value}; return bits.f; }
static void tick(Vba_reprojection_jacobian_top* dut) { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); }
static void reset(Vba_reprojection_jacobian_top* dut) { dut->reset_i = 1; dut->start_valid_i = 0; dut->result_ready_i = 0; for (int i = 0; i < 3; ++i) tick(dut); dut->reset_i = 0; tick(dut); }
static void skew(const float v[3], float m[9]) { m[0]=0; m[1]=-v[2]; m[2]=v[1]; m[3]=v[2]; m[4]=0; m[5]=-v[0]; m[6]=-v[1]; m[7]=v[0]; m[8]=0; }
static void matmul(const float a[9], const float b[9], float c[9]) { for (int r=0;r<3;++r) for(int col=0;col<3;++col) { c[r*3+col]=0; for(int k=0;k<3;++k)c[r*3+col]+=a[r*3+k]*b[k*3+col]; } }
static void reference(const float state[9], const float k[4], float j[18]) {
  const float *w=state+3, *p=state+6; float ws[9], ps[9], ws2[9], r[9], rt[9], a[9], term[9], dr[9];
  const float q=w[0]*w[0]+w[1]*w[1]+w[2]*w[2], theta=std::sqrt(q), aa=theta<1e-8f?1:std::sin(theta)/theta, bb=theta<1e-8f?.5f:(1-std::cos(theta))/q;
  skew(w,ws); skew(p,ps); matmul(ws,ws,ws2);
  for(int i=0;i<9;++i) r[i]=(i==0||i==4||i==8?1:0)+aa*ws[i]+bb*ws2[i];
  if(q<1e-8f) for(int i=0;i<9;++i) dr[i]=0;
  else { for(int rr=0;rr<3;++rr)for(int c=0;c<3;++c)rt[rr*3+c]=r[c*3+rr]-(rr==c?1:0); matmul(rt,ws,a); for(int rr=0;rr<3;++rr)for(int c=0;c<3;++c)term[rr*3+c]=(w[rr]*w[c]+a[rr*3+c])/q; matmul(r,ps,a); for(int i=0;i<9;++i)a[i]=-a[i]; matmul(a,term,dr); }
  float point[3]={state[0],state[1],state[2]}; for(int rr=0;rr<3;++rr)for(int c=0;c<3;++c)point[rr]+=r[rr*3+c]*p[c];
  const float d[6]={k[0]/point[2],0,-k[0]*point[0]/(point[2]*point[2]),0,k[1]/point[2],-k[1]*point[1]/(point[2]*point[2])};
  for(int rr=0;rr<2;++rr) { for(int c=0;c<3;++c)j[rr*9+c]=d[rr*3+c]; for(int c=0;c<3;++c) { j[rr*9+3+c]=0; j[rr*9+6+c]=0; for(int x=0;x<3;++x) { j[rr*9+3+c]+=d[rr*3+x]*dr[x*3+c]; j[rr*9+6+c]+=d[rr*3+x]*r[x*3+c]; } } }
}
static bool run_case(Vba_reprojection_jacobian_top* dut, const float state[9], const float k[4]) {
  for(int i=0;i<9;++i)dut->start_state_flat_i[i]=f2u(state[i]); for(int i=0;i<4;++i)dut->start_intrinsics_flat_i[i]=f2u(k[i]);
  dut->start_valid_i=1; tick(dut); dut->start_valid_i=0; int cycles=0; while(!dut->result_valid_o&&cycles++<1400)tick(dut);
  bool pass=dut->result_valid_o&&!dut->result_fail_o; float expected[18]; reference(state,k,expected);
  for(int i=0;i<18;++i) { float actual=u2f(dut->result_jacobian_flat_o[i]); float tolerance=.003f*(1+std::fabs(expected[i])); if(std::fabs(actual-expected[i])>tolerance){std::printf("FAIL J[%d]=%g expected=%g tol=%g\n",i,actual,expected[i],tolerance);pass=false;} }
  tick(dut); pass &= dut->result_valid_o; dut->result_ready_i=1; tick(dut); dut->result_ready_i=0;
  std::printf("ba_reprojection_jacobian case cycles=%d\n", cycles);
  last_cycles = cycles;
  if(!pass)std::printf("FAIL jacobian transaction cycles=%d fail=%d\n",cycles,int(dut->result_fail_o)); return pass;
}
int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc,argv); auto* dut=new Vba_reprojection_jacobian_top; reset(dut);
  const float k[4]={517.306408f,516.469215f,318.64304f,255.313989f};
  const float state0[9]={0,0,0,0,0,0,.1f,-.2f,1};
  const float state1[9]={.41741678f,.05913809f,.08906686f,-.17701466f,.5149315f,.55290824f,.04606426f,-.03407480f,.84376311f};
  const float state2[9]={.40741678f,.07913809f,.09906686f,-.17701466f,.5149315f,.55290824f,.08606426f,-.01407480f,.94376311f};
  bool pass=run_case(dut,state0,k); pass &= run_case(dut,state1,k);
  pass &= run_case(dut,state2,k); pass &= (last_cycles <= 170);
  std::printf("ba_reprojection_jacobian %s\n",pass?"PASS":"FAIL"); delete dut; return pass?0:1;
}
