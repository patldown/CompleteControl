#include <stdio.h>
#include "kernel.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#define RING 8192
#define MAXLAG 2048
#define HOP 256
struct Kernel {
  Params P; Fix F;
  float ring[RING], frame[MAXLAG*2+4], squares[MAXLAG*2+4], corr[MAXLAG+4], cmnd[MAXLAG+4], ola[RING], olaWin[RING];
  double sampleRate; long writeIndex; int hopCounter;
  float lastMidi; int stableHops; int engaged; int targetNote; int noteHops;
  float desiredCents, smoothCoeff; int pendingNote, pendingNoteHops; float prevTau0, prevTau1;
  double period; float correction; double ratio, dA, wA, dB, wB;
  int formantMode, psolaPrimed; double nextMark, lastCenter, lastHopP, grainLatency, formantFactor;
  long lastVoicedIndex; double shiftEnv, duckGain;
  int dropHops; float smoothMidi;
  float maBuf[64]; int maN, maPos; float maSum; float cen1; int jumpHops;
  float detMeter;
};
static double clampd(double x,double a,double b){return x<a?a:(x>b?b:x);}
Kernel* kernel_new(double sr, Params p, Fix f){
  Kernel* k=calloc(1,sizeof(Kernel)); k->P=p; k->F=f;
  k->lastMidi=-1; k->targetNote=-1; k->smoothCoeff=1; k->pendingNote=-1;
  k->period=300; k->ratio=1; k->dA=300;k->wA=600;k->dB=0;k->wB=600; k->formantMode=1; k->formantFactor=1;
  k->lastVoicedIndex=-(1L<<40); k->smoothMidi=-1;
  k->sampleRate=sr; k->period=sr/250; k->wA=2*k->period; k->wB=k->wA;
  k->prevTau0=k->prevTau1=(float)(sr/250); k->dA=k->period; k->dB=0; k->psolaPrimed=0; k->detMeter=-1;
  return k;
}
void kernel_free(Kernel* k){free(k);}
float kernel_correction(Kernel* k){return k->correction;}
float kernel_detected(Kernel* k){return k->detMeter;}

