// AuraFX hit detector: the hits an edit is cut to.
// Tuned on a real edit (every flash / cut of the edit matched against its song): editors cut to new BASS NOTES
// (808 / sub notes starting) with an attack, not to every drum hit and not to the beat grid.
// - Bass rise: STFT 4096 / hop 256, log magnitude of the bins 40-160 Hz (per bin, so any key). Rise at frame f =
//   sum over bins of max(0, mean of the next 60 ms - mean of the 150 ms before, ending 20 ms earlier).
// - Attack rises (same, STFT 1024 / hop 128, 80 ms before / 40 ms after) in 200-800 Hz, 800-3000 Hz, 3-9 kHz.
// - Each rise is divided by its 95th percentile. A hit = a local max of the bass rise (+-60 ms) above `c0`, kept if
//   the bass rise is strong (>= `strong`) or an attack rise within +-60 ms backs it (>= `need`).
//   normal: c0 0.3, strong 0.5, need 0.9. fewer: 0.4 / 0.7 / 1.1. more: 0.25 / 0.45 / 0.8.
// - Only the loud part of the song (skips a quiet intro / outro / break); the drop is always kept.
// - At least 0.15 s apart (stronger first). +10 ms (the rise centre sits a touch before the hit).
// - Gaps of 1-2.5 s get one hit on the strongest sound inside (editors don't leave holes in a fast part).
// On the reference edit: 27 of 30 cuts found within 2 frames, 3 extra, mean timing error ~20 ms.
#pragma once
#include <vector>
#include <cmath>
#include <algorithm>

namespace aurhits {

static void fft(std::vector<float>& re, std::vector<float>& im)
{
    int n = (int)re.size();
    for (int i = 1, j = 0; i < n; i++)
    {
        int bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) { std::swap(re[i], re[j]); std::swap(im[i], im[j]); }
    }
    for (int len = 2; len <= n; len <<= 1)
    {
        double a = -2.0 * M_PI / len;
        float wr = (float)cos(a), wi = (float)sin(a);
        for (int i = 0; i < n; i += len)
        {
            float cr = 1.0f, ci = 0.0f;
            for (int k = 0; k < len / 2; k++)
            {
                float ur = re[i + k], ui = im[i + k];
                float vr = re[i + k + len / 2] * cr - im[i + k + len / 2] * ci;
                float vi = re[i + k + len / 2] * ci + im[i + k + len / 2] * cr;
                re[i + k] = ur + vr; im[i + k] = ui + vi;
                re[i + k + len / 2] = ur - vr; im[i + k + len / 2] = ui - vi;
                float t = cr * wr - ci * wi; ci = cr * wi + ci * wr; cr = t;
            }
        }
    }
}

// Rise curve of the log magnitude in [lo, hi) Hz (see the top). Frame f is centred at (f*H + N/2) / sr.
static std::vector<float> rise(const float* y, int n, int sr, int N, int H, float lo, float hi, float pre, float post)
{
    std::vector<float> nov;
    if (n < N * 2) return nov;
    int frames = (n - N) / H + 1;
    float fr = (float)sr / H;
    int k0 = std::max(1, (int)ceilf(lo * N / sr)), k1 = std::min(N / 2, (int)ceilf(hi * N / sr));
    int K = std::max(1, k1 - k0);
    std::vector<float> win(N), re(N), im(N);
    for (int i = 0; i < N; i++) win[i] = 0.5f - 0.5f * cosf(2.0f * (float)M_PI * i / (N - 1));
    std::vector<double> cs((size_t)(frames + 1) * K, 0.0);
    for (int f = 0; f < frames; f++)
    {
        const float* x = y + (size_t)f * H;
        for (int i = 0; i < N; i++) { re[i] = x[i] * win[i]; im[i] = 0.0f; }
        fft(re, im);
        const double* c0 = &cs[(size_t)f * K]; double* c1 = &cs[(size_t)(f + 1) * K];
        for (int k = 0; k < K; k++) c1[k] = c0[k] + log1pf(100.0f * sqrtf(re[k0 + k] * re[k0 + k] + im[k0 + k] * im[k0 + k]));
    }
    int P = std::max(1, (int)(pre * fr)), Q = std::max(1, (int)(post * fr)), G = (int)(0.02f * fr);
    nov.assign(frames, 0.0f);
    for (int f = P + G; f + Q <= frames; f++)
    {
        const double* a0 = &cs[(size_t)(f - G - P) * K]; const double* a1 = &cs[(size_t)(f - G) * K];
        const double* b0 = &cs[(size_t)f * K]; const double* b1 = &cs[(size_t)(f + Q) * K];
        double s = 0;
        for (int k = 0; k < K; k++) { double d = (b1[k] - b0[k]) / Q - (a1[k] - a0[k]) / P; if (d > 0) s += d; }
        nov[f] = (float)s;
    }
    // divide by the 95th percentile of the positive values
    std::vector<float> pos; for (float v : nov) if (v > 0) pos.push_back(v);
    if (pos.size() < 8) { nov.clear(); return nov; }
    std::sort(pos.begin(), pos.end());
    float ref = pos[(size_t)(pos.size() * 0.95)];
    if (ref <= 1e-9f) { nov.clear(); return nov; }
    for (float& v : nov) v /= ref;
    return nov;
}

