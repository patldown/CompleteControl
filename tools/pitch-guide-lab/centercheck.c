#include "kernel.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
extern unsigned g_allowed; extern int g_toggles;
static void tone(float* x,int n,double hz,double vibC){ double ph=0; for(int i=0;i<n;i++){ double f=hz*pow(2,vibC*sin(2*M_PI*5.5*i/48000.0)/1200); ph+=2*M_PI*f/48000; double s=0; for(int h=1;h<=10;h++) s+=cos(h*ph)/h; x[i]=(float)(0.1*s);} }
static int exactSegs(float* x,float* y,int n,int* tot){ int ok=0,t=0; for(int s=24000;s+4800<=n;s+=4800){ double best=1e9; for(int L=0;L<1500;L++){ double m=0; for(int i=s;i<s+4800;i++){ double d=fabs(y[i]-x[i-L]); if(d>m)m=d; if(m>best)break;} if(m<best)best=m;} t++; if(best<1e-4) ok++; } *tot=t; return ok; }
int main(int c,char**v){ int center=atoi(v[1]); Fix F={0}; F.noteHyst=20;F.dropHoldHops=8;F.snapUnity=1;F.fracMark=1;F.noLatJump=1;F.centerPitch=center;
  int n=96000; float*x=malloc(4*n),*y=malloc(4*n); g_allowed=0xAB5;
  Params NL={150,10,0.5,0.2,0.5,-45,120,800,1,0,0,1,0,1}, NT={60,10,1,0.2,0.5,-45,120,800,1,0,0,1,0,1};
  for(int p=0;p<2;p++){ tone(x,n,220,35); memcpy(y,x,4*n); g_toggles=0; Kernel* k=kernel_new(48000,p?NT:NL,F); for(int i=0;i<n;i+=256) kernel_process(k,y+i,256); kernel_free(k);
    int tot; int ok=exactSegs(x,y,n,&tot); printf("center=%d preset=%s vib35 in tune: %d/%d exact, toggles %d\n",center,p?"NatTight":"NatLoose",ok,tot,g_toggles); }
}
