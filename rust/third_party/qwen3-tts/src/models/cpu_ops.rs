//! Fast CPU-specialized operations for Qwen3-TTS (AVX2/FMA friendly).
//!
//! Keeps GPU/Metal/CUDA paths completely untouched while eliminating tensor
//! allocation overhead, redundant KV copies, and unfused elementwise passes on CPU.

use anyhow::Result;
use candle_core::quantized::{GgmlDType, QMatMul, QTensor};
use candle_core::{DType, Device, Module, Storage, Tensor, D};
use candle_nn::{Linear, VarBuilder};

/// Linear layer that uses quantized `QMatMul` on CPU (when aligned) and standard
/// `candle_nn::Linear` on GPU/Metal or when quantization is disabled.
pub enum FastLinear {
    Dense(Linear),
    Quantized {
        qmatmul: QMatMul,
        bias: Option<Tensor>,
    },
}

impl FastLinear {
    /// Load a single linear layer, quantizing weights on CPU when `qdtype` is `Some`.
    pub fn load(
        in_dim: usize,
        out_dim: usize,
        has_bias: bool,
        vb: VarBuilder,
        qdtype: Option<GgmlDType>,
    ) -> Result<Self> {
        if let Some(dt) = qdtype {
            if vb.device().is_cpu() && in_dim % dt.block_size() == 0 {
                let w = vb.get((out_dim, in_dim), "weight")?.to_dtype(DType::F32)?;
                let qt = QTensor::quantize(&w, dt)?;
                let qmatmul = QMatMul::from_qtensor(qt)?;
                let bias = if has_bias {
                    Some(vb.get(out_dim, "bias")?.to_dtype(DType::F32)?)
                } else {
                    None
                };
                return Ok(Self::Quantized { qmatmul, bias });
            }
        }
        let linear = if has_bias {
            candle_nn::linear(in_dim, out_dim, vb)?
        } else {
            candle_nn::linear_no_bias(in_dim, out_dim, vb)?
        };
        Ok(Self::Dense(linear))
    }

    /// Load and vertically fuse multiple no-bias linear projections sharing the same input
    /// (e.g. `q_proj + k_proj + v_proj` or `gate_proj + up_proj`) into a single matmul.
    pub fn load_fused(
        in_dim: usize,
        parts: &[(VarBuilder, usize)],
        qdtype: Option<GgmlDType>,
    ) -> Result<Self> {
        let mut weights = Vec::with_capacity(parts.len());
        let target_dtype = if qdtype.is_some() && parts[0].0.device().is_cpu() {
            DType::F32
        } else {
            parts[0].0.dtype()
        };
        for (sub_vb, out_dim) in parts {
            let w = sub_vb
                .get((*out_dim, in_dim), "weight")?
                .to_dtype(target_dtype)?;
            weights.push(w);
        }
        let refs: Vec<&Tensor> = weights.iter().collect();
        let fused_w = Tensor::cat(&refs, 0)?;

        if let Some(dt) = qdtype {
            if fused_w.device().is_cpu() && in_dim % dt.block_size() == 0 {
                let qt = QTensor::quantize(&fused_w, dt)?;
                let qmatmul = QMatMul::from_qtensor(qt)?;
                return Ok(Self::Quantized {
                    qmatmul,
                    bias: None,
                });
            }
        }
        Ok(Self::Dense(Linear::new(fused_w, None)))
    }

    pub fn forward(&self, x: &Tensor) -> Result<Tensor> {
        match self {
            Self::Dense(l) => Ok(l.forward(x)?),
            Self::Quantized { qmatmul, bias } => {
                let out = qmatmul.forward(x)?;
                match bias {
                    Some(b) => Ok(out.broadcast_add(b)?),
                    None => Ok(out),
                }
            }
        }
    }
}

/// Extract contiguous `f32` slice if `t` is on CPU, `F32`, and contiguous.
#[inline]
pub fn as_cpu_f32_slice(t: &Tensor) -> Option<Vec<f32>> {
    // Only use zero-copy access via `with_cpu_f32_slice`; this helper is not needed when borrowing.
    t.flatten_all().ok()?.to_vec1::<f32>().ok()
}

