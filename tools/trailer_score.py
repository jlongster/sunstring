#!/usr/bin/env python3
"""
trailer_score.py — Beat-synced 48 kHz stereo escalating cinematic score stem
for the SUNSTRING trailer (Hans Zimmer x Elden Ring x Doom Eternal).

Reads exact shot boundaries and action cues (purify_0, orrery_hit, war_horn,
smash_black_s, Act V cuts) from bow/assets/trailer/sunstring_trailer.json and
synthesizes a 48 kHz stereo WAV in < 2 s using a self-contained C99 DSP engine
compiled with clang/cc/gcc (zero third-party Python dependencies required).
"""

from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_MANIFEST = SCRIPT_DIR.parent / "assets" / "trailer" / "sunstring_trailer.json"

C_ENGINE = r"""
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif
#define TAU (2.0 * M_PI)
#define SR 48000
#define MAX_CUES 64

typedef struct {
    double t_act2, t_act3, t_act4, t_act5, t_drop, t_dawn, t_outro, t_end;
    double t_purify;
    double t_horn;
    double rms_act1, rms_act2, rms_act3, rms_act4, rms_act5, rms_dawn;
    int n_orrery;
    double orrery[MAX_CUES];
    int n_cuts5;
    double cuts5[MAX_CUES];
    int n_cuts4;
    double cuts4[MAX_CUES];
    int bit_depth;
} Config;

/* Deterministic xorshift64* PRNG */
static uint64_t rng_state = 0x9E3779B97F4A7C15ULL;
static inline double rand_u(void) {
    uint64_t x = rng_state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng_state = x;
    return (double)((x * 0x2545F4914F6CDD1DULL) >> 11) * (1.0 / 9007199254740992.0);
}
static inline double rand_n(void) { return rand_u() * 2.0 - 1.0; }

static inline double clampd(double x, double lo, double hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}
static inline double smoothstep(double e0, double e1, double x) {
    if (e1 <= e0) return x >= e1 ? 1.0 : 0.0;
    double t = clampd((x - e0) / (e1 - e0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}
static inline double midi_hz(double m) {
    return 440.0 * pow(2.0, (m - 69.0) / 12.0);
}
static inline double db_to_lin(double db) { return pow(10.0, db / 20.0); }
static inline double lin_to_db(double x) { return x > 1e-12 ? 20.0 * log10(x) : -120.0; }

/* PolyBLEP antialiased sawtooth */
static inline double poly_blep(double t, double dt) {
    if (t < dt) {
        t /= dt;
        return t + t - t * t - 1.0;
    } else if (t > 1.0 - dt) {
        t = (t - 1.0) / dt;
        return t * t + t + t + 1.0;
    }
    return 0.0;
}
static inline double saw_blep(double phase, double freq) {
    double dt = freq / (double)SR;
    if (dt >= 0.49) return 0.0;
    double p = phase - floor(phase);
    double v = 2.0 * p - 1.0;
    return v - poly_blep(p, dt);
}

/* Chamberlin / Cytomic-style stable 2-pole SVF (TPT) */
typedef struct { double ic1, ic2; } SVF;
static inline void svf_step(SVF *s, double v0, double fc, double q, double *lp, double *bp, double *hp) {
    fc = clampd(fc, 20.0, 19500.0);
    q = clampd(q, 0.45, 16.0);
    double g = tan(M_PI * fc / (double)SR);
    double k = 1.0 / q;
    double a1 = 1.0 / (1.0 + g * (g + k));
    double a2 = g * a1;
    double a3 = g * a2;
    double v3 = v0 - s->ic2;
    double v1 = a1 * s->ic1 + a2 * v3;
    double v2 = s->ic2 + a2 * s->ic1 + a3 * v3;
    s->ic1 = 2.0 * v1 - s->ic1;
    s->ic2 = 2.0 * v2 - s->ic2;
    if (lp) *lp = v2;
    if (bp) *bp = v1;
    if (hp) *hp = v0 - k * v1 - v2;
}

/* Mix helper into dry + reverb-send stereo buffers */
typedef struct {
    float *dl, *dr;
    float *sl, *sr;
    size_t n;
} Bus;

static inline void bus_add(Bus *b, size_t i, double l, double r, double send) {
    if (i >= b->n) return;
    b->dl[i] += (float)l;
    b->dr[i] += (float)r;
    b->sl[i] += (float)(l * send);
    b->sr[i] += (float)(r * send);
}

static inline void pan_gains(double pan, double *gl, double *gr) {
    double a = (clampd(pan, -1.0, 1.0) + 1.0) * (M_PI * 0.25);
    *gl = cos(a);
    *gr = sin(a);
}

/* ---- Instrument Builders ---- */

/* Plucked harp / felt-piano harmonic note */
static void add_harp(Bus *b, double t0, double midi, double amp, double dur, double pan, double send, int bright) {
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t len = (size_t)(dur * SR);
    double f = midi_hz(midi);
    double gl, gr;
    pan_gains(pan, &gl, &gr);
    int nh = bright ? 6 : 4;
    double fh_arr[6], w_arr[6], dr_arr[6];
    int n_act = 0;
    for (int h = 1; h <= nh; h++) {
        double fh = f * h * (1.0 + 0.00022 * h * h);
        if (fh > 16000.0) break;
        fh_arr[n_act] = TAU * fh;
        w_arr[n_act] = 1.0 / pow((double)h, bright ? 1.35 : 1.9);
        dr_arr[n_act] = 0.65 + (bright ? 0.85 : 1.45) * h;
        n_act++;
    }
    for (size_t k = 0; k < len && i0 + k < b->n; k++) {
        double t = (double)k / SR;
        double att = 1.0 - exp(-t / (bright ? 0.004 : 0.011));
        double sig = 0.0;
        for (int h = 0; h < n_act; h++) {
            sig += w_arr[h] * exp(-t * dr_arr[h]) * sin(fh_arr[h] * t + 0.17 * (h + 1));
        }
        /* Subtle felt hammer / pluck noise */
        double plk = (t < 0.025) ? rand_n() * exp(-t / 0.004) * (bright ? 0.08 : 0.04) : 0.0;
        double tail = 1.0 - smoothstep(dur * 0.78, dur, t);
        double v = (sig + plk) * att * tail * amp;
        bus_add(b, i0 + k, v * gl, v * gr, send);
    }
}

/* Crystalline bell (for purify_0 & Radiant Dawn) */
static void add_bell(Bus *b, double t0, double midi, double amp, double dur, double pan, double send) {
    static const double ratios[5] = { 1.0, 2.0, 3.002, 4.01, 5.99 };
    static const double wts[5]    = { 1.0, 0.52, 0.24, 0.12, 0.05 };
    static const double decs[5]   = { 0.42, 0.72, 1.15, 1.75, 2.6 };
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t len = (size_t)(dur * SR);
    double f = midi_hz(midi);
    double gl, gr;
    pan_gains(pan, &gl, &gr);
    for (size_t k = 0; k < len && i0 + k < b->n; k++) {
        double t = (double)k / SR;
        double att = 1.0 - exp(-t / 0.003);
        double tail = 1.0 - smoothstep(dur * 0.80, dur, t);
        double s = 0.0;
        for (int p = 0; p < 5; p++) {
            double fp = f * ratios[p];
            if (fp > 18000.0) continue;
            s += wts[p] * exp(-t * decs[p]) * sin(TAU * fp * t);
        }
        double v = s * att * tail * amp;
        bus_add(b, i0 + k, v * gl, v * gr, send);
    }
}

/* Massive cinematic BRAAM + sub-bass drop + optional resonant metallic gong */
static void add_braam(Bus *b, double t0, double root_midi, double amp, double dur, double t_limit, int with_gong, double drive) {
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t i_lim = (size_t)fmin((double)b->n, t_limit * SR);
    size_t len = (size_t)(dur * SR);
    double f0 = midi_hz(root_midi);
    static const double det[7] = { -0.018, -0.010, -0.004, 0.0, 0.004, 0.011, 0.019 };
    static const double mult[7] = { 0.5, 1.0, 1.0, 1.0, 1.498, 2.0, 2.0 };
    double ph[7] = {0};
    double sub_ph = 0.0;
    SVF fl = {0}, fr = {0};
    static const double gr_rat[6] = { 1.0, 1.414, 2.13, 2.76, 3.89, 5.17 };
    for (size_t k = 0; k < len && i0 + k < i_lim; k++) {
        double t = (double)k / SR;
        double att = smoothstep(0.0, 0.035, t);
        double env = att * exp(-t / (dur * 0.48)) * (1.0 - smoothstep(dur * 0.82, dur, t));
        /* Sub-bass pitch drop */
        double sf = 34.0 + 78.0 * exp(-t / 0.14);
        sub_ph += sf / SR;
        double sub = sin(TAU * sub_ph) * (1.0 - exp(-t / 0.005)) * exp(-t / (dur * 0.42)) * 1.15;
        /* Stacked brassy saws */
        double sl = 0.0, sr = 0.0;
        for (int v = 0; v < 7; v++) {
            double fv = f0 * mult[v] * (1.0 + det[v]);
            ph[v] += fv / SR;
            double s = saw_blep(ph[v], fv);
            double p = (v - 3.0) / 3.0 * 0.72;
            sl += s * (0.5 - 0.5 * p);
            sr += s * (0.5 + 0.5 * p);
        }
        sl = tanh(sl * 0.45 * drive);
        sr = tanh(sr * 0.45 * drive);
        double fc = 180.0 + 2400.0 * exp(-t / 0.55) * (0.65 + 0.35 * drive * 0.5);
        double lpl, lpr;
        svf_step(&fl, sl, fc, 1.15, &lpl, NULL, NULL);
        svf_step(&fr, sr, fc * 1.03, 1.15, &lpr, NULL, NULL);
        /* Impact noise crack */
        double crk = rand_n() * exp(-t / 0.045) * 0.45;
        /* Resonant gong shimmer */
        double gong = 0.0;
        if (with_gong) {
            double gf = 110.0;
            double g_env = smoothstep(0.0, 0.09, t) * exp(-t / 1.45);
            for (int g = 0; g < 6; g++) {
                double mod = sin(TAU * (gf * 0.73) * t) * 1.6 * exp(-t * 0.9);
                gong += (0.35 / (g + 1)) * sin(TAU * gf * gr_rat[g] * t + mod);
            }
            gong *= g_env * 0.55;
        }
        double ol = (lpl * env * 1.05 + sub + crk + gong) * amp;
        double or_ = (lpr * env * 1.05 + sub + crk * 0.92 - gong * 0.85) * amp;
        bus_add(b, i0 + k, ol, or_, 0.38);
    }
}

/* Taiko / war-drum hit */
static void add_taiko(Bus *b, double t0, double amp, double f_base, double dur, double pan, double send, double t_limit) {
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t i_lim = (size_t)fmin((double)b->n, t_limit * SR);
    size_t len = (size_t)(dur * SR);
    double gl, gr;
    pan_gains(pan, &gl, &gr);
    double p1 = 0.0, p2 = 0.0;
    SVF nf = {0};
    for (size_t k = 0; k < len && i0 + k < i_lim; k++) {
        double t = (double)k / SR;
        double f1 = f_base * (1.0 + 1.55 * exp(-t / 0.032));
        double f2 = f_base * 1.62 * (1.0 + 1.1 * exp(-t / 0.020));
        p1 += f1 / SR;
        p2 += f2 / SR;
        double body = sin(TAU * p1) * exp(-t / (dur * 0.34))
                    + 0.42 * sin(TAU * p2) * exp(-t / (dur * 0.18));
        double bp;
        svf_step(&nf, rand_n(), 950.0 + f_base * 6.0, 1.4, NULL, &bp, NULL);
        double stick = bp * exp(-t / 0.018) * 0.65;
        double att = 1.0 - exp(-t / 0.0018);
        double v = tanh((body * 1.35 + stick) * 1.25) * att * amp;
        bus_add(b, i0 + k, v * gl, v * gr, send);
    }
}

/* Crisp war-snare / shime-daiko rim */
static void add_snare(Bus *b, double t0, double amp, double pan, double send, double t_limit) {
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t i_lim = (size_t)fmin((double)b->n, t_limit * SR);
    size_t len = (size_t)(0.26 * SR);
    double gl, gr;
    pan_gains(pan, &gl, &gr);
    SVF nf = {0};
    double ph = 0.0;
    for (size_t k = 0; k < len && i0 + k < i_lim; k++) {
        double t = (double)k / SR;
        ph += (185.0 + 140.0 * exp(-t / 0.015)) / SR;
        double tone = sin(TAU * ph) * exp(-t / 0.055) * 0.55;
        double bp, hp;
        svf_step(&nf, rand_n(), 2400.0, 0.9, NULL, &bp, &hp);
        double nz = (bp * 0.8 + hp * 0.35) * exp(-t / 0.075);
        double v = (tone + nz) * (1.0 - exp(-t / 0.001)) * amp;
        bus_add(b, i0 + k, v * gl, v * gr, send);
    }
}

/* Metallic anvil / sword-clash hit */
static void add_anvil(Bus *b, double t0, double amp, double pan, double t_limit) {
    static const double freqs[6] = { 682.0, 1147.0, 1893.0, 2731.0, 4120.0, 5890.0 };
    static const double decs[6]  = { 3.2, 4.5, 6.0, 8.2, 11.0, 15.0 };
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t i_lim = (size_t)fmin((double)b->n, t_limit * SR);
    size_t len = (size_t)(0.9 * SR);
    double gl, gr;
    pan_gains(pan, &gl, &gr);
    for (size_t k = 0; k < len && i0 + k < i_lim; k++) {
        double t = (double)k / SR;
        double s = 0.0;
        for (int m = 0; m < 6; m++) {
            s += (0.45 / (1.0 + 0.35 * m)) * sin(TAU * freqs[m] * t) * exp(-t * decs[m]);
        }
        double cl = rand_n() * exp(-t / 0.009) * 0.7;
        double v = tanh((s + cl) * 1.4) * (1.0 - exp(-t / 0.0008)) * amp;
        bus_add(b, i0 + k, v * gl, v * gr, 0.42);
    }
}

/* Heroic roaring brass war-horn */
static void add_war_horn(Bus *b, double t0, double dur, double amp, double t_limit) {
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t i_lim = (size_t)fmin((double)b->n, t_limit * SR);
    size_t len = (size_t)(dur * SR);
    static const double notes_hz[4] = { 36.708, 73.416, 110.0, 146.832 }; /* D1, D2, A2, D3 */
    static const double nw[4]       = { 0.85, 1.0, 0.78, 0.62 };
    double ph[4][3];
    memset(ph, 0, sizeof(ph));
    static const double det[3] = { -0.0085, 0.0, 0.0085 };
    SVF fl = {0}, fr = {0};
    for (size_t k = 0; k < len && i0 + k < i_lim; k++) {
        double t = (double)k / SR;
        double env = smoothstep(0.0, 0.28, t) * (1.0 - smoothstep(dur * 0.68, dur, t));
        /* Realistic slight upward pitch scoop + heroic vibrato */
        double scoop = pow(2.0, (-0.38 * exp(-t / 0.16)) / 12.0);
        double vib = 1.0 + 0.0035 * smoothstep(0.6, 1.5, t) * sin(TAU * 4.8 * t);
        double sl = 0.0, sr = 0.0;
        for (int n = 0; n < 4; n++) {
            double fn = notes_hz[n] * scoop * vib;
            for (int d = 0; d < 3; d++) {
                double fv = fn * (1.0 + det[d]);
                ph[n][d] += fv / SR;
                double s = saw_blep(ph[n][d], fv) * nw[n];
                if (d == 0) { sl += s * 0.8; sr += s * 0.2; }
                else if (d == 2) { sl += s * 0.2; sr += s * 0.8; }
                else { sl += s * 0.55; sr += s * 0.55; }
            }
        }
        /* Breathiness & brass blare saturation */
        double br = rand_n() * 0.08 * smoothstep(0.0, 0.15, t);
        sl = tanh((sl * 0.30 + br) * 1.9);
        sr = tanh((sr * 0.30 - br) * 1.9);
        double fc = 220.0 + 2500.0 * smoothstep(0.0, 0.35, t) * (0.55 + 0.45 * exp(-t / 2.2));
        double lpl, lpr;
        svf_step(&fl, sl, fc, 1.35, &lpl, NULL, NULL);
        svf_step(&fr, sr, fc * 1.04, 1.35, &lpr, NULL, NULL);
        bus_add(b, i0 + k, lpl * env * amp, lpr * env * amp, 0.52);
    }
}

/* Stereo-wide filtered noise + metallic riser */
static void add_riser(Bus *b, double t0, double t1, double amp, double f_start, double f_end, int metallic) {
    if (t1 <= t0 + 0.05) return;
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t i1 = (size_t)fmin((double)b->n, t1 * SR);
    double dur = t1 - t0;
    SVF fl = {0}, fr = {0};
    double p1 = 0.0, p2 = 0.0, p3 = 0.0;
    for (size_t i = i0; i < i1; i++) {
        double u = (double)(i - i0) / (dur * SR);
        double env = pow(u, 2.1) * (1.0 - smoothstep(0.97, 1.0, u));
        double fc = f_start * pow(f_end / f_start, u);
        double bpl, bpr;
        svf_step(&fl, rand_n(), fc, 2.6, NULL, &bpl, NULL);
        svf_step(&fr, rand_n(), fc * 1.06, 2.6, NULL, &bpr, NULL);
        double ml = 0.0, mr = 0.0;
        if (metallic) {
            double mf = 220.0 * pow(4.0, u);
            p1 += mf / SR;
            p2 += (mf * 1.498) / SR;
            p3 += (mf * 2.012) / SR;
            ml = 0.25 * (sin(TAU * p1) + 0.6 * sin(TAU * p2) + 0.35 * sin(TAU * p3));
            mr = 0.25 * (sin(TAU * p1 + 0.9) + 0.6 * sin(TAU * p2 - 0.7) + 0.35 * sin(TAU * p3 + 1.4));
        }
        bus_add(b, i, (bpl * 0.9 + ml) * env * amp, (bpr * 0.9 + mr) * env * amp, 0.45);
    }
}

/* Bowed cello / gritty bass ostinato note */
static void add_cello(Bus *b, double t0, double dur, double midi, double amp, double fc_peak, double drive, double pan, double t_limit) {
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t i_lim = (size_t)fmin((double)b->n, t_limit * SR);
    size_t len = (size_t)(dur * SR);
    double f = midi_hz(midi);
    double gl, gr;
    pan_gains(pan, &gl, &gr);
    double p1 = 0.0, p2 = 0.0, p3 = 0.0;
    SVF fl = {0};
    for (size_t k = 0; k < len && i0 + k < i_lim; k++) {
        double t = (double)k / SR;
        double env = smoothstep(0.0, 0.024, t) * (1.0 - smoothstep(dur * 0.55, dur, t));
        p1 += f / SR;
        p2 += (f * 1.0045) / SR;
        p3 += (f * 0.5) / SR;
        double s = 0.55 * saw_blep(p1, f) + 0.45 * saw_blep(p2, f * 1.0045) + 0.38 * sin(TAU * p3);
        s = tanh(s * drive);
        double fc = 180.0 + (fc_peak - 180.0) * exp(-t / (dur * 0.55));
        double lp;
        svf_step(&fl, s, fc, 1.3, &lp, NULL, NULL);
        double v = lp * env * amp;
        bus_add(b, i0 + k, v * gl, v * gr, 0.24);
    }
}

/* Stereo supersaw chord (strings / brass / choir-formant) */
static void add_chord(Bus *b, double t0, double dur, const double *midis, int nm,
                      double amp, double att_s, double rel_s, double fc_lo, double fc_hi,
                      double send, int choir, double t_limit) {
    size_t i0 = (size_t)fmax(0.0, t0 * SR);
    size_t i_lim = (size_t)fmin((double)b->n, t_limit * SR);
    size_t len = (size_t)(dur * SR);
    double ph[8][5];
    double fbase[8];
    static const double det[5] = { -0.011, -0.005, 0.0, 0.005, 0.011 };
    int n_use = nm < 8 ? nm : 8;
    for (int m = 0; m < n_use; m++) {
        fbase[m] = midi_hz(midis[m]);
        for (int d = 0; d < 5; d++) ph[m][d] = rand_u();
    }
    SVF fl = {0}, fr = {0}, c1l = {0}, c1r = {0}, c2l = {0}, c2r = {0};
    const double inv_sr = 1.0 / (double)SR;
    for (size_t k = 0; k < len && i0 + k < i_lim; k++) {
        double t = (double)k * inv_sr;
        double env = smoothstep(0.0, att_s, t) * (1.0 - smoothstep(fmax(att_s, dur - rel_s), dur, t));
        double sl = 0.0, sr = 0.0;
        double vib = 1.0 + 0.0022 * sin(TAU * 5.1 * t);
        for (int m = 0; m < n_use; m++) {
            double fm = fbase[m] * vib;
            for (int d = 0; d < 5; d++) {
                double fv = fm * (1.0 + det[d]);
                ph[m][d] += fv * inv_sr;
                double s = saw_blep(ph[m][d], fv);
                double p = (d - 2.0) * 0.42;
                sl += s * (0.5 - 0.5 * p);
                sr += s * (0.5 + 0.5 * p);
            }
        }
        double norm = 1.0 / (nm * 2.2);
        sl *= norm;
        sr *= norm;
        double fc = fc_lo + (fc_hi - fc_lo) * smoothstep(0.0, fmin(dur * 0.5, 0.8), t);
        double lpl, lpr;
        svf_step(&fl, sl, fc, 0.9, &lpl, NULL, NULL);
        svf_step(&fr, sr, fc * 1.02, 0.9, &lpr, NULL, NULL);
        if (choir) {
            /* Warm 'Ah/Oh' dual formant layer */
            double f1 = 620.0 + 110.0 * sin(TAU * 0.23 * t);
            double f2 = 1120.0 + 160.0 * cos(TAU * 0.19 * t);
            double b1l, b1r, b2l, b2r;
            svf_step(&c1l, sl, f1, 4.2, NULL, &b1l, NULL);
            svf_step(&c1r, sr, f1 * 1.02, 4.2, NULL, &b1r, NULL);
            svf_step(&c2l, sl, f2, 4.8, NULL, &b2l, NULL);
            svf_step(&c2r, sr, f2 * 0.98, 4.8, NULL, &b2r, NULL);
            lpl = lpl * 0.62 + (b1l * 0.95 + b2l * 0.65);
            lpr = lpr * 0.62 + (b1r * 0.95 + b2r * 0.65);
        }
        bus_add(b, i0 + k, lpl * env * amp, lpr * env * amp, send);
    }
}

/* ---- Stereo Schroeder/FDN Algorithmic Reverb ---- */
typedef struct {
    float *buf;
    int len, idx;
    float fb, damp, store;
} Comb;

typedef struct {
    float *buf;
    int len, idx;
    float g;
} Allpass;

static inline float comb_step(Comb *c, float in, float fb_scale) {
    float out = c->buf[c->idx];
    c->store = out * (1.0f - c->damp) + c->store * c->damp;
    c->buf[c->idx] = in + c->store * (c->fb * fb_scale);
    if (++c->idx >= c->len) c->idx = 0;
    return out;
}

static inline float ap_step(Allpass *a, float in) {
    float bufout = a->buf[a->idx];
    float out = -in + bufout;
    a->buf[a->idx] = in + bufout * a->g;
    if (++a->idx >= a->len) a->idx = 0;
    return out;
}

static void apply_reverb(Bus *b, double t_drop, double t_dawn) {
    /* 48 kHz scaled Freeverb-like mutually-coprime stereo delays (8 combs total + 4 allpasses) */
    static const int cl_len[4] = { 1687, 1823, 1997, 2161 };
    static const int cr_len[4] = { 1721, 1861, 2029, 2203 };
    static const int al_len[2] = { 347, 113 };
    static const int ar_len[2] = { 367, 127 };
    Comb cl[4], cr[4];
    Allpass al[2], ar[2];
    for (int i = 0; i < 4; i++) {
        cl[i] = (Comb){ calloc((size_t)cl_len[i], sizeof(float)), cl_len[i], 0, 0.86f, 0.28f, 0.0f };
        cr[i] = (Comb){ calloc((size_t)cr_len[i], sizeof(float)), cr_len[i], 0, 0.86f, 0.28f, 0.0f };
    }
    for (int i = 0; i < 2; i++) {
        al[i] = (Allpass){ calloc((size_t)al_len[i], sizeof(float)), al_len[i], 0, 0.5f };
        ar[i] = (Allpass){ calloc((size_t)ar_len[i], sizeof(float)), ar_len[i], 0, 0.5f };
    }
    for (size_t i = 0; i < b->n; i++) {
        double t = (double)i / SR;
        /* Dramatic vacuum-gate during the 67.2-68.0 s eclipse breath, then lush hall for Dawn */
        float fb_scale = 1.0f;
        float wet_gain = 0.28f;
        if (t >= t_drop && t < t_dawn) {
            double u = (t - t_drop) / fmax(0.05, t_dawn - t_drop);
            fb_scale = (float)(0.15 + 0.25 * exp(-u * 10.0));
            wet_gain = (float)(0.28 * exp(-(t - t_drop) / 0.045));
        } else if (t >= t_dawn) {
            fb_scale = 1.04f;
            wet_gain = 0.36f;
        }
        float inl = b->sl[i] * 0.5f;
        float inr = b->sr[i] * 0.5f;
        float ol = 0.0f, or_ = 0.0f;
        for (int c = 0; c < 4; c++) {
            ol  += comb_step(&cl[c], inl, fb_scale);
            or_ += comb_step(&cr[c], inr, fb_scale);
        }
        for (int a = 0; a < 2; a++) {
            ol  = ap_step(&al[a], ol);
            or_ = ap_step(&ar[a], or_);
        }
        /* Slight stereo cross-feed for natural hall width */
        b->dl[i] += (ol * 0.85f + or_ * 0.15f) * wet_gain;
        b->dr[i] += (or_ * 0.85f + ol * 0.15f) * wet_gain;
    }
    for (int i = 0; i < 4; i++) { free(cl[i].buf); free(cr[i].buf); }
    for (int i = 0; i < 2; i++) { free(al[i].buf); free(ar[i].buf); }
}

static double measure_rms(const Bus *b, double t0, double t1) {
    size_t i0 = (size_t)clampd(t0 * SR, 0.0, (double)b->n);
    size_t i1 = (size_t)clampd(t1 * SR, 0.0, (double)b->n);
    if (i1 <= i0) return 0.0;
    double sum = 0.0;
    for (size_t i = i0; i < i1; i++) {
        double l = b->dl[i], r = b->dr[i];
        sum += 0.5 * (l * l + r * r);
    }
    return sqrt(sum / (double)(i1 - i0));
}

static inline double soft_clip(double x, double ceil_lin) {
    /* Transparent below 0.55, smooth tanh saturation to ceil_lin */
    double ax = fabs(x);
    double knee = 0.50;
    if (ax <= knee) return x;
    double head = ceil_lin - knee;
    double y = knee + head * tanh((ax - knee) / head);
    return x < 0.0 ? -y : y;
}

static int load_config(const char *path, Config *c) {
    memset(c, 0, sizeof(*c));
    c->t_act2 = 14.0; c->t_act3 = 28.0; c->t_act4 = 44.0; c->t_act5 = 58.0;
    c->t_drop = 67.2; c->t_dawn = 68.0; c->t_outro = 71.0; c->t_end = 76.0;
    c->t_purify = 11.7; c->t_horn = 44.0;
    c->rms_act1 = -24.0; c->rms_act2 = -18.0; c->rms_act3 = -14.0;
    c->rms_act4 = -11.0; c->rms_act5 = -8.5;  c->rms_dawn = -21.0;
    c->bit_depth = 16;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char key[64];
    double val;
    while (fscanf(f, "%63s %lf", key, &val) == 2) {
        if (!strcmp(key, "t_act2")) c->t_act2 = val;
        else if (!strcmp(key, "t_act3")) c->t_act3 = val;
        else if (!strcmp(key, "t_act4")) c->t_act4 = val;
        else if (!strcmp(key, "t_act5")) c->t_act5 = val;
        else if (!strcmp(key, "t_drop")) c->t_drop = val;
        else if (!strcmp(key, "t_dawn")) c->t_dawn = val;
        else if (!strcmp(key, "t_outro")) c->t_outro = val;
        else if (!strcmp(key, "t_end")) c->t_end = val;
        else if (!strcmp(key, "t_purify")) c->t_purify = val;
        else if (!strcmp(key, "t_horn")) c->t_horn = val;
        else if (!strcmp(key, "rms_act1")) c->rms_act1 = val;
        else if (!strcmp(key, "rms_act2")) c->rms_act2 = val;
        else if (!strcmp(key, "rms_act3")) c->rms_act3 = val;
        else if (!strcmp(key, "rms_act4")) c->rms_act4 = val;
        else if (!strcmp(key, "rms_act5")) c->rms_act5 = val;
        else if (!strcmp(key, "rms_dawn")) c->rms_dawn = val;
        else if (!strcmp(key, "bit_depth")) c->bit_depth = (int)val;
        else if (!strcmp(key, "orrery") && c->n_orrery < MAX_CUES) c->orrery[c->n_orrery++] = val;
        else if (!strcmp(key, "cut5") && c->n_cuts5 < MAX_CUES) c->cuts5[c->n_cuts5++] = val;
        else if (!strcmp(key, "cut4") && c->n_cuts4 < MAX_CUES) c->cuts4[c->n_cuts4++] = val;
    }
    fclose(f);
    return 1;
}

static void write_u16(FILE *f, uint16_t v) {
    uint8_t b[2] = { (uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF) };
    fwrite(b, 1, 2, f);
}
static void write_u32(FILE *f, uint32_t v) {
    uint8_t b[4] = { (uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF),
                     (uint8_t)((v >> 16) & 0xFF), (uint8_t)((v >> 24) & 0xFF) };
    fwrite(b, 1, 4, f);
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: score_synth <cfg.txt> <out.wav>\n"); return 2; }
    Config c;
    if (!load_config(argv[1], &c)) { fprintf(stderr, "failed to read cfg\n"); return 2; }

    size_t n = (size_t)llround(c.t_end * SR);
    Bus b = {
        calloc(n, sizeof(float)), calloc(n, sizeof(float)),
        calloc(n, sizeof(float)), calloc(n, sizeof(float)), n
    };
    if (!b.dl || !b.dr || !b.sl || !b.sr) { fprintf(stderr, "oom\n"); return 2; }

    /* =====================================================================
     * ACT I (0 -> t_act2): Intimate D-Dorian/Lydian harp, bowed-glass pad,
     *                      distant 0.42 Hz Orrery sub-breath
     * ===================================================================== */
    {
        size_t i1 = (size_t)fmin((double)n, (c.t_act2 + 1.5) * SR);
        SVF nl = {0}, nr = {0};
        for (size_t i = 0; i < i1; i++) {
            double t = (double)i / SR;
            double env = smoothstep(0.0, 2.2, t) * (1.0 - smoothstep(c.t_act2 - 0.5, c.t_act2 + 1.5, t));
            /* 0.42 Hz Orrery sub-breath (D1 + D2) */
            double pulse = 0.65 + 0.35 * sin(TAU * 0.42 * t - 0.8);
            double sub = (0.65 * sin(TAU * 36.708 * t) + 0.30 * sin(TAU * 73.416 * t)) * pulse * 0.14;
            /* Airy bowed-glass pad: D3, A3, E4, B4 (Dorian/Lydian glow) */
            double lfo = 0.5 + 0.5 * sin(TAU * 0.11 * t);
            double gl = 0.08 * sin(TAU * 146.83 * t)
                      + 0.07 * sin(TAU * 220.00 * 1.002 * t + 0.4)
                      + 0.05 * sin(TAU * 329.63 * t + 1.1) * (0.6 + 0.4 * lfo)
                      + 0.035 * sin(TAU * 493.88 * 0.999 * t) * lfo;
            double gr = 0.08 * sin(TAU * 146.83 * 1.0015 * t + 0.6)
                      + 0.07 * sin(TAU * 220.00 * 0.9985 * t)
                      + 0.05 * sin(TAU * 329.63 * 1.001 * t) * (1.0 - 0.4 * lfo)
                      + 0.035 * sin(TAU * 493.88 * 1.001 * t + 1.7) * (1.0 - lfo);
            double bpl, bpr;
            svf_step(&nl, rand_n(), 920.0 + 260.0 * lfo, 3.5, NULL, &bpl, NULL);
            svf_step(&nr, rand_n(), 980.0 - 220.0 * lfo, 3.5, NULL, &bpr, NULL);
            bus_add(&b, i, (sub + gl + bpl * 0.025) * env, (sub + gr + bpr * 0.025) * env, 0.55);
        }
        /* Sparse haunting D-Dorian/Lydian harp & felt-piano notes */
        static const double ht[] = { 0.4, 1.5, 2.7, 3.8, 5.1, 6.2, 7.1, 8.3, 9.6, 10.5, 11.2, 12.6, 13.3 };
        static const double hm[] = { 50,  57,  64,  65,  50,  62,  69,  71,  57,  64,   66,   74,   69   };
        static const double hp[] = {-0.3, 0.25,-0.15,0.35,-0.2,0.3,-0.35,0.2, -0.25,0.15,0.35,-0.1, 0.25 };
        for (int k = 0; k < 13; k++) {
            if (ht[k] < c.t_act2) {
                add_harp(&b, ht[k], hm[k], 0.14 + 0.004 * k, 3.2, hp[k], 0.62, k >= 9);
            }
        }
        /* Purification shimmer on exact purify_0 timestamp */
        add_bell(&b, c.t_purify, 62.0, 0.12, 3.4, -0.2, 0.72);
        add_bell(&b, c.t_purify + 0.08, 66.0, 0.10, 3.4, 0.2, 0.72);
        add_bell(&b, c.t_purify + 0.16, 69.0, 0.10, 3.6, 0.0, 0.72);
        add_bell(&b, c.t_purify + 0.26, 76.0, 0.08, 3.6, 0.3, 0.75);
    }

    /* =====================================================================
     * ACT II (t_act2 -> t_act3): Pulsing low cello ostinato (104 BPM),
     *        shimmering metallic risers, massive sub-drop & gong/BRAAM
     *        on exact orrery_hit timestamps!
     * ===================================================================== */
    {
        double step = 60.0 / 104.0 / 2.0; /* 8th notes */
        static const double pat[8] = { 38, 38, 41, 38, 43, 38, 45, 43 };
        int idx = 0;
        for (double t = c.t_act2; t < c.t_act3 - 0.05; t += step, idx++) {
            double u = (t - c.t_act2) / (c.t_act3 - c.t_act2);
            double acc = (idx % 4 == 0) ? 1.25 : ((idx % 2 == 0) ? 1.0 : 0.78);
            double pan = (idx % 2 == 0) ? -0.22 : 0.22;
            add_cello(&b, t, step * 0.92, pat[idx % 8], (0.20 + 0.14 * u) * acc,
                      520.0 + 950.0 * u, 1.35 + 0.6 * u, pan, c.t_act3 + 0.3);
        }
        /* Shimmering high drone pad */
        static const double pad2[3] = { 50, 57, 64 };
        add_chord(&b, c.t_act2, c.t_act3 - c.t_act2 + 0.4, pad2, 3, 0.16, 1.2, 0.8, 350.0, 1400.0, 0.55, 0, c.t_act3 + 0.5);
        /* Risers & BRAAMs on every Act II orrery_hit */
        for (int k = 0; k < c.n_orrery; k++) {
            double th = c.orrery[k];
            if (th >= c.t_act2 && th < c.t_act3) {
                double rs = fmax(c.t_act2, th - 3.6);
                add_riser(&b, rs, th, 0.24, 280.0, 5200.0, 1);
                add_braam(&b, th, 38.0, 0.42, 3.2, c.t_act3 + 1.0, 1, 1.55);
            }
        }
        add_riser(&b, c.t_act3 - 2.4, c.t_act3, 0.22, 320.0, 4800.0, 1);
    }

    /* =====================================================================
     * ACT III (t_act3 -> t_act4): 118 BPM taiko/war-drum groove, gritty
     *         descending bowed-bass (D -> C -> Bb -> A), tense string stabs
     * ===================================================================== */
    {
        double beat = 60.0 / 118.0;
        double s16 = beat * 0.25;
        static const double roots[4] = { 38, 36, 34, 33 }; /* D2, C2, Bb1, A1 */
        int step_i = 0;
        for (double t = c.t_act3; t < c.t_act4 - 0.02; t += s16, step_i++) {
            int pos = step_i % 16;
            int bar = step_i / 16;
            double u = (t - c.t_act3) / (c.t_act4 - c.t_act3);
            double root = roots[(bar / 2) % 4];
            /* Taiko groove */
            if (pos == 0 || pos == 6 || pos == 10) {
                add_taiko(&b, t, (pos == 0 ? 0.58 : 0.44) * (0.85 + 0.25 * u), 54.0, 0.48, 0.0, 0.28, c.t_act4 + 0.3);
            } else if (pos == 3 || pos == 12 || pos == 14) {
                add_taiko(&b, t, 0.30 * (0.85 + 0.25 * u), 84.0, 0.28, (pos == 3 ? -0.45 : 0.45), 0.32, c.t_act4 + 0.3);
            }
            if (pos == 4 || pos == 12) {
                add_snare(&b, t, 0.26 * (0.85 + 0.25 * u), (pos == 4 ? -0.15 : 0.15), 0.30, c.t_act4 + 0.2);
            } else if (pos == 15 && (bar % 2 == 1)) {
                add_snare(&b, t, 0.20, 0.3, 0.30, c.t_act4 + 0.2);
            }
            /* Gritty 8th-note bowed bass pulse */
            if (pos % 2 == 0) {
                double note = (pos == 14) ? root + 7.0 : root;
                add_cello(&b, t, s16 * 1.85, note, (0.30 + 0.10 * u) * (pos == 0 ? 1.2 : 0.9),
                          950.0 + 900.0 * u, 2.2, (pos % 4 == 0 ? -0.18 : 0.18), c.t_act4 + 0.2);
            }
            /* Tense syncopated string stabs */
            if (pos == 0 || pos == 6 || pos == 10 || (pos == 14 && bar % 2 == 1)) {
                double stab[3] = { root + 12.0, root + 19.0, root + 24.0 + ((bar % 2) ? 3.0 : 2.0) };
                add_chord(&b, t, s16 * 2.1, stab, 3, 0.22 + 0.08 * u, 0.015, 0.14, 700.0, 3200.0, 0.36, 0, c.t_act4 + 0.2);
            }
        }
        add_riser(&b, c.t_act3 + 5.5, c.t_act3 + 8.0, 0.22, 350.0, 4200.0, 0);
        add_riser(&b, c.t_act4 - 3.6, c.t_act4, 0.32, 300.0, 6800.0, 1);
    }

    /* =====================================================================
     * ACT IV (t_act4 -> t_act5): Heroic roaring brass war-horn at 44.0 s,
     *        128 BPM double-time war-drums, epic D-minor/Dorian brass &
     *        choir supersaw chords, anvil/metallic clash hits
     * ===================================================================== */
    {
        add_war_horn(&b, c.t_horn, 4.0, 0.42, c.t_act5);
        add_braam(&b, c.t_horn, 38.0, 0.24, 2.2, c.t_act5, 0, 1.3);
        /* Second swelling war-horn answering across the 50k-unit crane pullback */
        if (c.t_act4 + 8.8 < c.t_act5) {
            add_war_horn(&b, c.t_act4 + 8.8, 4.8, 0.50, c.t_act5);
        }

        double beat = 60.0 / 128.0;
        double s16 = beat * 0.25;
        static const double prog[4][5] = {
            { 38, 50, 57, 62, 65 }, /* Dm */
            { 34, 46, 53, 58, 62 }, /* Bb */
            { 36, 48, 55, 60, 64 }, /* C */
            { 33, 45, 52, 57, 61 }, /* A (heroic dominant) */
        };
        double bar_dur = beat * 4.0;
        int bi = 0;
        for (double t = c.t_act4; t < c.t_act5 - 0.1; t += bar_dur * 2.0, bi++) {
            double dur = fmin(bar_dur * 2.0, c.t_act5 - t + 0.15);
            double u = (t - c.t_act4) / fmax(1.0, c.t_act5 - c.t_act4);
            add_chord(&b, t, dur, prog[bi % 4], 5, 0.34 + 0.26 * u, 0.08, 0.25, 900.0, 4600.0 + 1400.0 * u, 0.46, 1, c.t_act5 + 0.2);
        }
        int step_i = 0;
        for (double t = c.t_act4; t < c.t_act5 - 0.02; t += s16, step_i++) {
            int pos = step_i % 16;
            int bar = step_i / 16;
            double u = (t - c.t_act4) / (c.t_act5 - c.t_act4);
            /* Double-time pounding war-drums */
            if (pos % 4 == 0 || pos == 6 || pos == 14) {
                add_taiko(&b, t, (pos % 8 == 0 ? 0.68 : 0.50), 50.0, 0.36, 0.0, 0.24, c.t_act5 + 0.2);
            } else if (pos % 2 == 1 && (pos == 3 || pos == 7 || pos == 11 || pos == 15)) {
                add_taiko(&b, t, 0.34, 92.0, 0.20, (pos % 4 == 3 ? -0.55 : 0.55), 0.28, c.t_act5 + 0.2);
            }
            if (pos == 2 || pos == 6 || pos == 10 || pos == 14) {
                add_snare(&b, t, 0.30, (pos % 4 == 2 ? -0.2 : 0.2), 0.28, c.t_act5 + 0.2);
            }
            if ((pos == 4 || pos == 12) && (bar % 2 == 1)) {
                add_anvil(&b, t, 0.28 + 0.08 * u, (pos == 4 ? -0.45 : 0.45), c.t_act5 + 0.2);
            }
            if (pos % 2 == 0) {
                double root = prog[(bar / 2) % 4][0];
                add_cello(&b, t, s16 * 1.8, root, 0.34, 1500.0 + 700.0 * u, 2.4, 0.0, c.t_act5 + 0.2);
            }
        }
        for (int k = 0; k < c.n_cuts4; k++) {
            if (c.cuts4[k] > c.t_act4 + 0.1 && c.cuts4[k] < c.t_act5) {
                add_anvil(&b, c.cuts4[k], 0.36, 0.0, c.t_act5);
                add_taiko(&b, c.cuts4[k], 0.65, 44.0, 0.55, 0.0, 0.35, c.t_act5);
            }
        }
        for (int k = 0; k < c.n_orrery; k++) {
            if (c.orrery[k] >= c.t_act4 && c.orrery[k] < c.t_act5) {
                add_braam(&b, c.orrery[k], 38.0, 0.44, 2.4, c.t_act5 + 0.2, 1, 1.8);
            }
        }
        add_riser(&b, c.t_act5 - 3.2, c.t_act5, 0.38, 350.0, 8200.0, 1);
    }

    /* =====================================================================
     * ACT V (t_act5 -> t_drop): COMPLETELY UNHINGED 138 BPM CLIMAX!
     *       Relentless taiko/double-kick, distorted BRAAM on every cut,
     *       screaming dissonant-to-triumphant harmonic riser, cascading
     *       stereo arpeggios, wide filtered noise roar!
     * ===================================================================== */
    {
        double beat = 60.0 / 138.0;
        double s16 = beat * 0.25;
        static const double arp[8] = { 62, 65, 69, 74, 77, 74, 73, 69 };
        int step_i = 0;
        for (double t = c.t_act5; t < c.t_drop - 0.01; t += s16, step_i++) {
            int pos = step_i % 16;
            double u = (t - c.t_act5) / fmax(0.1, c.t_drop - c.t_act5);
            /* Relentless double-kick + taiko */
            if (pos % 2 == 0 || u > 0.55) {
                add_taiko(&b, t, (pos % 4 == 0 ? 0.78 : 0.52), 48.0, 0.24, 0.0, 0.16, c.t_drop);
            }
            if (pos % 4 == 2) {
                add_snare(&b, t, 0.42, (pos % 8 == 2 ? -0.25 : 0.25), 0.22, c.t_drop);
            }
            if (pos == 0 || pos == 8) {
                add_anvil(&b, t, 0.34, (pos == 0 ? -0.5 : 0.5), c.t_drop);
            }
            /* Cascading shimmering stereo-ping-pong arpeggio */
            double note = arp[step_i % 8] + (u > 0.68 ? 12.0 : 0.0);
            if (u > 0.80 && (step_i % 8 == 1 || step_i % 8 == 4)) note += 1.0; /* resolve to triumphant D major! */
            double pan = (step_i % 2 == 0) ? -0.78 : 0.78;
            add_harp(&b, t, note, 0.24 + 0.10 * u, fmin(0.28, c.t_drop - t), pan, 0.32, 1);
            /* Distorted driving sub-bass */
            if (pos % 2 == 0) {
                double bn = (u < 0.35) ? 38.0 : (u < 0.68 ? 39.0 : 38.0); /* tense Phrygian Eb -> D */
                add_cello(&b, t, s16 * 1.9, bn, 0.48, 2200.0 + 1800.0 * u, 3.6, 0.0, c.t_drop);
            }
        }
        /* Massive stacked brass/choir wall */
        static const double w1[5] = { 38, 45, 50, 56, 62 }; /* dissonant tritone tension */
        static const double w2[5] = { 38, 45, 50, 57, 62 }; /* blazing open D5 */
        double mid = c.t_act5 + (c.t_drop - c.t_act5) * 0.52;
        add_chord(&b, c.t_act5, mid - c.t_act5 + 0.1, w1, 5, 0.52, 0.04, 0.15, 1400.0, 6200.0, 0.34, 1, c.t_drop);
        add_chord(&b, mid, c.t_drop - mid, w2, 5, 0.60, 0.04, 0.05, 1800.0, 8200.0, 0.34, 1, c.t_drop);

        /* Distorted BRAAM on every Act V shot cut & orrery_hit */
        for (int k = 0; k < c.n_cuts5; k++) {
            if (c.cuts5[k] >= c.t_act5 - 0.01 && c.cuts5[k] < c.t_drop - 0.2) {
                add_braam(&b, c.cuts5[k], 38.0, 0.62, 2.2, c.t_drop, 1, 2.8);
            }
        }
        for (int k = 0; k < c.n_orrery; k++) {
            if (c.orrery[k] > c.t_act5 + 0.2 && c.orrery[k] < c.t_drop - 0.15) {
                add_braam(&b, c.orrery[k], 38.0, 0.42, 1.4, c.t_drop, 0, 2.6);
            }
        }

        /* Screaming dissonant-to-triumphant harmonic riser + stereo-wide noise roar */
        size_t i0 = (size_t)(c.t_act5 * SR);
        size_t i1 = (size_t)fmin((double)n, c.t_drop * SR);
        double dur = c.t_drop - c.t_act5;
        double rp[4] = {0};
        SVF rl = {0}, rr = {0};
        for (size_t i = i0; i < i1; i++) {
            double u = (double)(i - i0) / (dur * SR);
            double env = 0.25 + 0.75 * pow(u, 1.45);
            /* Dissonant cluster converging onto D5/A5/D6 */
            double base = 293.66 * pow(2.0, u * 1.5);
            double diss = (1.0 - smoothstep(0.65, 0.98, u));
            double f0 = base;
            double f1 = base * (1.498 - 0.084 * diss); /* tritone -> fifth */
            double f2 = base * (2.000 - 0.112 * diss); /* min7/maj7 -> octave */
            double f3 = base * (2.000 + 0.060 * diss); /* min9 -> octave */
            rp[0] += f0 / SR; rp[1] += f1 / SR; rp[2] += f2 / SR; rp[3] += f3 / SR;
            double sl = saw_blep(rp[0], f0) + 0.8 * saw_blep(rp[2], f2);
            double sr = saw_blep(rp[1], f1) + 0.8 * saw_blep(rp[3], f3);
            double bpl, bpr;
            double fc = 650.0 * pow(12.0, u);
            svf_step(&rl, rand_n(), fc, 1.6, NULL, &bpl, NULL);
            svf_step(&rr, rand_n(), fc * 1.09, 1.6, NULL, &bpr, NULL);
            /* Crisp 14 ms micro-fade right at t_drop to avoid click */
            double cut = 1.0 - smoothstep(c.t_drop - 0.014, c.t_drop, (double)i / SR);
            bus_add(&b, i, (tanh(sl * 1.4) * 0.22 + bpl * 0.34) * env * cut,
                           (tanh(sr * 1.4) * 0.22 + bpr * 0.34) * env * cut, 0.28);
        }
        /* Hard micro-fade of any dry spillover right at t_drop */
        size_t id = (size_t)fmin((double)n, c.t_drop * SR);
        size_t fade_n = (size_t)(0.018 * SR);
        for (size_t k = 0; k < fade_n && id >= fade_n; k++) {
            size_t idx = id - fade_n + k;
            float g = (float)(1.0 - (double)k / fade_n);
            b.dl[idx] *= g; b.dr[idx] *= g;
        }
    }

    /* =====================================================================
     * ECLIPSE BREATH (t_drop -> t_dawn): Sudden dramatic silence + faint
     *                distant double-thump heartbeat tail
     * ===================================================================== */
    {
        double hb1 = c.t_drop + 0.22;
        double hb2 = c.t_drop + 0.44;
        if (hb1 < c.t_dawn - 0.1) add_taiko(&b, hb1, 0.055, 42.0, 0.22, 0.0, 0.05, c.t_dawn);
        if (hb2 < c.t_dawn - 0.05) add_taiko(&b, hb2, 0.038, 38.0, 0.20, 0.0, 0.05, c.t_dawn);
    }

    /* =====================================================================
     * RADIANT DAWN & OUTRO (t_dawn -> t_end): Luminous warm Dmaj9 / Lydian
     *        swelling choir-pad + single crystalline harp bell -> silence
     * ===================================================================== */
    {
        double dur = c.t_end - c.t_dawn;
        static const double dmaj9[7] = { 38, 45, 50, 54, 61, 64, 69 }; /* D2 A2 D3 F#3 C#4 E4 A4 */
        add_chord(&b, c.t_dawn, dur, dmaj9, 7, 0.30, 1.35, 3.2, 420.0, 2200.0, 0.68, 1, c.t_end);
        /* Gentle Lydian G#4 -> A4 shimmer in pure sines */
        size_t i0 = (size_t)(c.t_dawn * SR);
        for (size_t i = i0; i < n; i++) {
            double t = (double)(i - i0) / SR;
            double env = smoothstep(0.0, 1.6, t) * (1.0 - smoothstep(dur * 0.48, dur, t));
            double res = smoothstep(1.8, 3.2, t);
            double f_lyd = midi_hz(68.0) * (1.0 - res) + midi_hz(69.0) * res;
            double s1 = sin(TAU * f_lyd * t) * 0.045;
            double s2 = sin(TAU * midi_hz(74.0) * t + 0.5) * 0.035;
            double sub = sin(TAU * midi_hz(26.0) * t) * 0.06;
            bus_add(&b, i, (s1 + s2 * 0.7 + sub) * env, (s1 * 0.7 + s2 + sub) * env, 0.65);
        }
        /* Single crystalline harp bell at Dawn + delicate title-card echo */
        add_bell(&b, c.t_dawn + 0.12, 74.0, 0.18, fmin(6.8, dur - 0.2), 0.0, 0.75);
        add_harp(&b, c.t_dawn + 0.14, 62.0, 0.12, fmin(5.5, dur - 0.2), -0.25, 0.70, 1);
        if (c.t_outro < c.t_end - 1.5) {
            add_bell(&b, c.t_outro + 0.05, 81.0, 0.09, c.t_end - c.t_outro - 0.2, 0.2, 0.78);
        }
    }

    /* ---- Apply Stereo Algorithmic Reverb ---- */
    apply_reverb(&b, c.t_drop, c.t_dawn);

    /* ---- Two-Pass Smooth Section RMS Calibration (preserves internal dynamics!) ---- */
    double r1 = measure_rms(&b, 0.0, c.t_act2);
    double r2 = measure_rms(&b, c.t_act2, c.t_act3);
    double r3 = measure_rms(&b, c.t_act3, c.t_act4);
    double r4 = measure_rms(&b, c.t_act4, c.t_act5);
    double r5 = measure_rms(&b, c.t_act5, c.t_drop);
    double rd = measure_rms(&b, c.t_dawn, c.t_end);

    /* Slightly overshoot Act IV/V pre-softclip target so post-tanh RMS lands right on target */
    double g1 = r1 > 1e-6 ? db_to_lin(c.rms_act1) / r1 : 1.0;
    double g2 = r2 > 1e-6 ? db_to_lin(c.rms_act2) / r2 : 1.0;
    double g3 = r3 > 1e-6 ? db_to_lin(c.rms_act3) / r3 : 1.0;
    double g4 = r4 > 1e-6 ? db_to_lin(c.rms_act4 + 0.20) / r4 : 1.0;
    double g5 = r5 > 1e-6 ? db_to_lin(c.rms_act5 + 0.72) / r5 : 1.0;
    double gd = rd > 1e-6 ? db_to_lin(c.rms_dawn) / rd : 1.0;

    for (size_t i = 0; i < n; i++) {
        double t = (double)i / SR;
        double g = g1;
        if (t < c.t_drop) {
            g = g1;
            g += (g2 - g1) * smoothstep(c.t_act2 - 0.6, c.t_act2 + 0.6, t);
            g += (g3 - g2) * smoothstep(c.t_act3 - 0.4, c.t_act3 + 0.4, t);
            g += (g4 - g3) * smoothstep(c.t_act4 - 0.3, c.t_act4 + 0.3, t);
            g += (g5 - g4) * smoothstep(c.t_act5 - 0.25, c.t_act5 + 0.25, t);
            /* Subtle continuous crescendo across Act IV so 44->58s keeps building */
            if (t >= c.t_act4 && t < c.t_act5) {
                double u4 = (t - c.t_act4) / fmax(1.0, c.t_act5 - c.t_act4);
                g *= (0.86 + 0.28 * u4);
            }
        } else if (t < c.t_dawn) {
            /* Keep heartbeat breath quiet and dramatic */
            g = 0.65;
        } else {
            double end_fade = 1.0 - smoothstep(c.t_end - 1.2, c.t_end, t);
            g = gd * end_fade;
        }
        b.dl[i] = (float)(b.dl[i] * g);
        b.dr[i] = (float)(b.dr[i] * g);
    }

    /* ---- Smooth Soft-Clipper + Strict <= -1.0 dBFS Ceiling + NaN Guard ---- */
    const double ceil_lin = 0.880; /* -1.11 dBFS (strictly <= -1.0 dBFS after PCM rounding) */
    size_t nan_count = 0;
    double peak = 0.0;
    for (size_t i = 0; i < n; i++) {
        double l = b.dl[i], r = b.dr[i];
        if (!isfinite(l)) { l = 0.0; nan_count++; }
        if (!isfinite(r)) { r = 0.0; nan_count++; }
        l = clampd(soft_clip(l, ceil_lin), -ceil_lin, ceil_lin);
        r = clampd(soft_clip(r, ceil_lin), -ceil_lin, ceil_lin);
        b.dl[i] = (float)l;
        b.dr[i] = (float)r;
        if (fabs(l) > peak) peak = fabs(l);
        if (fabs(r) > peak) peak = fabs(r);
    }

    /* ---- Write PCM WAV (16-bit or 24-bit, 48 kHz stereo) ---- */
    int bd = (c.bit_depth == 24) ? 24 : 16;
    int bps = bd / 8;
    uint32_t data_bytes = (uint32_t)(n * 2 * (size_t)bps);
    FILE *out = fopen(argv[2], "wb");
    if (!out) { fprintf(stderr, "cannot open %s\n", argv[2]); return 2; }
    fwrite("RIFF", 1, 4, out);
    write_u32(out, 36u + data_bytes);
    fwrite("WAVEfmt ", 1, 8, out);
    write_u32(out, 16u);
    write_u16(out, 1u); /* PCM */
    write_u16(out, 2u); /* stereo */
    write_u32(out, (uint32_t)SR);
    write_u32(out, (uint32_t)(SR * 2 * bps));
    write_u16(out, (uint16_t)(2 * bps));
    write_u16(out, (uint16_t)bd);
    fwrite("data", 1, 4, out);
    write_u32(out, data_bytes);

    uint8_t *chunk = malloc(4096 * 2 * (size_t)bps);
    for (size_t i = 0; i < n; ) {
        size_t cnt = n - i;
        if (cnt > 4096) cnt = 4096;
        size_t p = 0;
        for (size_t k = 0; k < cnt; k++) {
            double s[2] = { b.dl[i + k], b.dr[i + k] };
            for (int ch = 0; ch < 2; ch++) {
                if (bd == 16) {
                    /* Subtle TPDF dither */
                    double d = (rand_u() - rand_u()) * 0.5;
                    long v = lround(s[ch] * 32767.0 + d);
                    if (v < -32767) v = -32767;
                    if (v > 32767) v = 32767;
                    uint16_t u = (uint16_t)(int16_t)v;
                    chunk[p++] = (uint8_t)(u & 0xFF);
                    chunk[p++] = (uint8_t)((u >> 8) & 0xFF);
                } else {
                    long v = lround(s[ch] * 8388607.0);
                    if (v < -8388607) v = -8388607;
                    if (v > 8388607) v = 8388607;
                    uint32_t u = (uint32_t)(int32_t)v;
                    chunk[p++] = (uint8_t)(u & 0xFF);
                    chunk[p++] = (uint8_t)((u >> 8) & 0xFF);
                    chunk[p++] = (uint8_t)((u >> 16) & 0xFF);
                }
            }
        }
        fwrite(chunk, 1, p, out);
        i += cnt;
    }
    free(chunk);
    fclose(out);

    /* ---- Print concise machine-readable stats ---- */
    printf("STATS nan=%zu peak_db=%.2f dur=%.2f sr=%d bits=%d\n",
           nan_count, lin_to_db(peak), c.t_end, SR, bd);
    printf("ACT act1=%.2f act2=%.2f act3=%.2f act4=%.2f act5=%.2f breath=%.2f dawn=%.2f\n",
           lin_to_db(measure_rms(&b, 0.0, c.t_act2)),
           lin_to_db(measure_rms(&b, c.t_act2, c.t_act3)),
           lin_to_db(measure_rms(&b, c.t_act3, c.t_act4)),
           lin_to_db(measure_rms(&b, c.t_act4, c.t_act5)),
           lin_to_db(measure_rms(&b, c.t_act5, c.t_drop)),
           lin_to_db(measure_rms(&b, c.t_drop, c.t_dawn)),
           lin_to_db(measure_rms(&b, c.t_dawn, c.t_end)));
    printf("RMS10");
    for (double t = 0.0; t < c.t_end - 1e-6; t += 10.0) {
        double te = fmin(c.t_end, t + 10.0);
        printf(" %.0f-%.0f:%.2f", t, te, lin_to_db(measure_rms(&b, t, te)));
    }
    printf("\n");

    free(b.dl); free(b.dr); free(b.sl); free(b.sr);
    return nan_count > 0 ? 1 : 0;
}
"""


