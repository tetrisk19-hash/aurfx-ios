// AuraFX AI beat tracker: an on-device port of the "Beat This!" small model
// (Foscarin, Schlüter, Widmer, ISMIR 2024; code and weights MIT licensed, github.com/CPJKU/beat_this).
// Input: mono audio at 22050 Hz. Output: beat and downbeat times in seconds.
// Weights: Data/Raw/AuraFX/beatnet.bin (fp16, written by the export script, see UNITY_PORT_NOTES.md).
#pragma once
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>
#include <map>
#include <algorithm>
#ifdef __APPLE__
#include <Accelerate/Accelerate.h>
#endif

namespace aurbeat {

// C[M x N] = A[M x K] * B^T (B is N x K, row major, like a torch Linear weight) (+ C if accumulate)
static inline void gemmBT(const float* A, const float* B, float* C, int M, int N, int K, bool acc = false)
{
#ifdef __APPLE__
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, M, N, K, 1.0f, A, K, B, K, acc ? 1.0f : 0.0f, C, N);
#else
    for (int i = 0; i < M; i++)
        for (int j = 0; j < N; j++)
        {
            const float* a = A + (size_t)i * K; const float* b = B + (size_t)j * K; float s = 0;
            for (int k = 0; k < K; k++) s += a[k] * b[k];
            C[(size_t)i * N + j] = acc ? C[(size_t)i * N + j] + s : s;
        }
#endif
}
// C[M x N] = A[M x K] * B[K x N]
static inline void gemmNN(const float* A, const float* B, float* C, int M, int N, int K)
{
#ifdef __APPLE__
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, M, N, K, 1.0f, A, K, B, N, 0.0f, C, N);
#else
    for (int i = 0; i < M; i++)
    {
        float* c = C + (size_t)i * N; for (int j = 0; j < N; j++) c[j] = 0;
        for (int k = 0; k < K; k++) { float a = A[(size_t)i * K + k]; const float* b = B + (size_t)k * N; for (int j = 0; j < N; j++) c[j] += a * b[j]; }
    }
#endif
}
static inline float gelu(float x) { return 0.5f * x * (1.0f + erff(x * 0.70710678f)); }
static inline float halfToFloat(uint16_t h)
{
    uint32_t s = (h & 0x8000u) << 16, e = (h >> 10) & 0x1f, m = h & 0x3ff, f;
    if (e == 0) { if (m == 0) f = s; else { e = 127 - 15 + 1; while (!(m & 0x400)) { m <<= 1; e--; } m &= 0x3ff; f = s | (e << 23) | (m << 13); } }
    else if (e == 31) f = s | 0x7f800000u | (m << 13);
    else f = s | ((e + 127 - 15) << 23) | (m << 13);
    float r; memcpy(&r, &f, 4); return r;
}

struct Net
{
    std::map<std::string, std::vector<float>> w;
    bool ok = false;
    float melFb[128][513];   // mel filterbank (transposed: mel x bin)
    float window[1024];
    const std::vector<float>& W(const std::string& k) const
    {
        static std::vector<float> none; auto it = w.find(k); return it == w.end() ? none : it->second;
    }
    bool has(const std::string& k) const { return w.find(k) != w.end(); }