/// Borrow a contiguous CPU `F32` tensor's underlying slice without copying.
#[inline]
pub fn with_cpu_f32<R>(t: &Tensor, f: impl FnOnce(&[f32]) -> Result<R>) -> Option<Result<R>> {
    if !t.device().is_cpu() || t.dtype() != DType::F32 || !t.is_contiguous() {
        return None;
    }
    let (storage, layout) = t.storage_and_layout();
    match &*storage {
        Storage::Cpu(cpu) => {
            let Ok(slice) = cpu.as_slice::<f32>() else {
                return None;
            };
            let start = layout.start_offset();
            let len = layout.shape().elem_count();
            Some(f(&slice[start..start + len]))
        }
        _ => None,
    }
}

/// Single-pass fused RMSNorm on CPU: `y = x * rsqrt(mean(x^2) + eps) * weight`.
pub fn fast_rms_norm(x: &Tensor, weight: &Tensor, eps: f64) -> Result<Tensor> {
    if x.device().is_cpu() && x.dtype() == DType::F32 && x.is_contiguous() && weight.is_contiguous()
    {
        let dims = x.dims();
        let d = *dims.last().unwrap_or(&0);
        if d > 0 && weight.elem_count() == d {
            let mut out_opt: Option<Result<Tensor>> = None;
            with_cpu_f32(x, |xs| {
                out_opt = with_cpu_f32(weight, |ws| {
                    let n_rows = xs.len() / d;
                    let mut out = vec![0.0f32; xs.len()];
                    let eps_f = eps as f32;
                    let inv_d = 1.0f32 / (d as f32);
                    for r in 0..n_rows {
                        let xr = &xs[r * d..(r + 1) * d];
                        let yr = &mut out[r * d..(r + 1) * d];
                        let mut sum_sq = 0.0f32;
                        for &v in xr {
                            sum_sq += v * v;
                        }
                        let inv_rms = 1.0f32 / (sum_sq * inv_d + eps_f).sqrt();
                        for i in 0..d {
                            yr[i] = xr[i] * inv_rms * ws[i];
                        }
                    }
                    Ok(Tensor::from_vec(out, x.shape().clone(), x.device())?)
                });
                Ok(())
            });
            if let Some(res) = out_opt {
                return res;
            }
        }
    }

    // Fallback for GPU/Metal/non-F32
    let x_f32 = x.to_dtype(DType::F32)?;
    let variance = x_f32.sqr()?.mean_keepdim(D::Minus1)?;
    let normed = x_f32.broadcast_div(&(variance + eps)?.sqrt()?)?;
    let normed = normed.to_dtype(x.dtype())?;
    Ok(normed.broadcast_mul(weight)?)
}

/// Single-pass fused `sum = x + residual` + `normed = rms_norm(sum, weight, eps)` on CPU.
pub fn fast_rms_norm_residual(
    x: &Tensor,
    residual: &Tensor,
    weight: &Tensor,
    eps: f64,
) -> Result<(Tensor, Tensor)> {
    if x.device().is_cpu()
        && residual.device().is_cpu()
        && x.dtype() == DType::F32
        && residual.dtype() == DType::F32
        && x.is_contiguous()
        && residual.is_contiguous()
        && weight.is_contiguous()
        && x.shape() == residual.shape()
    {
        let dims = x.dims();
        let d = *dims.last().unwrap_or(&0);
        if d > 0 && weight.elem_count() == d {
            let mut result = None;
            with_cpu_f32(x, |xs| {
                if let Some(Ok(pair)) = with_cpu_f32(residual, |rs| {
                    with_cpu_f32(weight, |ws| {
                        let n_rows = xs.len() / d;
                        let mut sum_out = vec![0.0f32; xs.len()];
                        let mut norm_out = vec![0.0f32; xs.len()];
                        let eps_f = eps as f32;
                        let inv_d = 1.0f32 / (d as f32);
                        for r in 0..n_rows {
                            let off = r * d;
                            let xr = &xs[off..off + d];
                            let rr = &rs[off..off + d];
                            let sr = &mut sum_out[off..off + d];
                            let nr = &mut norm_out[off..off + d];
                            let mut sum_sq = 0.0f32;
                            for i in 0..d {
                                let s = xr[i] + rr[i];
                                sr[i] = s;
                                sum_sq += s * s;
                            }
                            let inv_rms = 1.0f32 / (sum_sq * inv_d + eps_f).sqrt();
                            for i in 0..d {
                                nr[i] = sr[i] * inv_rms * ws[i];
                            }
                        }
                        let norm_t = Tensor::from_vec(norm_out, x.shape().clone(), x.device())?;
                        let sum_t = Tensor::from_vec(sum_out, x.shape().clone(), x.device())?;
                        Ok((norm_t, sum_t))
                    })
                    .unwrap_or_else(|| Err(anyhow::anyhow!("weight not cpu f32")))
                }) {
                    result = Some(pair);
                }
                Ok(())
            });
            if let Some(pair) = result {
                return Ok(pair);
            }
        }
    }

    let sum = (x + residual)?;
    let normed = fast_rms_norm(&sum, weight, eps)?;
    Ok((normed, sum))
}