// The rise curves of one song, computed once and shared by the three densities.
struct Rises
{
    static const int N = 4096, H = 256, NA = 1024, HA = 128;
    std::vector<float> bass, att[3];
    bool ok = false;
};
static Rises rises(const float* y, int n, int sr)
{
    Rises R;
    if (y == nullptr || sr <= 0 || n < 4096 * 2) return R;
    R.bass = rise(y, n, sr, Rises::N, Rises::H, 40, 160, 0.15f, 0.06f);
    R.att[0] = rise(y, n, sr, Rises::NA, Rises::HA, 200, 800, 0.08f, 0.04f);
    R.att[1] = rise(y, n, sr, Rises::NA, Rises::HA, 800, 3000, 0.08f, 0.04f);
    R.att[2] = rise(y, n, sr, Rises::NA, Rises::HA, 3000, 9000, 0.08f, 0.04f);
    R.ok = !R.bass.empty();
    return R;
}

// density: 0 fewer, 1 normal, 2 more.
// loudOnly: only the loud part of the song; the first hit of each loud part (the drop) is always kept.
static std::vector<float> pick(const Rises& R, const float* y, int n, int sr, int density = 1, bool loudOnly = true)
{
    (void)n;
    std::vector<float> out;
    if (!R.ok) return out;
    const int N = Rises::N, H = Rises::H, NA = Rises::NA, HA = Rises::HA;
    const std::vector<float>& bass = R.bass;
    const std::vector<float>* att = R.att;
    auto attackAt = [&](float t) {
        float m = 0;
        for (int j = 0; j < 3; j++)
        {
            const std::vector<float>& a = att[j];
            if (a.empty()) continue;
            int c0 = (int)floorf(((t - 0.06f) * sr - NA * 0.5f) / HA), c1 = (int)ceilf(((t + 0.06f) * sr - NA * 0.5f) / HA);
            for (int k = std::max(0, c0); k <= std::min((int)a.size() - 1, c1); k++) m = std::max(m, a[k]);
        }
        return m;
    };
    int frames = (int)bass.size();
    float fr = (float)sr / H;
    float c0 = density == 0 ? 0.4f : (density == 2 ? 0.25f : 0.3f);
    float strong = density == 0 ? 0.7f : (density == 2 ? 0.45f : 0.5f);
    float need = density == 0 ? 1.1f : (density == 2 ? 0.8f : 0.9f);
    auto timeOf = [&](int f) { return ((float)f * H + N * 0.5f) / sr; };
    int L = std::max(1, (int)(0.06f * fr));
    struct Pk { int f; float v; };
    std::vector<Pk> pk;
    std::vector<int> dropF;
    for (int f = 1; f < frames - 1; f++)
    {
        float v = bass[f];
        if (v <= c0) continue;
        bool mx = true;
        for (int k = std::max(0, f - L); k <= std::min(frames - 1, f + L) && mx; k++) if (bass[k] > v || (bass[k] == v && k < f)) mx = false;
        if (!mx) continue;
        if (v >= strong || attackAt(timeOf(f)) >= need) pk.push_back({ f, v });
    }
    if (loudOnly)
    {
        // loudness per bass frame (RMS over the frame's window), smoothed over 0.5 s
        std::vector<float> rms(frames);
        for (int f = 0; f < frames; f++) { const float* x = y + (size_t)f * H; double e = 0; for (int i = 0; i < N; i += 4) e += (double)x[i] * x[i]; rms[f] = (float)sqrt(e / (N / 4)); }
        std::vector<double> ce(frames + 1, 0.0); for (int f = 0; f < frames; f++) ce[f + 1] = ce[f] + rms[f];
        int S = std::max(1, (int)(fr * 0.25f));
        std::vector<float> sm(frames);
        for (int f = 0; f < frames; f++) { int a = std::max(0, f - S), b = std::min(frames, f + S + 1); sm[f] = (float)((ce[b] - ce[a]) / (b - a)); }
        std::vector<float> so(sm); std::sort(so.begin(), so.end());
        float loud = so[(size_t)(so.size() * 0.9)];
        std::vector<char> in(frames);
        int nin = 0;
        for (int f = 0; f < frames; f++) { in[f] = sm[f] >= 0.5f * loud; nin += in[f]; }
        if (nin < frames * 0.97)
        {
            std::vector<Pk> g;
            for (const Pk& p : pk) if (in[p.f]) g.push_back(p);
            // drop: the strongest bass rise within 0.4 s of where each loud part starts
            int D = (int)(fr * 0.4f);
            for (int f = 1; f < frames; f++)
                if (in[f] && !in[f - 1])
                {
                    int best = -1;
                    for (int k = std::max(1, f - D); k <= std::min(frames - 1, f + D); k++) if (best < 0 || bass[k] > bass[best]) best = k;
                    if (best >= 0 && bass[best] > 0.15f) { g.push_back({ best, bass[best] * 10.0f }); dropF.push_back(best); }
                }
            pk.swap(g);
        }
    }
    std::sort(pk.begin(), pk.end(), [](const Pk& a, const Pk& b) { return a.v > b.v; });
    for (const Pk& p : pk)
    {
        float t = timeOf(p.f) + 0.01f;
        // a drop's bass swells in over a while: put it on its first attack (the strongest within 150 ms before)
        if (std::find(dropF.begin(), dropF.end(), p.f) != dropF.end())
        {
            // strongest attack in the window, then the earliest attack reaching 75% of it (a crash before the bass)
            float bestV = 0;
            int k0 = std::max(0, (int)floorf(((t - 0.15f) * sr - NA * 0.5f) / HA)), k1 = (int)ceilf(((t + 0.02f) * sr - NA * 0.5f) / HA);
            for (int j = 0; j < 3; j++) for (int k = k0; k <= std::min((int)att[j].size() - 1, k1); k++) bestV = std::max(bestV, att[j][k]);
            if (bestV >= 0.8f)
            {
                float firstT = t;
                for (int j = 0; j < 3; j++)
                    for (int k = k0; k <= std::min((int)att[j].size() - 1, k1); k++)
                        if (att[j][k] >= 0.75f * bestV) { firstT = std::min(firstT, ((float)k * HA + NA * 0.5f) / sr); break; }
                t = firstT;
            }
        }
        bool ok = true;
        for (float o : out) if (fabsf(o - t) < 0.15f) { ok = false; break; }
        if (ok) out.push_back(t);
    }
    std::sort(out.begin(), out.end());
    // fill gaps: in a hit-dense part an editor doesn't leave 1-2.5 s without a cut. Put one on the strongest sound
    // (bass rise + strongest attack rise) at least 0.2 s from both neighbours. Longer gaps are breaks: left alone.
    if (density >= 1 && out.size() >= 2 && !att[0].empty())
    {
        std::vector<float> add;
        for (size_t i = 0; i + 1 < out.size(); i++)
        {
            float a = out[i], b = out[i + 1];
            if (b - a <= 1.0f || b - a > 2.5f) continue;
            float bestT = -1, bestV = 0;
            for (int k = 0; k < (int)att[0].size(); k++)
            {
                float t = ((float)k * HA + NA * 0.5f) / sr;
                if (t < a + 0.2f || t > b - 0.2f) continue;
                float m = 0; for (int j = 0; j < 3; j++) if (k < (int)att[j].size()) m = std::max(m, att[j][k]);
                int bf = (int)lroundf((t * sr - N * 0.5f) / H);
                float v = m + (bf >= 0 && bf < frames ? bass[bf] : 0.0f);
                if (v > bestV) { bestV = v; bestT = t; }
            }
            if (bestT > 0 && bestV >= 1.0f) add.push_back(bestT);
        }
        out.insert(out.end(), add.begin(), add.end());
        std::sort(out.begin(), out.end());
    }
    return out;
}

// One-shot: rises + pick (beats/nb unused, kept for older callers).
static std::vector<float> detect(const float* y, int n, int sr, const float* beats, int nb, int density = 1, bool loudOnly = true)
{
    (void)beats; (void)nb;
    Rises R = rises(y, n, sr);
    return pick(R, y, n, sr, density, loudOnly);
}

} // namespace aurhits