    bool load(const char* path)
    {
        FILE* f = fopen(path, "rb"); if (!f) return false;
        char mag[4]; int32_t n = 0;
        if (fread(mag, 1, 4, f) != 4 || memcmp(mag, "ABN1", 4) || fread(&n, 4, 1, f) != 1) { fclose(f); return false; }
        for (int i = 0; i < n; i++)
        {
            int32_t ln = 0, nd = 0; if (fread(&ln, 4, 1, f) != 1 || ln <= 0 || ln > 256) { fclose(f); return false; }
            std::string name(ln, 0); if (fread(&name[0], 1, ln, f) != (size_t)ln) { fclose(f); return false; }
            if (fread(&nd, 4, 1, f) != 1 || nd < 0 || nd > 4) { fclose(f); return false; }
            size_t cnt = 1; for (int d = 0; d < nd; d++) { int32_t s = 0; if (fread(&s, 4, 1, f) != 1) { fclose(f); return false; } cnt *= (size_t)s; }
            std::vector<uint16_t> hv(cnt); if (fread(hv.data(), 2, cnt, f) != cnt) { fclose(f); return false; }
            std::vector<float>& v = w[name]; v.resize(cnt); for (size_t k = 0; k < cnt; k++) v[k] = halfToFloat(hv[k]);
        }
        fclose(f);
        makeMel();
        ok = has("frontend.linear.weight") && has("task_heads.beat_downbeat_lin.weight");
        return ok;
    }

    // torchaudio MelSpectrogram(22050, n_fft 1024, hop 441, f 30..11000, 128 mels, slaney scale, no norm)
    void makeMel()
    {
        auto h2m = [](double f) { const double ls = log(6.4) / 27.0; return f >= 1000 ? 15.0 + log(f / 1000.0) / ls : f / (200.0 / 3.0); };
        auto m2h = [](double m) { const double ls = log(6.4) / 27.0; return m >= 15 ? 1000.0 * exp(ls * (m - 15)) : m * 200.0 / 3.0; };
        double fp[130]; double a = h2m(30), b = h2m(11000);
        for (int i = 0; i < 130; i++) fp[i] = m2h(a + (b - a) * i / 129.0);
        for (int m = 0; m < 128; m++)
            for (int k = 0; k < 513; k++)
            {
                double fk = 11025.0 * k / 512.0;
                double down = (fk - fp[m]) / (fp[m + 1] - fp[m]), up = (fp[m + 2] - fk) / (fp[m + 2] - fp[m + 1]);
                melFb[m][k] = (float)std::max(0.0, std::min(down, up));
            }
        double es = 0;
        for (int i = 0; i < 1024; i++) { window[i] = (float)(0.5 - 0.5 * cos(2 * M_PI * i / 1024.0)); es += window[i] * window[i]; }
        float nrm = (float)(1.0 / sqrt(es)); for (int i = 0; i < 1024; i++) window[i] *= nrm;   // normalized="frame_length"
    }

    static void fft1024(float* re, float* im)
    {
        const int n = 1024;
        for (int i = 1, j = 0; i < n; i++) { int bit = n >> 1; for (; j & bit; bit >>= 1) j ^= bit; j ^= bit; if (i < j) { std::swap(re[i], re[j]); std::swap(im[i], im[j]); } }
        for (int len = 2; len <= n; len <<= 1)
        {
            double ang = -2 * M_PI / len; float wr = (float)cos(ang), wi = (float)sin(ang);
            for (int i = 0; i < n; i += len)
            {
                float cr = 1, ci = 0;
                for (int k = 0; k < len / 2; k++)
                {
                    float ur = re[i + k], ui = im[i + k];
                    float vr = re[i + k + len / 2] * cr - im[i + k + len / 2] * ci, vi = re[i + k + len / 2] * ci + im[i + k + len / 2] * cr;
                    re[i + k] = ur + vr; im[i + k] = ui + vi; re[i + k + len / 2] = ur - vr; im[i + k + len / 2] = ui - vi;
                    float t = cr * wr - ci * wi; ci = cr * wi + ci * wr; cr = t;
                }
            }
        }
    }