def extract_cues(manifest: dict, extra_tail_s: float = 0.0, bit_depth: int = 16) -> dict:
    acts = {a["id"]: a for a in manifest.get("acts", [])}
    shots = manifest.get("shots", [])
    outro = manifest.get("outro", {})

    t_act2 = float(acts.get("act2", {}).get("start", 14.0))
    t_act3 = float(acts.get("act3", {}).get("start", 28.0))
    t_act4 = float(acts.get("act4", {}).get("start", 44.0))
    t_act5 = float(acts.get("act5", {}).get("start", 58.0))
    t_drop = float(acts.get("breath", {}).get("start", 67.2))
    t_dawn = float(acts.get("dawn", {}).get("start", 68.0))
    t_outro = float(outro.get("start", 71.0)) + extra_tail_s
    t_end = float(manifest.get("total_duration", 76.0)) + extra_tail_s

    orrery: list[float] = []
    cuts4: list[float] = []
    cuts5: list[float] = []
    t_purify = 11.7
    t_horn = t_act4

    for s in shots:
        st = float(s["start"])
        if s.get("act") == "act4":
            cuts4.append(st)
        elif s.get("act") == "act5":
            cuts5.append(st)
        if s.get("smash_black_s"):
            t_drop = st + float(s["duration"]) - float(s["smash_black_s"])
            t_dawn = st + float(s["duration"])
        for k in s.get("keys", []):
            act = k.get("action", "")
            gt = st + float(k.get("t", 0.0))
            if act == "orrery_hit":
                orrery.append(gt)
            elif act == "purify_0" and s.get("act") == "act1":
                t_purify = gt
            elif act == "war_horn":
                t_horn = gt

    return {
        "t_act2": t_act2,
        "t_act3": t_act3,
        "t_act4": t_act4,
        "t_act5": t_act5,
        "t_drop": t_drop,
        "t_dawn": t_dawn,
        "t_outro": t_outro,
        "t_end": t_end,
        "t_purify": t_purify,
        "t_horn": t_horn,
        "rms_act1": float(acts.get("act1", {}).get("target_rms_db", -24.0)),
        "rms_act2": float(acts.get("act2", {}).get("target_rms_db", -18.0)),
        "rms_act3": float(acts.get("act3", {}).get("target_rms_db", -14.0)),
        "rms_act4": float(acts.get("act4", {}).get("target_rms_db", -11.0)),
        "rms_act5": float(acts.get("act5", {}).get("target_rms_db", -8.5)),
        "rms_dawn": float(acts.get("dawn", {}).get("target_rms_db", -21.0)),
        "bit_depth": bit_depth,
        "orrery": sorted(orrery),
        "cut4": sorted(cuts4),
        "cut5": sorted(cuts5),
    }


