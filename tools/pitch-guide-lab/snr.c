// Segmental transparency SNR: output vs input delayed by best (fractional) lag per 40 ms segment.
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
static float*x; static double sincAt(double pos){ int i0=(int)floor(pos); double s=0; for(int k=-24;k<=24;k++){ int i=i0+k; double d=pos-i; double w=0.5+0.5*cos(M_PI*d/25); double sn= fabs(d)<1e-9?1:sin(M_PI*d)/(M_PI*d); s+=x[i]*sn*w; } return s; }
int main(int c,char**v){ FILE*a=fopen(v[1],"rb"),*b=fopen(v[2],"rb"); int n=48000*4; x=malloc(4*n); float*y=malloc(4*n); if(fread(x,4,n,a)!=n||fread(y,4,n,b)!=n) return 1;
  int seg=1920; double sum=0; int ns=0; double worst=1e9,best10[400]; 
  for(int s=9600;s+seg<n-9600;s+=seg){ double best=-1e30; int bl=0; double ey=0; for(int i=0;i<seg;i++) ey+=y[s+i]*y[s+i];
    for(int L=0;L<2400;L++){ double xy=0,ex=0; for(int i=0;i<seg;i++){xy+=y[s+i]*x[s+i-L]; ex+=x[s+i-L]*x[s+i-L];} double r=xy/sqrt(ex*ey+1e-20); if(r>best){best=r;bl=L;} }
    double bsnr=-1e9;
    for(double fl=bl-0.6; fl<=bl+0.6; fl+=0.05){ double xy=0,ex=0; static double xs[2000]; for(int i=0;i<seg;i++){ xs[i]=sincAt(s+i-fl); xy+=y[s+i]*xs[i]; ex+=xs[i]*xs[i]; }
      double g=xy/ex, er=0; for(int i=0;i<seg;i++){double d=y[s+i]-g*xs[i]; er+=d*d;} double snr=10*log10(ey/(er+1e-20)); if(snr>bsnr) bsnr=snr; }
    sum+=bsnr; best10[ns]=bsnr; ns++; if(bsnr<worst) worst=bsnr; }
  // median
  for(int i=0;i<ns;i++) for(int j=i+1;j<ns;j++) if(best10[j]<best10[i]){double t=best10[i];best10[i]=best10[j];best10[j]=t;}
  printf("segSNR mean %.1f dB  median %.1f  worst %.1f dB\n",sum/ns,best10[ns/2],worst); }
