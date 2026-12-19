#include "kernel.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#define SR 48000.0
extern unsigned g_allowed; extern int g_releases,g_noteChanges,g_toggles,g_ndet; extern float g_det[]; extern long g_detAt[]; extern double* g_oracle;
static unsigned rs;
static double urand(void){rs=rs*1664525u+1013904223u; return ((rs>>8)&0xFFFFFF)/16777216.0;}
static double grand(void){double u=urand()+1e-12,v=urand(); return sqrt(-2*log(u))*cos(2*M_PI*v);}
static double env(double f,double vowel){ double fa[]={730,1090,2440,3400}, fi[]={300,2200,2900,3500}; double bw[]={90,110,160,250},g[]={1,0.6,0.3,0.15}; double a=0.02;
  for(int i=0;i<4;i++){double fm=fa[i]+(fi[i]-fa[i])*vowel; double x=(f-fm)/bw[i]; a+=g[i]/(1+x*x);} return a; }
typedef struct{ const char* name; double base,vibC,vibHz,off; int melody; double noiseDB; int gaps; int range; unsigned scale; double flutter; } Scen;
static const int notes[]={-9,-7,-5,-2,-5,-9,-7,-5}; static const double offs[]={-25,18,-12,22,-20,15,-8,24};
static void synth(const Scen* S,float* x,int n,double* trueC,double* tgtC){
  rs=777; double ph[80]={0}; double fl1=0,fl2=0,sh=0;
  double flc=1-exp(-2*M_PI*12/SR); double flg=0; // flutter: 2-pole LP noise at 12 Hz
  for(int i=0;i<n;i++){ double t=i/SR, c,tc;
    if(S->melody){ double nd=0.5; int k=(int)(t/nd); if(k>7)k=7; double ts=t-k*nd; double cc=notes[k]*100+offs[k]+300; double prev=k>0?notes[k-1]*100+offs[k-1]+300:cc-120;
      if(ts<0.09){double q=ts/0.09; q=q*q*(3-2*q); cc=prev+(cc-prev)*q;} double vib=ts>0.2?S->vibC*fmin(1,(ts-0.2)/0.15)*sin(2*M_PI*S->vibHz*(ts-0.2)):0; c=cc+vib; tc=notes[k]*100+300; }
    else { double b=1200*log2(S->base/440); c=b+S->off+S->vibC*sin(2*M_PI*S->vibHz*t); tc=round((b+S->off)/100)*100; }
    fl1+=flc*(grand()-fl1); fl2+=flc*(fl1-fl2); c+=S->flutter*fl2*9.0; // ~flutter cents rms
    trueC[i]=c; tgtC[i]=tc; double f0=440*pow(2,c/1200);
    double amp=fmin(1,t/0.05)*fmin(1,(n-i)/SR/0.05); sh+=0.0005*(grand()-sh); amp*=1+0.3*sh*30;
    if(S->gaps){ for(int g=0;g<3;g++){ double gc=1.0+g*0.9; double d=fabs(t-gc); if(d<0.0125) amp*=0.03; else if(d<0.03) amp*=0.03+0.97*(d-0.0125)/0.0175; } }
    double vowel=0.5+0.5*sin(2*M_PI*0.4*t);
    double s=0; for(int h=1;h<80;h++){ double fh=f0*h; if(fh>18000) break; ph[h]+=2*M_PI*fh/SR; if(ph[h]>2*M_PI) ph[h]-=2*M_PI; s+=env(fh,vowel)/h*cos(ph[h]); }
    double nz= S->noiseDB>-100? pow(10,S->noiseDB/20)*grand():0;
    x[i]=(float)(0.25*amp*s + 0.1*nz);
  }
}
static int track(const float* x,int n,double* outC,double* aper,int hop,int win,double fmin,double fmax){
  int tmax=(int)(SR/fmin), tmin=(int)(SR/fmax); int nf=0; double* d=malloc(sizeof(double)*(tmax+2));
  for(int st=0; st+win+tmax+2<n; st+=hop){ double run=0; d[0]=1; int best=-1;
    for(int tau=1;tau<=tmax+1;tau++){ double s=0; for(int j=0;j<win;j++){double q=x[st+j]-x[st+j+tau]; s+=q*q;} run+=s; d[tau]=run>0? s*tau/run:1; }
    for(int tau=tmin;tau<=tmax;tau++){ if(d[tau]<0.2){ while(tau+1<=tmax&&d[tau+1]<d[tau]) tau++; best=tau; break;} }
    if(best<0){ double bv=1e9; for(int tau=tmin;tau<=tmax;tau++) if(d[tau]<bv){bv=d[tau];best=tau;} }
    double a=d[best-1],b=d[best],c=d[best+1],den=a-2*b+c; double sh=den!=0?0.5*(a-c)/den:0; if(sh>0.5)sh=0.5; if(sh<-0.5)sh=-0.5;
    outC[nf]=1200*log2(SR/(best+sh)/440); aper[nf]=b; nf++; }
  free(d); return nf;
}