def find_compiler() -> str | None:
    for cc in ("clang", "cc", "gcc"):
        p = shutil.which(cc)
        if p:
            return p
    return None


def render_score(
    manifest_path: Path,
    out_path: Path,
    bit_depth: int = 16,
    extra_tail_s: float = 0.0,
    quiet: bool = False,
) -> dict:
    t0 = time.perf_counter()
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    cues = extract_cues(manifest, extra_tail_s=extra_tail_s, bit_depth=bit_depth)

    cc = find_compiler()
    if not cc:
        raise RuntimeError("No C compiler (clang/cc/gcc) found on PATH to build trailer_score DSP helper.")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="sunstring_score_") as td:
        tdp = Path(td)
        src = tdp / "score_synth.c"
        exe = tdp / "score_synth"
        cfg = tdp / "cues.txt"
        src.write_text(C_ENGINE, encoding="utf-8")

        lines = []
        for k, v in cues.items():
            if isinstance(v, list):
                for item in v:
                    lines.append(f"{k} {item:.6f}")
            else:
                lines.append(f"{k} {v}")
        cfg.write_text("\n".join(lines) + "\n", encoding="utf-8")

        # Note: intentionally omit -ffast-math so isfinite() strictly catches NaN/Inf.
        subprocess.run(
            [cc, "-std=c99", "-O2", "-Wall", "-Wextra", str(src), "-o", str(exe), "-lm"],
            check=True,
        )
        proc = subprocess.run(
            [str(exe), str(cfg), str(out_path)],
            check=True,
            capture_output=True,
            text=True,
        )

    elapsed = time.perf_counter() - t0
    info: dict = {"elapsed_s": round(elapsed, 3), "compiler": os.path.basename(cc), "out": str(out_path)}
    for line in proc.stdout.strip().splitlines():
        parts = line.split()
        if not parts:
            continue
        tag = parts[0]
        if tag == "STATS":
            for kv in parts[1:]:
                k, v = kv.split("=", 1)
                info[k] = float(v) if "." in v else int(v)
        elif tag == "ACT":
            info["acts_db"] = {kv.split("=")[0]: float(kv.split("=")[1]) for kv in parts[1:]}
        elif tag == "RMS10":
            info["rms10_db"] = [(kv.split(":")[0], float(kv.split(":")[1])) for kv in parts[1:]]

    if not quiet:
        print(
            f"[trailer_score] wrote {out_path} ({info.get('dur', 0):.1f}s, "
            f"{info.get('sr', 48000)} Hz stereo {info.get('bits', bit_depth)}-bit) "
            f"in {elapsed:.2f}s via {info['compiler']}"
        )
        print(f"[trailer_score] peak={info.get('peak_db', 0):.2f} dBFS  nan={info.get('nan', 0)}")
        if "acts_db" in info:
            acts_s = "  ".join(f"{k}={v:.1f}dB" for k, v in info["acts_db"].items())
            print(f"[trailer_score] acts:  {acts_s}")
        if "rms10_db" in info:
            r10_s = "  ".join(f"{k}s={v:.1f}dB" for k, v in info["rms10_db"])
            print(f"[trailer_score] rms10: {r10_s}")
    return info