    // log mel spectrogram, T x 128 (50 frames a second)
    std::vector<float> spect(const float* y, int n, int& T) const
    {
        T = n / 441 + 1; std::vector<float> out((size_t)T * 128);
        float re[1024], im[1024], mag[513];
        for (int t = 0; t < T; t++)
        {
            int c = t * 441;
            for (int i = 0; i < 1024; i++)
            {
                int j = c - 512 + i;   // reflect padding
                if (n <= 1) j = 0; else { while (j < 0 || j >= n) { if (j < 0) j = -j; if (j >= n) j = 2 * (n - 1) - j; } }
                re[i] = (n > 0 ? y[j] : 0.0f) * window[i]; im[i] = 0;
            }
            fft1024(re, im);
            for (int k = 0; k < 513; k++) mag[k] = sqrtf(re[k] * re[k] + im[k] * im[k]);
            for (int m = 0; m < 128; m++)
            {
                float s = 0; for (int k = 0; k < 513; k++) s += melFb[m][k] * mag[k];
                out[(size_t)t * 128 + m] = log1pf(1000.0f * s);
            }
        }
        return out;
    }

    // ---------------------------------------------------------------- layers (rows are vectors)
    void linear(const float* x, int rows, int in, const std::string& p, int out, float* y) const
    {
        gemmBT(x, W(p + ".weight").data(), y, rows, out, in);
        if (has(p + ".bias")) { const float* b = W(p + ".bias").data(); for (int r = 0; r < rows; r++) for (int o = 0; o < out; o++) y[(size_t)r * out + o] += b[o]; }
    }
    static void rmsnorm(const float* x, int rows, int d, const float* g, float* y)
    {
        float sc = sqrtf((float)d);
        for (int r = 0; r < rows; r++)
        {
            const float* a = x + (size_t)r * d; float s = 0; for (int i = 0; i < d; i++) s += a[i] * a[i];
            float k = sc / std::max(sqrtf(s), 1e-12f); float* o = y + (size_t)r * d;
            for (int i = 0; i < d; i++) o[i] = a[i] * k * g[i];
        }
    }
    // x (n x d) += Attention(x); heads of 32 with rotary positions along the sequence
    void attention(float* x, int n, int d, const std::string& p, std::vector<float>& buf) const
    {
        const int H = d / 32, inner = H * 32;
        buf.resize((size_t)n * d + (size_t)n * inner * 4 + (size_t)n * n + (size_t)n * H);
        float* xn = buf.data(); float* qkv = xn + (size_t)n * d; float* att = qkv + (size_t)n * inner * 3; float* sc = att + (size_t)n * inner; float* gate = sc + (size_t)n * n;
        rmsnorm(x, n, d, W(p + ".norm.gamma").data(), xn);
        linear(xn, n, d, p + ".to_qkv", inner * 3, qkv);
        linear(xn, n, d, p + ".to_gates", H, gate);
        // rotary embedding on q and k (pairs (2i, 2i+1), theta 10000, dim 32)
        for (int t = 0; t < n; t++)
            for (int part = 0; part < 2; part++)
                for (int h = 0; h < H; h++)
                {
                    float* v = qkv + (size_t)t * inner * 3 + part * inner + h * 32;
                    for (int i = 0; i < 16; i++)
                    {
                        float ang = t * powf(10000.0f, -(2.0f * i) / 32.0f), c = cosf(ang), s = sinf(ang);
                        float a = v[2 * i], b = v[2 * i + 1];
                        v[2 * i] = a * c - b * s; v[2 * i + 1] = b * c + a * s;
                    }
                }
        std::vector<float> q((size_t)n * 32), k((size_t)n * 32), vv((size_t)n * 32), o((size_t)n * 32);
        for (int h = 0; h < H; h++)
        {
            for (int t = 0; t < n; t++)
            {
                const float* r = qkv + (size_t)t * inner * 3;
                memcpy(&q[(size_t)t * 32], r + h * 32, 128); memcpy(&k[(size_t)t * 32], r + inner + h * 32, 128); memcpy(&vv[(size_t)t * 32], r + 2 * inner + h * 32, 128);
            }
            gemmBT(q.data(), k.data(), sc, n, n, 32);
            const float s32 = 1.0f / sqrtf(32.0f);
            for (int t = 0; t < n; t++)
            {
                float* row = sc + (size_t)t * n; float mx = -1e30f;
                for (int j = 0; j < n; j++) { row[j] *= s32; mx = std::max(mx, row[j]); }
                float sum = 0; for (int j = 0; j < n; j++) { row[j] = expf(row[j] - mx); sum += row[j]; }
                float inv = 1.0f / sum; for (int j = 0; j < n; j++) row[j] *= inv;
            }
            gemmNN(sc, vv.data(), o.data(), n, 32, n);
            for (int t = 0; t < n; t++)
            {
                float g = 1.0f / (1.0f + expf(-gate[(size_t)t * H + h]));
                for (int i = 0; i < 32; i++) att[(size_t)t * inner + h * 32 + i] = o[(size_t)t * 32 + i] * g;
            }
        }
        std::vector<float> y((size_t)n * d);
        linear(att, n, inner, p + ".to_out.0", d, y.data());
        for (size_t i = 0; i < (size_t)n * d; i++) x[i] += y[i];
    }
    // x (n x d) += FeedForward(x)
    void feedforward(float* x, int n, int d, const std::string& p) const
    {
        std::vector<float> xn((size_t)n * d), h((size_t)n * d * 4), y((size_t)n * d);
        rmsnorm(x, n, d, W(p + ".net.0.gamma").data(), xn.data());
        linear(xn.data(), n, d, p + ".net.1", d * 4, h.data());
        for (auto& v : h) v = gelu(v);
        linear(h.data(), n, d * 4, p + ".net.4", d, y.data());
        for (size_t i = 0; i < (size_t)n * d; i++) x[i] += y[i];
    }
    static void batchnorm(float* x, size_t rows, int C, const float* g, const float* b, const float* m, const float* v, bool act)
    {
        std::vector<float> sc(C), sh(C);
        for (int c = 0; c < C; c++) { sc[c] = g[c] / sqrtf(v[c] + 1e-5f); sh[c] = b[c] - m[c] * sc[c]; }
        for (size_t r = 0; r < rows; r++) { float* a = x + r * C; for (int c = 0; c < C; c++) { a[c] = a[c] * sc[c] + sh[c]; if (act) a[c] = gelu(a[c]); } }
    }
    void bn(float* x, size_t rows, int C, const std::string& p, bool act) const
    {
        batchnorm(x, rows, C, W(p + ".weight").data(), W(p + ".bias").data(), W(p + ".running_mean").data(), W(p + ".running_var").data(), act);
    }