/// Single-pass SwiGLU on fused `[..., 2 * inter_dim]` tensor: `silu(gate) * up`.
pub fn fast_swiglu_fused(gu: &Tensor, inter_dim: usize) -> Result<Tensor> {
    if gu.device().is_cpu() && gu.dtype() == DType::F32 && gu.is_contiguous() {
        let mut out_opt: Option<Result<Tensor>> = None;
        let mut out_dims = gu.dims().to_vec();
        if let Some(last) = out_dims.last_mut() {
            *last = inter_dim;
        }
        with_cpu_f32(gu, |src| {
            let stride = inter_dim * 2;
            let n_rows = src.len() / stride;
            let mut out = vec![0.0f32; n_rows * inter_dim];
            for r in 0..n_rows {
                let gate = &src[r * stride..r * stride + inter_dim];
                let up = &src[r * stride + inter_dim..(r + 1) * stride];
                let dst = &mut out[r * inter_dim..(r + 1) * inter_dim];
                for i in 0..inter_dim {
                    let g = gate[i];
                    dst[i] = (g / (1.0f32 + (-g).exp())) * up[i];
                }
            }
            out_opt = Some(Tensor::from_vec(out, out_dims, gu.device()).map_err(Into::into));
            Ok(())
        });
        if let Some(res) = out_opt {
            return res;
        }
    }

    let gate = gu.narrow(D::Minus1, 0, inter_dim)?;
    let up = gu.narrow(D::Minus1, inter_dim, inter_dim)?;
    let gate = candle_nn::ops::silu(&gate)?;
    Ok((gate * up)?)
}

/// Apply RMSNorm in-place per head on a `[num_heads * head_dim]` slice.
#[inline]
pub fn rms_norm_heads_inplace(data: &mut [f32], num_heads: usize, head_dim: usize, weight: &[f32], eps: f32) {
    let inv_d = 1.0f32 / (head_dim as f32);
    for h in 0..num_heads {
        let head = &mut data[h * head_dim..(h + 1) * head_dim];
        let mut sum_sq = 0.0f32;
        for &v in head.iter() {
            sum_sq += v * v;
        }
        let inv_rms = 1.0f32 / (sum_sq * inv_d + eps).sqrt();
        for i in 0..head_dim {
            head[i] = head[i] * inv_rms * weight[i];
        }
    }
}

/// Apply RoPE rotation in-place on `[num_heads, head_dim]` where `cos`/`sin` are `[head_dim / 2]`.
#[inline]
pub fn apply_rope_inplace(data: &mut [f32], num_heads: usize, head_dim: usize, cos: &[f32], sin: &[f32]) {
    let half = head_dim / 2;
    for h in 0..num_heads {
        let head = &mut data[h * head_dim..(h + 1) * head_dim];
        let (x1, x2) = head.split_at_mut(half);
        for i in 0..half {
            let a = x1[i];
            let b = x2[i];
            let c = cos[i];
            let s = sin[i];
            x1[i] = a * c - b * s;
            x2[i] = b * c + a * s;
        }
    }
}