static inline double readAbs(Kernel* k,double pos){
  int m=RING-1; long i=(long)floor(pos); float t=(float)(pos-(double)i);
  float xm1=k->ring[(i-1)&m],x0=k->ring[i&m],x1=k->ring[(i+1)&m],x2=k->ring[(i+2)&m];
  float c1=0.5f*(x1-xm1), c2=xm1-2.5f*x0+2*x1-0.5f*x2, c3=0.5f*(x2-xm1)+1.5f*(x0-x1);
  return (double)(((c3*t+c2)*t+c1)*t+x0);
}
static inline double readD(Kernel* k,double d){return readAbs(k,(double)(k->writeIndex-1)-(d+2));}
static inline double gainf(double d,double w){double s=sin(M_PI*clampd(d/w,0,1));return s*s;}
static int grainHalf(Kernel* k){int h=(int)lround(k->period); if(h<16)h=16; if(h>MAXLAG)h=MAXLAG; return h;}
static void primePSOLA(Kernel* k,long t){
  memset(k->ola,0,sizeof k->ola); memset(k->olaWin,0,sizeof k->olaWin);
  double h=grainHalf(k); k->nextMark=(double)t+h; k->lastCenter=(double)t-2*h-2; k->grainLatency=2*h+2; k->psolaPrimed=1;
}
static void emitGrains(Kernel* k,long t){
  int m=RING-1;
  for(;;){
    double r=clampd(k->ratio,0.5,2), phi=clampd(k->formantFactor,0.25,4);
    double hop=k->period/r;
    double hh=fmax(k->period/phi,0.75*hop); int h=(int)lround(hh); if(h<16)h=16; if(h>MAXLAG)h=MAXLAG;
    double span=(double)h*phi; long mark=lround(k->nextMark);
    if(!(mark-h<=t)) break;
    double slack = k->F.noLatJump ? 0.6*k->period : 0;
    double target=(double)(mark-h)-span-2 - slack;
    double LP = (k->F.noLatJump && k->lastHopP>0) ? k->lastHopP : k->period; // step the cut lattice with the period the output hop used
    double center=k->lastCenter+round((target-k->lastCenter)/LP)*LP;
    if(k->F.noLatJump && k->lastHopP>0 && fabs(k->lastCenter+LP-target)<=slack) center=k->lastCenter+LP;  // keep the run going while it's close enough
    while(center+span+2>(double)t) center-=LP;
    if(center<target-4*k->period) center=target;
    if(k->F.alignGrains && fabs(r-1)>0.0003){
      // WSOLA-style: search +-period/8 around center for the cut that best matches what is
      // already in the overlap buffer (the tail of the previous grain), so grains add in phase.
      int R=(int)(k->period/8); if(R<2)R=2; double best=-1e30; double bc=center;
      for(int s=-R;s<=R;s++){ double c=center+s; if(c+span+2>(double)t) continue;
        double acc=0,e1=1e-9,e2=1e-9;
        for(int j=-h;j<=0;j+=2){ long o=(mark+j)&m; float wsum=k->olaWin[o]; if(wsum<0.05f) continue;
          double y=k->ola[o]/wsum, x=readAbs(k,c+j*phi); acc+=y*x; e1+=y*y; e2+=x*x; }
        double sc=acc/sqrt(e1*e2) - 0.002*abs(s); if(sc>best){best=sc;bc=c;} }
      center=bc;
    }
    if(getenv("PGDBG")) fprintf(stderr,"G %ld %.3f %.3f %.3f %d\n",mark,k->nextMark-center,(center-k->lastCenter)/k->period,k->period,h);
    if(k->F.noLatJump && fabs(r-1)<1e-9 && fabs(phi-1)<1e-9) center=k->nextMark-round(k->nextMark-center); // whole-sample delay: exact copy, no interpolation
    k->lastCenter=center;
    double hD=h;
    double fr= k->F.fracMark ? (double)mark-k->nextMark : 0;
    for(int j=-h;j<=h;j++){
      double jj=j+fr; double w= fabs(jj)>=hD?0: 0.5+0.5*cos(jj*M_PI/hD);
      double x=readAbs(k,center+jj*phi); long o=(mark+j)&m;
      k->ola[o]+=(float)(w*x); k->olaWin[o]+=(float)w;
    }
    k->grainLatency=k->nextMark-center; k->nextMark+=hop; k->lastHopP=k->period;
  }
}
static int nearestNote(float midi,unsigned allowed){
  int base=(int)lroundf(midi); int best=base; float bd=1e30f;
  for(int o=-6;o<=6;o++){int n=base+o; if(!(allowed&(1u<<(((n%12)+12)%12)))) continue; float d=fabsf((float)n-midi); if(d<bd){best=n;bd=d;}}
  return best;
}
unsigned g_allowed=0xFFF;
double* g_oracle=0; int g_releases=0,g_noteChanges=0,g_toggles=0,g_ndet=0; float g_det[200000]; long g_detAt[200000];
static void release_(Kernel* k){
  k->maN=0;
  if(k->targetNote>=0||k->stableHops>0) g_releases++;
  k->stableHops=0; k->lastMidi=-1; k->engaged=0; k->targetNote=-1; k->pendingNote=-1; k->pendingNoteHops=0;
  k->desiredCents=0; k->smoothCoeff=1-expf(-1/((float)k->sampleRate*0.08f)); k->detMeter=-1; k->smoothMidi=-1;
}
static void analyze(Kernel* k){
  float sr=(float)k->sampleRate; float minHz=fmaxf(50,k->P.minHz); float maxHz=fmaxf(minHz*2,k->P.maxHz);
  int tauMax=(int)(sr/minHz); if(tauMax>MAXLAG-2)tauMax=MAXLAG-2; int tauMin=(int)(sr/maxHz); if(tauMin<2)tauMin=2;
  int window=k->F.longWindow? (2*tauMax<MAXLAG?2*tauMax:MAXLAG) : tauMax; int total=window+tauMax+2;
  int m=RING-1; long start=k->writeIndex-total;
  for(int i=0;i<total;i++) k->frame[i]=k->ring[(start+i)&m];
  for(int i=0;i<total;i++) k->squares[i]=k->frame[i]*k->frame[i];
  float e0=0; for(int i=0;i<window;i++) e0+=k->squares[i];
  float levelDB=10*log10f(fmaxf(e0/window,1e-12f));
  float pick=k->P.pickiness; float threshold=0.25f-0.15f*pick; int requiredHops=2+(int)(pick*5);
  int foundTau=-1;
  if(levelDB>k->P.gateDB){
    for(int n=0;n<tauMax+2;n++){float s=0; for(int p=0;p<window;p++) s+=k->frame[n+p]*k->frame[p]; k->corr[n]=s;}
    float eTau=e0,running=0; k->cmnd[0]=1;
    for(int tau=1;tau<=tauMax+1;tau++){ eTau+=k->squares[tau+window-1]-k->squares[tau-1];
      float d=fmaxf(0,e0+eTau-2*k->corr[tau]); running+=d; k->cmnd[tau]=running>0? d*(float)tau/running:1; }
    for(int tau=tauMin;tau<=tauMax;tau++){ if(k->cmnd[tau]<threshold){ while(tau+1<=tauMax&&k->cmnd[tau+1]<k->cmnd[tau]) tau++; foundTau=tau; break; } }
  }
  if(foundTau<=0){
    if(k->F.dropHoldHops && k->targetNote>=0 && k->dropHops<k->F.dropHoldHops){ k->dropHops++; return; }
    release_(k); return;
  }
  k->dropHops=0;
  k->lastVoicedIndex=k->writeIndex;
  float a=k->cmnd[foundTau-1],b=k->cmnd[foundTau],c=k->cmnd[foundTau+1]; float den=a-2*b+c;
  float sh= den!=0? fmaxf(-0.5f,fminf(0.5f,0.5f*(a-c)/den)):0; float tauExact=(float)foundTau+sh;
  if(g_oracle){ long ci=k->writeIndex-total/2; if(ci<0)ci=0; tauExact=(float)(sr/(440*pow(2,g_oracle[ci]/1200))); }
  float hz=sr/tauExact; float midi=69+12*log2f(hz/440);
  float mt0=k->prevTau0,mt1=k->prevTau1,mt2=tauExact,tmp;
  if(mt0>mt1){tmp=mt0;mt0=mt1;mt1=tmp;} if(mt1>mt2){tmp=mt1;mt1=mt2;mt2=tmp;} if(mt0>mt1){tmp=mt0;mt0=mt1;mt1=tmp;}
  float filteredTau=mt1; k->prevTau0=k->prevTau1; k->prevTau1=tauExact;
  int pitchStable=fabsf(midi-k->lastMidi)<0.75f; int prevStable=k->stableHops; k->stableHops=pitchStable?k->stableHops+1:1;
  double tauD=filteredTau, periodTarget=tauD;
  if(pitchStable&&k->stableHops>=2){ float r=filteredTau/(float)k->period;
    if(r>1.7f&&r<2.3f&&filteredTau/2>=(float)tauMin) periodTarget=tauD/2;
    else if(r>0.43f&&r<0.57f&&(int)lround(tauD*2)<=tauMax) periodTarget=tauD*2;
    else if(r>1.2f||r<0.83f) periodTarget=k->period; }
  if(pitchStable) k->period+=(periodTarget-k->period)*0.3; else if(prevStable>=3) k->period+=(tauD-k->period)*0.6; else k->period=tauD;
  k->lastMidi=midi; k->detMeter=midi; if(g_ndet<200000){g_det[g_ndet]=midi; g_detAt[g_ndet]=k->writeIndex-total/2; g_ndet++;}
  float useMidi=midi;
  if(k->F.samePitch) useMidi=69+12*log2f((sr/(float)k->period)/440);
  if(k->F.pitchSmooth){ float a2=1-expf(-(float)HOP/(sr*k->F.pitchSmooth/1000.f));
    if(k->smoothMidi<0||fabsf(useMidi-k->smoothMidi)>1.0f) k->smoothMidi=useMidi; else k->smoothMidi+=a2*(useMidi-k->smoothMidi); useMidi=k->smoothMidi; }
  if(k->F.centerPitch && k->P.tolerance>0){
    // Note centre: 190 ms moving average (nulls 5.3 Hz vibrato) then a 2 Hz one-pole.
    int L=(int)lroundf(0.19f*sr/HOP); if(L>64)L=64; if(L<1)L=1;
    int reset = k->maN==0;
    if(!reset && fabsf(midi-k->cen1)>0.9f){ if(++k->jumpHops>=8) reset=1; } else k->jumpHops=0;  // a new note: held ~40 ms away
    // clamp what goes into the average, so an octave slip or the far side of wide vibrato
    // can only nudge the centre, while the centre still finds its way from a bad start
    float fed = fminf(fmaxf(midi, k->cen1-0.8f), k->cen1+0.8f);
    if(reset){ for(int i=0;i<L;i++) k->maBuf[i]=midi; k->maSum=midi*L; k->maN=L; k->maPos=0; k->cen1=midi; k->jumpHops=0; }
    else { k->maSum+=fed-k->maBuf[k->maPos]; k->maBuf[k->maPos]=fed; k->maPos=(k->maPos+1)%L; }
    float ma=k->maSum/L; float a=1-expf(-2*(float)M_PI*2.0f*HOP/sr); k->cen1+=a*(ma-k->cen1);
    useMidi = k->jumpHops>0 ? midi : k->cen1;   // mid note change: follow the voice itself until the new note settles
  }
  if(k->stableHops<requiredHops) return;
  float tol=k->P.tolerance;
  int note;
  if(k->F.noteHyst && k->targetNote>=0){
    // stay on the current note until the pitch is clearly nearer another allowed note
    int cand=nearestNote(useMidi,g_allowed);
    if(cand!=k->targetNote){ float dc=fabsf(useMidi-(float)k->targetNote), dn=fabsf(useMidi-(float)cand);
      note = (dc-dn)*100>k->F.noteHyst*2 ? cand : k->targetNote; } else note=cand;
  } else note=nearestNote(useMidi,g_allowed);
  if(note==k->targetNote){ k->pendingNote=-1;k->pendingNoteHops=0;k->noteHops++;
    float e=k->targetNote>=0?((float)k->targetNote-useMidi)*100:0;
    if(k->engaged){ if(fabsf(e)<tol*0.5f){ k->engaged=0; g_toggles++;} } else if(fabsf(e)>tol){ k->engaged=1; g_toggles++;}
  } else if(note==k->pendingNote){ k->pendingNoteHops++; if(k->pendingNoteHops>=2){ k->targetNote=note;g_noteChanges++;k->pendingNote=-1;k->pendingNoteHops=0;k->noteHops=0; k->engaged=fabsf(((float)note-useMidi)*100)>tol; } }
  else { k->pendingNote=note; k->pendingNoteHops=1; }
  float err=k->targetNote>=0?((float)k->targetNote-useMidi)*100:0;
  if(k->F.softDeadband){ float ae=fabsf(err); float s=1;
    if(tol>0){ float x=(ae-tol*0.5f)/(tol*0.5f); x=x<0?0:(x>1?1:x); s=x*x*(3-2*x); }
    k->desiredCents=err*s*k->P.amount; }
  else k->desiredCents=k->engaged? err*k->P.amount:0;
  if(getenv("PGCEN")) fprintf(stderr,"C %ld midi %.3f use %.3f tgt %d eng %d des %.2f corr %.2f\n",k->writeIndex,midi,useMidi,k->targetNote,k->engaged,k->desiredCents,k->correction);
  float retune=k->P.retuneMs; float held=(float)(k->noteHops*HOP)/sr; if(held>0.15f) retune*=1+3*k->P.humanize;
  float tc=fmaxf(2.0f,retune/3); k->smoothCoeff=1-expf(-1/(sr*tc/1000));
}
void kernel_process(Kernel* k,float* io,int n){
  int m=RING-1; int autoF=k->P.autoFormants; double fs=k->P.formant, tc=k->P.transpose*100.0; double cf=clampd(fs,-12,12);
  int formants=autoF||fabs(fs)>0.01; int ows=k->P.onlySinging; double duckFloor=pow(10,k->P.duckDB/20.0);
  long hold=(long)(k->sampleRate*0.3); double oc=1-exp(-1/(k->sampleRate*0.005)), scc=1-exp(-1/(k->sampleRate*0.06)), dcc=1-exp(-1/(k->sampleRate*0.15));
  if(formants!=k->formantMode){k->formantMode=formants;k->psolaPrimed=0;k->wA=2*k->period;k->wB=k->wA;k->dA=k->period;k->dB=0;}
  float wet=k->P.wet, dryF=1-wet;
  for(int i=0;i<n;i++){
    float dry=io[i]; k->ring[k->writeIndex&m]=dry; k->writeIndex++;
    if(++k->hopCounter>=HOP){k->hopCounter=0; analyze(k);}
    int singing=k->writeIndex-k->lastVoicedIndex<hold; double st=ows?(singing?1:0):1;
    k->shiftEnv+=(st>k->shiftEnv?oc:scc)*(st-k->shiftEnv); double dt=singing?1:duckFloor; k->duckGain+=(dt>k->duckGain?oc:dcc)*(dt-k->duckGain);
    k->correction+=k->smoothCoeff*(k->desiredCents-k->correction);
    if(k->F.forceOn) k->correction=k->F.forceCents;
    if(k->F.perSampleRatio || (i&15)==0){
      double cents=(double)k->correction+tc*k->shiftEnv;
      if(k->F.snapUnity && fabs(cents)<0.05 && k->desiredCents==0) cents=0;
      k->ratio=exp2(cents/1200); double knob=exp2(cf*k->shiftEnv/12); k->formantFactor=(autoF?1:k->ratio)*knob; }
    if(k->formantMode){ long t=k->writeIndex-1; if(!k->psolaPrimed) primePSOLA(k,t); emitGrains(k,t);
      long idx=t&m; float y=k->ola[idx]/fmaxf(k->olaWin[idx],0.25f); k->ola[idx]=0;k->olaWin[idx]=0; if(!isfinite(y))y=0;
      float w=y*(float)k->duckGain; io[i]= wet<0.999f? w*wet+dry*dryF : w; continue; }
    double r=k->ratio;
    if(k->desiredCents==0&&fabsf(k->correction)<0.1f&&fabs(tc*k->shiftEnv)<0.1){
      int leadA=gainf(k->dA,k->wA)>=gainf(k->dB,k->wB); double d=leadA?k->dA:k->dB,w=leadA?k->wA:k->wB; r=1-clampd(0.004*(w/2-d)/w,-0.001,0.001);}
    double step=1-r; k->dA+=step;k->dB+=step;
    if(k->dA<0||k->dA>k->wA){k->wA=2*k->period;k->dA=clampd(k->dA<0?k->dB+k->period:k->dB-k->period,0,k->wA);}
    if(k->dB<0||k->dB>k->wB){k->wB=2*k->period;k->dB=clampd(k->dB<0?k->dA+k->period:k->dA-k->period,0,k->wB);}
    double gA=gainf(k->dA,k->wA),gB=gainf(k->dB,k->wB),nm=1/fmax(1e-6,gA+gB);
    float y=(float)((gA*readD(k,k->dA)+gB*readD(k,k->dB))*nm*k->duckGain); if(!isfinite(y))y=0;
    io[i]= wet<0.999f? y*wet+dry*dryF : y;
  }
}