    // one chunk: spect (T x 128) -> beat and downbeat logits (T each)
    void forward(const float* sp, int T, float* beat, float* down) const
    {
        // stem: BN over the 128 mel bins, conv (4x3, stride 4 over freq) -> 32 ch x 32 freq, BN, GELU
        std::vector<float> s((size_t)T * 128);
        {
            const float *g = W("frontend.stem.bn1d.weight").data(), *b = W("frontend.stem.bn1d.bias").data(), *m = W("frontend.stem.bn1d.running_mean").data(), *v = W("frontend.stem.bn1d.running_var").data();
            for (int t = 0; t < T; t++) for (int f = 0; f < 128; f++) s[(size_t)t * 128 + f] = (sp[(size_t)t * 128 + f] - m[f]) / sqrtf(v[f] + 1e-5f) * g[f] + b[f];
        }
        int C = 32, F = 32;
        std::vector<float> x((size_t)F * T * C);   // layout [f][t][c]
        {
            const float* wc = W("frontend.stem.conv2d.weight").data();   // 32 x 1 x 4 x 3
            for (int f = 0; f < F; f++)
                for (int t = 0; t < T; t++)
                    for (int o = 0; o < C; o++)
                    {
                        float acc = 0;
                        for (int kf = 0; kf < 4; kf++) for (int kt = 0; kt < 3; kt++)
                        {
                            int tt = t + kt - 1; if (tt < 0 || tt >= T) continue;
                            acc += wc[(o * 4 + kf) * 3 + kt] * s[(size_t)tt * 128 + f * 4 + kf];
                        }
                        x[((size_t)f * T + t) * C + o] = acc;
                    }
            bn(x.data(), (size_t)F * T, C, "frontend.stem.bn2d", true);
        }
        std::vector<float> buf, seq;
        for (int bI = 0; bI < 3; bI++)
        {
            std::string p = "frontend.blocks." + std::to_string(bI);
            // across frequencies, for each frame
            seq.resize((size_t)F * C);
            for (int t = 0; t < T; t++)
            {
                for (int f = 0; f < F; f++) memcpy(&seq[(size_t)f * C], &x[((size_t)f * T + t) * C], C * 4);
                attention(seq.data(), F, C, p + ".partial.attnF", buf);
                feedforward(seq.data(), F, C, p + ".partial.ffF");
                for (int f = 0; f < F; f++) memcpy(&x[((size_t)f * T + t) * C], &seq[(size_t)f * C], C * 4);
            }
            // across time, for each frequency
            for (int f = 0; f < F; f++)
            {
                attention(&x[(size_t)f * T * C], T, C, p + ".partial.attnT", buf);
                feedforward(&x[(size_t)f * T * C], T, C, p + ".partial.ffT");
            }
            // conv 2x3, stride 2 over freq, C -> 2C, BN, GELU
            int C2 = C * 2, F2 = F / 2;
            std::vector<float> y((size_t)F2 * T * C2), col((size_t)T * C * 6);
            const std::vector<float>& wc = W(p + ".conv2d.weight");   // C2 x C x 2 x 3
            for (int f = 0; f < F2; f++)
            {
                for (int t = 0; t < T; t++)
                {
                    float* r = &col[(size_t)t * C * 6];
                    for (int c = 0; c < C; c++) for (int kf = 0; kf < 2; kf++) for (int kt = 0; kt < 3; kt++)
                    {
                        int tt = t + kt - 1;
                        r[(c * 2 + kf) * 3 + kt] = (tt < 0 || tt >= T) ? 0.0f : x[((size_t)(2 * f + kf) * T + tt) * C + c];
                    }
                }
                gemmBT(col.data(), wc.data(), &y[(size_t)f * T * C2], T, C2, C * 6);
            }
            bn(y.data(), (size_t)F2 * T, C2, p + ".norm", true);
            x.swap(y); C = C2; F = F2;
        }
        // (c f) per frame -> 1024 -> linear 128
        const int D = 128;
        std::vector<float> z((size_t)T * C * F), h((size_t)T * D);
        for (int t = 0; t < T; t++) for (int c = 0; c < C; c++) for (int f = 0; f < F; f++) z[(size_t)t * C * F + c * F + f] = x[((size_t)f * T + t) * C + c];
        linear(z.data(), T, C * F, "frontend.linear", D, h.data());
        for (int L = 0; L < 6; L++)
        {
            std::string p = "transformer_blocks.layers." + std::to_string(L);
            attention(h.data(), T, D, p + ".0", buf);
            feedforward(h.data(), T, D, p + ".1");
        }
        std::vector<float> hn((size_t)T * D), o((size_t)T * 2);
        rmsnorm(h.data(), T, D, W("transformer_blocks.norm.gamma").data(), hn.data());
        linear(hn.data(), T, D, "task_heads.beat_downbeat_lin", 2, o.data());
        for (int t = 0; t < T; t++) { beat[t] = o[t * 2] + o[t * 2 + 1]; down[t] = o[t * 2 + 1]; }
    }