/// Head-major pre-allocated CPU KV cache (`[num_kv_heads, max_seq, head_dim]`).
///
/// Eliminates all per-step `Tensor::cat` allocations, `repeat_kv` expansions,
/// and `k.transpose().contiguous()` copies during autoregressive CPU decoding.
pub struct CpuKVCache {
    k_buf: Vec<f32>,
    v_buf: Vec<f32>,
    current_len: usize,
    max_seq: usize,
    num_kv_heads: usize,
    head_dim: usize,
}

impl CpuKVCache {
    pub fn new(num_kv_heads: usize, max_seq: usize, head_dim: usize) -> Self {
        let total = num_kv_heads * max_seq * head_dim;
        Self {
            k_buf: vec![0.0f32; total],
            v_buf: vec![0.0f32; total],
            current_len: 0,
            max_seq,
            num_kv_heads,
            head_dim,
        }
    }

    pub fn reset(&mut self) {
        self.current_len = 0;
    }

    pub fn len(&self) -> usize {
        self.current_len
    }

    /// Ensure capacity for at least `needed` sequence positions.
    fn ensure_capacity(&mut self, needed: usize) {
        if needed <= self.max_seq {
            return;
        }
        let new_max = needed.next_power_of_two();
        let mut new_k = vec![0.0f32; self.num_kv_heads * new_max * self.head_dim];
        let mut new_v = vec![0.0f32; self.num_kv_heads * new_max * self.head_dim];
        let copy_elems = self.current_len * self.head_dim;
        for h in 0..self.num_kv_heads {
            let old_off = h * self.max_seq * self.head_dim;
            let new_off = h * new_max * self.head_dim;
            new_k[new_off..new_off + copy_elems]
                .copy_from_slice(&self.k_buf[old_off..old_off + copy_elems]);
            new_v[new_off..new_off + copy_elems]
                .copy_from_slice(&self.v_buf[old_off..old_off + copy_elems]);
        }
        self.k_buf = new_k;
        self.v_buf = new_v;
        self.max_seq = new_max;
    }

    /// Append a single token `[num_kv_heads * head_dim]` and compute GQA attention for `seq_len == 1`.
    pub fn append_and_attend_single(
        &mut self,
        q: &[f32],     // [num_heads * head_dim]
        k_new: &[f32], // [num_kv_heads * head_dim]
        v_new: &[f32], // [num_kv_heads * head_dim]
        num_heads: usize,
        scale: f32,
        out: &mut [f32], // [num_heads * head_dim]
    ) {
        let pos = self.current_len;
        self.ensure_capacity(pos + 1);
        let hd = self.head_dim;
        let head_stride = self.max_seq * hd;

        for kh in 0..self.num_kv_heads {
            let dst_off = kh * head_stride + pos * hd;
            let src_off = kh * hd;
            self.k_buf[dst_off..dst_off + hd].copy_from_slice(&k_new[src_off..src_off + hd]);
            self.v_buf[dst_off..dst_off + hd].copy_from_slice(&v_new[src_off..src_off + hd]);
        }
        self.current_len = pos + 1;
        let total_len = self.current_len;
        let n_rep = num_heads / self.num_kv_heads;

        // Scratch scores buffer on stack for common short sequences (<= 512), heap otherwise
        let mut stack_scores = [0.0f32; 512];
        let mut heap_scores = Vec::new();
        let scores: &mut [f32] = if total_len <= stack_scores.len() {
            &mut stack_scores[..total_len]
        } else {
            heap_scores.resize(total_len, 0.0f32);
            &mut heap_scores[..]
        };

        for h in 0..num_heads {
            let kh = h / n_rep;
            let qh = &q[h * hd..(h + 1) * hd];
            let kh_base = kh * head_stride;

            let mut max_score = f32::NEG_INFINITY;
            for t in 0..total_len {
                let kt = &self.k_buf[kh_base + t * hd..kh_base + (t + 1) * hd];
                let mut dot = 0.0f32;
                for d in 0..hd {
                    dot += qh[d] * kt[d];
                }
                let s = dot * scale;
                scores[t] = s;
                if s > max_score {
                    max_score = s;
                }
            }

            let mut sum_exp = 0.0f32;
            for s in scores.iter_mut() {
                let e = (*s - max_score).exp();
                *s = e;
                sum_exp += e;
            }
            let inv_sum = 1.0f32 / sum_exp;

            let oh = &mut out[h * hd..(h + 1) * hd];
            oh.fill(0.0f32);
            for t in 0..total_len {
                let w = scores[t] * inv_sum;
                let vt = &self.v_buf[kh_base + t * hd..kh_base + (t + 1) * hd];
                for d in 0..hd {
                    oh[d] += w * vt[d];
                }
            }
        }
    }