def verify_wav(out_path: Path) -> tuple[float, int]:
    """Independent Python-side check of WAV header, sample count, and peak dBFS."""
    with wave.open(str(out_path), "rb") as wf:
        ch = wf.getnchannels()
        sw = wf.getsampwidth()
        sr = wf.getframerate()
        nf = wf.getnframes()
        assert ch == 2 and sr == 48000 and nf > 0, f"Unexpected WAV format: {ch}ch {sr}Hz {nf}f"
        peak = 0
        chunk_frames = 65536
        if sw == 2:
            while True:
                raw = wf.readframes(chunk_frames)
                if not raw:
                    break
                vals = struct.unpack(f"<{len(raw) // 2}h", raw)
                for v in vals:
                    av = -v if v < 0 else v
                    if av > peak:
                        peak = av
            peak_db = 20.0 * math.log10(max(peak, 1) / 32768.0)
        else:
            while True:
                raw = wf.readframes(chunk_frames)
                if not raw:
                    break
                for i in range(0, len(raw), 3):
                    v = int.from_bytes(raw[i : i + 3], "little", signed=True)
                    av = -v if v < 0 else v
                    if av > peak:
                        peak = av
            peak_db = 20.0 * math.log10(max(peak, 1) / 8388608.0)
    return peak_db, nf


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Synthesize SUNSTRING escalating 48 kHz stereo trailer score.")
    ap.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST, help="Path to sunstring_trailer.json")
    ap.add_argument("--out", type=Path, required=True, help="Output WAV path")
    ap.add_argument("--bit-depth", type=int, choices=(16, 24), default=16, help="PCM bit depth (default: 16)")
    ap.add_argument("--extra-tail", type=float, default=0.0, help="Extra seconds appended before outro (e.g. --include-editor)")
    ap.add_argument("--verify", action="store_true", help="Assert peak <= -1.0 dBFS, 0 NaN, and monotonic 10s escalation")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args(argv)

    info = render_score(
        manifest_path=args.manifest,
        out_path=args.out,
        bit_depth=args.bit_depth,
        extra_tail_s=args.extra_tail,
        quiet=args.quiet,
    )
    if args.verify:
        wav_peak_db, _ = verify_wav(args.out)
        if info.get("nan", 1) != 0:
            print(f"ERROR: NaN count = {info.get('nan')}", file=sys.stderr)
            return 1
        if wav_peak_db > -1.0:
            print(f"ERROR: WAV peak {wav_peak_db:.2f} dBFS > -1.0 dBFS", file=sys.stderr)
            return 1
        r10 = [v for _, v in info.get("rms10_db", [])]
        # Windows 0-10 .. 60-70 must monotonically escalate, then 70-76 drops into Dawn.
        if len(r10) >= 8:
            for i in range(6):
                if not (r10[i] < r10[i + 1]):
                    print(f"ERROR: non-monotonic RMS10 at bucket {i}: {r10[i]:.2f} >= {r10[i+1]:.2f}", file=sys.stderr)
                    return 1
            if not (r10[7] < r10[6] - 6.0):
                print(f"ERROR: Dawn bucket did not drop: {r10[7]:.2f} vs {r10[6]:.2f}", file=sys.stderr)
                return 1
        if not args.quiet:
            print(f"[trailer_score] VERIFY OK (wav_peak={wav_peak_db:.2f} dBFS <= -1.0, monotonic 0-70s, Dawn drop OK)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