    // whole song: chunks of 1500 frames overlapping by 6 (like the reference "keep_first")
    void logits(const std::vector<float>& sp, int T, std::vector<float>& beat, std::vector<float>& down, volatile float* progress = nullptr) const
    {
        const int chunk = 1500, border = 6;
        beat.assign(T, -1000.0f); down.assign(T, -1000.0f);
        std::vector<int> starts;
        for (int s = -border; s < T - border; s += chunk - 2 * border) starts.push_back(s);
        if (T > chunk - 2 * border && !starts.empty()) starts.back() = T - (chunk - border);
        std::vector<float> in, b, d;
        for (int ci = (int)starts.size() - 1, done = 0; ci >= 0; ci--, done++)   // reversed so earlier chunks win
        {
            int st = starts[ci], a = std::max(st, 0), e = std::min(st + chunk, T);
            int padL = std::max(0, -st), padR = std::max(0, std::min(border, st + chunk - T));
            int n = padL + (e - a) + padR;
            in.assign((size_t)n * 128, 0.0f);
            memcpy(&in[(size_t)padL * 128], &sp[(size_t)a * 128], (size_t)(e - a) * 128 * 4);
            b.resize(n); d.resize(n);
            forward(in.data(), n, b.data(), d.data());
            for (int i = border; i < n - border; i++)
            {
                int t = st + i; if (t < 0 || t >= T) continue;
                beat[t] = b[i]; down[t] = d[i];
            }
            if (progress) *progress = (float)(done + 1) / starts.size();
        }
    }