    /// Append `[1, num_kv_heads, seq_len, head_dim]` tensors (e.g. prefill) and return full K/V views.
    pub fn update_tensors(&mut self, k: &Tensor, v: &Tensor) -> Result<(Tensor, Tensor)> {
        let (_b, n_kh, new_seq, hd) = k.dims4()?;
        debug_assert_eq!(n_kh, self.num_kv_heads);
        debug_assert_eq!(hd, self.head_dim);
        let k_c = k.contiguous()?;
        let v_c = v.contiguous()?;
        let k_vec: Vec<f32> = k_c.flatten_all()?.to_vec1()?;
        let v_vec: Vec<f32> = v_c.flatten_all()?.to_vec1()?;

        let pos = self.current_len;
        let new_len = pos + new_seq;
        self.ensure_capacity(new_len);
        let head_stride = self.max_seq * hd;

        for kh in 0..self.num_kv_heads {
            let src_off = kh * new_seq * hd;
            let dst_off = kh * head_stride + pos * hd;
            self.k_buf[dst_off..dst_off + new_seq * hd]
                .copy_from_slice(&k_vec[src_off..src_off + new_seq * hd]);
            self.v_buf[dst_off..dst_off + new_seq * hd]
                .copy_from_slice(&v_vec[src_off..src_off + new_seq * hd]);
        }
        self.current_len = new_len;

        let mut k_out = Vec::with_capacity(self.num_kv_heads * new_len * hd);
        let mut v_out = Vec::with_capacity(self.num_kv_heads * new_len * hd);
        for kh in 0..self.num_kv_heads {
            let off = kh * head_stride;
            k_out.extend_from_slice(&self.k_buf[off..off + new_len * hd]);
            v_out.extend_from_slice(&self.v_buf[off..off + new_len * hd]);
        }
        let dev = k.device();
        Ok((
            Tensor::from_vec(k_out, (1, self.num_kv_heads, new_len, hd), dev)?,
            Tensor::from_vec(v_out, (1, self.num_kv_heads, new_len, hd), dev)?,
        ))
    }
}