static void gtrack(const float* x,int n,const double* expC,int nfr,double* outC,int hop,int win){
  double* d=malloc(sizeof(double)*2100);
  for(int f=0;f<nfr;f++){ int st=f*hop; if(st+win+2100>=n){outC[f]=outC[f>0?f-1:0];continue;} double T=SR/(440*pow(2,expC[f]/1200)); int lo=(int)(T*0.9),hi=(int)(T*1.1)+1; if(hi>2000)hi=2000;
    double run=0; for(int tau=1;tau<=hi+1;tau++){ double s=0; for(int j=0;j<win;j++){double q=x[st+j]-x[st+j+tau]; s+=q*q;} run+=s; d[tau]=run>0?s*tau/run:1; }
    int best=lo; for(int tau=lo;tau<=hi;tau++) if(d[tau]<d[best]) best=tau;
    double a=d[best-1],b=d[best],c=d[best+1],den=a-2*b+c; double sh=den!=0?0.5*(a-c)/den:0; if(sh>0.5)sh=0.5; if(sh<-0.5)sh=-0.5;
    outC[f]=1200*log2(SR/(best+sh)/440); }
  free(d);
}
static double bandAbove(const double* c,int n,double fs,double f0){ // rms of components above f0 Hz (to 100 Hz)
  double m=0; for(int i=0;i<n;i++) m+=c[i]; m/=n; double W=0,pf=0; for(int i=0;i<n;i++){double w=0.5-0.5*cos(2*M_PI*i/(n-1)); W+=w*w;}
  int K=(int)(100.0*n/fs); for(int k=(int)(f0*n/fs)+1;k<=K;k++){ double re=0,im=0; for(int i=0;i<n;i++){double w=0.5-0.5*cos(2*M_PI*i/(n-1)); double v=(c[i]-m)*w; re+=v*cos(2*M_PI*k*i/n); im-=v*sin(2*M_PI*k*i/n);} pf+=2*(re*re+im*im)/(n*W);} return sqrt(pf); }