    // peaks over 0.5 probability within +/- 70 ms, adjacent ones merged; downbeats moved to the nearest beat
    static std::vector<float> peaks(const std::vector<float>& lg)
    {
        int T = (int)lg.size(); std::vector<int> pk;
        for (int t = 0; t < T; t++)
        {
            if (lg[t] <= 0) continue;
            bool mx = true; for (int j = std::max(0, t - 3); j <= std::min(T - 1, t + 3); j++) if (lg[j] > lg[t]) { mx = false; break; }
            if (mx) pk.push_back(t);
        }
        std::vector<float> out; size_t i = 0;
        while (i < pk.size())
        {
            double p = pk[i]; int c = 1; size_t j = i + 1;
            while (j < pk.size() && pk[j] - pk[j - 1] <= 1) { c++; p += (pk[j] - p) / c; j++; }
            // sub-frame position from a parabola through the peak and its neighbours (frames are 20 ms)
            int r = (int)lround(p);
            if (r > 0 && r < T - 1 && fabs(p - r) < 0.01)
            {
                float a = lg[r - 1], b = lg[r], c = lg[r + 1], den = a - 2 * b + c;
                if (den < -1e-6f) { float off = 0.5f * (a - c) / den; if (off > -0.5f && off < 0.5f) p = r + off; }
            }
            out.push_back((float)(p / 50.0)); i = j;
        }
        return out;
    }
    // Steady beat grid through the model's beat probabilities (dynamic programming, Ellis 2007):
    // a few smeared beats (clipped, bass-boosted drops) can't break the grid, and tempo can still drift.
    static std::vector<float> grid(const std::vector<float>& lg, float& bpmOut)
    {
        const int T = (int)lg.size(); const double fps = 50.0;
        std::vector<double> o(T); double mean = 0;
        for (int t = 0; t < T; t++) { o[t] = 1.0 / (1.0 + exp(-lg[t])); mean += o[t]; }
        mean /= std::max(1, T);
        // tempo: autocorrelation over 50..250 BPM, weighted towards ~125 BPM
        int bestL = 0; double bestV = -1e30; std::vector<double> ac(64, 0.0);
        for (int L = 11; L <= 62 && L < T; L++)
        {
            double a = 0; for (int t = L; t < T; t++) a += (o[t] - mean) * (o[t - L] - mean);
            ac[L] = a;
        }
        for (int L = 12; L <= 60 && L < T - 1; L++)
        {
            double bpm = 60.0 * fps / L, lw = log2(bpm / 125.0) / 0.9, v = ac[L] * exp(-0.5 * lw * lw);
            if (v > bestV) { bestV = v; bestL = L; }
        }
        if (bestL == 0) { bpmOut = 0; return std::vector<float>(); }
        double P = bestL;
        { double a = ac[bestL - 1], b = ac[bestL], c = ac[bestL + 1], den = a - 2 * b + c; if (den < 0) { double off = 0.5 * (a - c) / den; if (fabs(off) < 1) P += off; } }
        bpmOut = (float)(60.0 * fps / P);
        const double tight = 100.0;
        std::vector<double> score(o); std::vector<int> back(T, -1);
        for (int t = 0; t < T; t++)
        {
            int lo = (int)std::max(0.0, t - 2 * P), hi = (int)(t - P / 2);
            double best = 0; int bi = -1;
            for (int tau = lo; tau < hi; tau++)
            {
                double r = log((t - tau) / P), c = score[tau] - tight * r * r;
                if (c > best) { best = c; bi = tau; }
            }
            if (bi >= 0) { score[t] = o[t] + best; back[t] = bi; }
        }
        int t = T - 1; double bs = -1;
        for (int k = T - 1; k >= std::max(0, T - 1 - (int)P); k--) if (score[k] > bs) { bs = score[k]; t = k; }
        std::vector<int> fr; for (; t >= 0; t = back[t]) { fr.push_back(t); if (back[t] < 0) break; }
        std::reverse(fr.begin(), fr.end());
        // only where there is music: some beat activity within 1.5 beats
        std::vector<int> pre(T + 1, 0); for (int k = 0; k < T; k++) pre[k + 1] = pre[k] + (o[k] > 0.2 ? 1 : 0);
        int wnd = (int)(P * 1.5);
        std::vector<float> out;
        for (int f : fr)
        {
            int a = std::max(0, f - wnd), e = std::min(T, f + wnd + 1);
            if (pre[e] - pre[a] == 0) continue;
            double p = f;   // sub-frame position
            if (f > 0 && f < T - 1) { double a1 = lg[f - 1], b1 = lg[f], c1 = lg[f + 1], den = a1 - 2 * b1 + c1; if (den < -1e-6 && b1 >= a1 && b1 >= c1) { double off = 0.5 * (a1 - c1) / den; if (fabs(off) < 0.5) p += off; } }
            out.push_back((float)(p / fps));
        }
        return out;
    }
    bool run(const float* y0, int n, std::vector<float>& beats, std::vector<float>& downs, volatile float* progress = nullptr) const
    {
        if (!ok || n < 22050) return false;
        // level: bass-boosted edits decode far past full scale, which the model never heard in training.
        // Scale so the loud parts (90th percentile of 0.1 s RMS) sit at about -23 dBFS.
        std::vector<float> y(y0, y0 + n);
        {
            std::vector<float> r; for (int i = 0; i + 2205 <= n; i += 2205) { double s = 0; for (int k = 0; k < 2205; k++) s += (double)y[i + k] * y[i + k]; r.push_back((float)sqrt(s / 2205)); }
            if (!r.empty())
            {
                std::sort(r.begin(), r.end()); float loud = r[(size_t)(r.size() * 0.9)];
                if (loud > 1e-4f) { float g = 0.07f / loud; for (auto& v : y) v *= g; }
            }
        }
        int T = 0; std::vector<float> sp = spect(y.data(), n, T);
        std::vector<float> b, d; logits(sp, T, b, d, progress);
        float bpm = 0; beats = grid(b, bpm);
        if (beats.size() < 4) beats = peaks(b);
        std::vector<float> dd = peaks(d);
        downs.clear();
        for (float t : dd)
        {
            if (beats.empty()) break;
            float best = beats[0]; for (float bt : beats) if (fabsf(bt - t) < fabsf(best - t)) best = bt;
            if (fabsf(best - t) < 0.15f && (downs.empty() || downs.back() != best)) downs.push_back(best);
        }
        std::sort(downs.begin(), downs.end()); downs.erase(std::unique(downs.begin(), downs.end()), downs.end());
        return beats.size() >= 2;
    }
};

}  // namespace aurbeat