/// Fast CPU sampling on a single `[vocab]` logit slice (`batch == 1`), avoiding
/// intermediate Candle tensor allocations for penalty/suppression/top-k/top-p/multinomial.
pub fn sample_cpu_logits(
    logits: &[f32],
    seen_tokens: &[bool],
    repetition_penalty: f64,
    eos_token_id: Option<u32>,
    token_count: usize,
    min_new_tokens: usize,
    temperature: f64,
    top_k: usize,
    top_p: f64,
    rand_u01: f32,
) -> u32 {
    let vocab = logits.len();
    let mut work = logits.to_vec();

    // 1. Repetition penalty
    if (repetition_penalty - 1.0).abs() >= 1e-9 {
        let pen = repetition_penalty as f32;
        let inv_pen = 1.0f32 / pen;
        for (i, &seen) in seen_tokens.iter().enumerate().take(vocab) {
            if seen {
                let v = work[i];
                work[i] = if v > 0.0 { v * inv_pen } else { v * pen };
            }
        }
    }

    // 2. Suppress reserved control tokens [vocab - 1024, vocab) except EOS
    let suppress_start = vocab.saturating_sub(1024);
    for (i, v) in work.iter_mut().enumerate().skip(suppress_start) {
        if Some(i as u32) != eos_token_id {
            *v = f32::NEG_INFINITY;
        }
    }

    // 3. Enforce min_new_tokens before allowing EOS
    if token_count < min_new_tokens {
        if let Some(eos) = eos_token_id {
            if (eos as usize) < vocab {
                work[eos as usize] = f32::NEG_INFINITY;
            }
        }
    }

    // 4. Greedy fast path
    if temperature < 0.01 {
        let mut best_idx = 0usize;
        let mut best_val = f32::NEG_INFINITY;
        for (i, &v) in work.iter().enumerate() {
            if v > best_val {
                best_val = v;
                best_idx = i;
            }
        }
        return best_idx as u32;
    }

    // 5. Temperature scaling
    if (temperature - 1.0).abs() >= 1e-9 && temperature > 0.0 {
        let inv_t = 1.0f32 / (temperature as f32);
        for v in &mut work {
            if v.is_finite() {
                *v *= inv_t;
            }
        }
    }

    // 6. Top-k + Top-p on finite candidates (avoids sorting 3072 elems twice)
    let k = if top_k > 0 { top_k.min(vocab) } else { vocab };
    let mut candidates: Vec<(usize, f32)> = work
        .iter()
        .enumerate()
        .filter_map(|(i, &v)| if v > f32::NEG_INFINITY { Some((i, v)) } else { None })
        .collect();
    if candidates.is_empty() {
        return 0;
    }
    if k < candidates.len() {
        candidates.select_nth_unstable_by(k - 1, |a, b| {
            b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal)
        });
        candidates.truncate(k);
    }
    candidates.sort_unstable_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));

    let max_val = candidates[0].1;
    let mut exp_probs: Vec<f32> = candidates.iter().map(|&(_, v)| (v - max_val).exp()).collect();
    let sum_all: f32 = exp_probs.iter().sum();
    if sum_all <= 0.0 || !sum_all.is_finite() {
        return candidates[0].0 as u32;
    }

    // Top-p truncation
    let mut keep = candidates.len();
    if top_p < 1.0 && top_p > 0.0 {
        let p_limit = (top_p as f32) * sum_all;
        let mut cum = 0.0f32;
        for (idx, &ep) in exp_probs.iter().enumerate() {
            cum += ep;
            if cum > p_limit {
                keep = idx + 1;
                break;
            }
        }
    }
    exp_probs.truncate(keep);

    let keep_sum: f32 = exp_probs.iter().sum();
    let target = rand_u01.clamp(0.0, 0.999_999_9) * keep_sum;
    let mut acc = 0.0f32;
    for (i, &ep) in exp_probs.iter().enumerate() {
        acc += ep;
        if acc >= target {
            return candidates[i].0 as u32;
        }
    }
    candidates[keep - 1].0 as u32
}

/// Optional CPU quantization mode for `Qwen3-TTS` linear layers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CpuQuantMode {
    None,
    Q8_0,
    Q4K,
}

impl CpuQuantMode {
    pub fn as_ggml_dtype(self) -> Option<GgmlDType> {
        match self {
            Self::None => None,
            Self::Q8_0 => Some(GgmlDType::Q8_0),
            Self::Q4K => Some(GgmlDType::Q4K),
        }
    }

    /// Resolve CPU quantization mode on CPU devices:
    /// respects `QWEN3_CPU_QUANT` (`none` | `q8` | `q4k`), defaulting to `Q4K`
    /// (with `Q8_0` LM heads) for ~14x matmul speedup and sub-1s load on Windows CPU.
    pub fn for_device(device: &Device) -> Self {
        if !device.is_cpu() {
            return Self::None;
        }
        match std::env::var("QWEN3_CPU_QUANT")
            .unwrap_or_default()
            .to_lowercase()
            .as_str()
        {
            "none" | "f32" => Self::None,
            "q8" | "q8_0" => Self::Q8_0,
            _ => Self::Q4K,
        }
    }
}