typedef struct{const char* name; float retune,tol,amt,hum;} Pre;
int main(int argc,char** argv){
  Scen scen[]={
    {"R1 in tune, flutter",220,0,0,0,0,-40,0,1,0xAB5,6},
    {"R2 vib35 + flutter",220,35,5.5,0,0,-35,0,1,0xAB5,6},
    {"R3 sharp20 vib25",220,25,5.5,20,0,-35,0,1,0xAB5,6},
    {"R4 melody scoops",0,25,5.5,0,1,-35,0,1,0xAB5,6},
    {"R5 breathy + gaps",220,35,5.5,0,0,-15,1,1,0xAB5,6},
    {"R6 low 110 vib",110,35,5.5,0,0,-35,0,0,0xAB5,6},
    {"R7 high 440 vib",440,35,5.5,0,0,-35,0,2,0xAB5,6},
    {"R8 vib70 chromatic",220,70,5.5,0,0,-35,0,1,0xFFF,6},
  };
  Pre pres[]={{"NatLoose/ALittle/Mostly",150,10,.5,.2},{"NatTight/ALittle/All",60,10,1,.2},{"Hard/Locked/All",20,0,1,0},{"Exact",0,0,1,0},{"Off",150,10,0,.2}};
  float rmin[]={70,120,180}, rmax[]={400,800,1200};
  int fixmask=atoi(argv[1]); int only=atoi(argv[2]); int oracle=argc>3?atoi(argv[3]):0; int pOnly=argc>4?atoi(argv[4]):-1; int save=argc>5;
  Fix F={0};
  if(fixmask&1)F.noteHyst=20; if(fixmask&2)F.softDeadband=1; if(fixmask&4)F.dropHoldHops=8; if(fixmask&8)F.samePitch=1;
  if(fixmask&16)F.pitchSmooth=8; if(fixmask&32)F.snapUnity=1; if(fixmask&64)F.alignGrains=1; if(fixmask&128)F.longWindow=1; if(fixmask&256)F.perSampleRatio=1; if(fixmask&512)F.fracMark=1; if(fixmask&1024)F.noLatJump=1; if(fixmask&16384)F.centerPitch=1; if(fixmask&2048){F.forceOn=1;F.forceCents=30;} if(fixmask&4096){F.forceOn=1;F.forceCents=100;} if(fixmask&8192){F.forceOn=1;F.forceCents=-100;}
  int n=(int)(SR*4); float* x=malloc(4*n); float* y=malloc(4*n); double* tc=malloc(8*n); double* tg=malloc(8*n);
  int nfmax=n/48+10; double *ci=malloc(8*nfmax),*co=malloc(8*nfmax),*ai=malloc(8*nfmax),*ao=malloc(8*nfmax); double* ctr=malloc(8*(n/48+10));
  for(int s=0;s<8;s++){ if(only>=0&&s!=only) continue; synth(&scen[s],x,n,tc,tg); g_allowed=scen[s].scale; g_oracle=oracle?tc:0;
    double fmn=rmin[scen[s].range]*0.8,fmx=rmax[scen[s].range]; int nfi=track(x,n,ci,ai,48,1440,fmn,fmx);
    if(save){ char fn[80]; sprintf(fn,"in_s%d.raw",s); FILE* fp=fopen(fn,"wb"); fwrite(x,4,n,fp); fclose(fp);}
    for(int p=0;p<5;p++){ if(pOnly>=0&&p!=pOnly) continue;
      Params P={pres[p].retune,pres[p].tol,pres[p].amt,pres[p].hum,0.5f,-45,rmin[scen[s].range],rmax[scen[s].range],1,0,0,1,0,1};
      g_releases=g_noteChanges=g_toggles=g_ndet=0;
      Kernel* k=kernel_new(SR,P,F); memcpy(y,x,4*n); int nc=0;
      for(int i=0;i<n;i+=48){ kernel_process(k,y+i,48); ctr[nc++]=kernel_correction(k);} kernel_free(k);
      // detection error vs truth
      double de=0; int nde=0, outl=0; for(int d=0;d<g_ndet;d++){ long at=g_detAt[d]; if(at<2400||at>n-2400) continue; double e=(g_det[d]-69)*100-tc[at]; if(fabs(e)>50){outl++;continue;} de+=e*e; nde++; }
      int nfo=track(y,n,co,ao,48,1440,fmn,fmx); int a=300,b=(nfo<nfi?nfo:nfi)-200;
      // voiced frames only (exclude gaps): input aperiodicity low
      double mai=0,mao=0; int nv=0; double err=0; for(int f=a;f<b;f++){ if(ai[f]>0.25) continue; mai+=ai[f]; mao+=ao[f]; nv++; }
      double cf=bandAbove(ctr+a,b-a,1000,12); double ofast=bandAbove(co+a,b-a,1000,12), ifast=bandAbove(ci+a,b-a,1000,12);
      // correction contribution of fast output pitch beyond input's
      // guided output pitch vs expected (input pitch + forced shift, or input pitch when Off), best latency
      double wcent=0,wfast=0; if(k){} { int nfr=b; double* ex=malloc(8*(nfr+40)); double* go=malloc(8*(nfr+40)); double sft=F.forceOn?F.forceCents:0;
        for(int f=0;f<nfr+40;f++){ long si=(long)f*48+720-480; if(si<0)si=0; if(si>=n)si=n-1; ex[f]=tc[si]+sft; }
        gtrack(y,n,ex,nfr+20,go,48,1440); double bestE=1e30; int bL=0;
        for(int L=0;L<25;L++){ double m=0,e2=0; int cnt=0; for(int f=a;f<b;f++){ if(ai[f]>0.25) continue; double e=go[f]-ex[f-L]; m+=e; e2+=e*e; cnt++;} m/=cnt; e2=e2/cnt-m*m; if(e2<bestE){bestE=e2;bL=L;} }
        double* ev=malloc(8*nfr); for(int f=a;f<b;f++) ev[f-a]=go[f]-ex[f-bL]; wcent=sqrt(bestE); wfast=bandAbove(ev,b-a,1000,12);
        // vibrato depth (3-12 Hz rms) out/in, and output centre offset from the note (mean cents)
        double* xo=malloc(8*nfr); double* xi=malloc(8*nfr); double off=0,offIn=0; int no=0;
        for(int f=a;f<b;f++){ xo[f-a]=go[f]; xi[f-a]=ex[f-bL]; long si=(long)(f-bL)*48+720-480; if(si<0)si=0; off+=go[f]-tg[si]; offIn+=ex[f-bL]-tg[si]; no++; }
        double vo=bandAbove(xo,b-a,1000,3)-0, vi=bandAbove(xi,b-a,1000,3);
        double vo12=bandAbove(xo,b-a,1000,12), vi12=bandAbove(xi,b-a,1000,12);
        double dO=sqrt(fmax(0,vo*vo-vo12*vo12)), dI=sqrt(fmax(0,vi*vi-vi12*vi12));
        printf("[vib %4.0f%% off in%+5.1f out%+5.1f] ", dI>0.5?100*dO/dI:0, offIn/no, off/no);
        free(xo); free(xi); free(ev); free(ex); free(go); }
      printf("[dev %5.2fc fast %5.2fc] ",wcent,wfast);
      printf("%-20s %-24s det%5.1fc out%3d rel%3d tog%3d nch%3d | corrFast%6.2f | pitchFast in%6.2f out%6.2f | aper in%.4f out%.4f\n",
        scen[s].name,pres[p].name,nde?sqrt(de/nde):0,outl,g_releases,g_toggles,g_noteChanges,cf,ifast,ofast,mai/nv,mao/nv);
      if(save){ char fn[80]; sprintf(fn,"out_s%d_p%d_f%d_o%d.raw",s,p,fixmask,oracle); FILE* fp=fopen(fn,"wb"); fwrite(y,4,n,fp); fclose(fp);
        sprintf(fn,"ctr_s%d_p%d_f%d_o%d.txt",s,p,fixmask,oracle); fp=fopen(fn,"w"); for(int f=0;f<nc;f++) fprintf(fp,"%.2f %.2f\n",ctr[f],f<nfo?co[f]:0); fclose(fp);}
      fflush(stdout);
    }
  }
}
