#include "kernel.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
extern unsigned g_allowed; extern int g_noteChanges;
static void tone(float* x,int n,double hz,double vibC,double vibHz){ double ph=0; for(int i=0;i<n;i++){ double f=hz*pow(2,vibC*sin(2*M_PI*vibHz*i/48000.0)/1200); ph+=2*M_PI*f/48000; double s=0; for(int h=1;h<=10;h++) s+=cos(h*ph)/h; x[i]=(float)(0.1*s);} }
static int exactSegs(float* x,float* y,int n,int* tot){ int ok=0,t=0; for(int s=24000;s+4800<=n;s+=4800){ double best=1e9; for(int L=0;L<2000;L++){ double m=0; for(int i=s;i<s+4800;i++){ double d=fabs(y[i]-x[i-L]); if(d>m)m=d; if(m>best)break;} if(m<best)best=m;} t++; if(best<1e-4) ok++; } *tot=t; return ok; }
int main(int c,char**v){ int fm=atoi(v[1]); Fix F={0}; if(fm){F.noteHyst=20;F.dropHoldHops=8;F.snapUnity=1;F.fracMark=1;F.noLatJump=1;}
  int n=96000; float*x=malloc(4*n),*y=malloc(4*n);
  for(int vib=0;vib<2;vib++){ tone(x,n,220,vib?35:0,5.5); memcpy(y,x,4*n); g_allowed=0xAB5;
    Params P={150,10,0,0.2,0.5,-45,120,800,1,0,0,1,0,1}; Kernel* k=kernel_new(48000,P,F); for(int i=0;i<n;i+=256) kernel_process(k,y+i,256); kernel_free(k);
    int tot; int ok=exactSegs(x,y,n,&tot); printf("pass-through vib=%d: %d/%d segments exact\n",vib,ok,tot); }
  tone(x,n,220,65,5.5); memcpy(y,x,4*n); g_allowed=0xFFF; g_noteChanges=0; Params P={20,0,1,0,0.5,-45,120,800,1,0,0,1,0,1};
  Kernel* k=kernel_new(48000,P,F); for(int i=0;i<n;i+=256){ if(i==24064) g_noteChanges=0; kernel_process(k,y+i,256);} kernel_free(k); printf("hard, chromatic, vib 65c: %d target changes\n",g_noteChanges);
}
