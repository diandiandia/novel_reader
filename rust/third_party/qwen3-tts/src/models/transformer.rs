//! Shared transformer building blocks for Qwen3-TTS
//!
//! Contains `KVCache`, `RotaryEmbedding`, `MRoPE`, `Attention`, `MLP`,
//! and `DecoderLayer` — used by both `TalkerModel` and `CodePredictor`.

use anyhow::Result;
use candle_core::quantized::GgmlDType;
use candle_core::{Device, IndexOp, Module, Tensor, D};
use candle_nn::{rms_norm, RmsNorm, VarBuilder};

use super::cpu_ops::{
    apply_rope_inplace, fast_rms_norm, fast_swiglu_fused, rms_norm_heads_inplace, with_cpu_f32,
    FastLinear,
};
use super::fused_ops::FusedRmsNorm;

#[cfg(feature = "flash-attn")]
use candle_flash_attn::flash_attn;

use super::config::Qwen3TTSConfig;

/// Create a causal attention mask.
///
/// Returns a `[1, 1, seq_len, offset + seq_len]` tensor where position `(i, j)`
/// is `0.0` if `j <= offset + i` (allowed) and `NEG_INFINITY` (masked).
pub fn create_causal_mask(seq_len: usize, offset: usize, device: &Device) -> Result<Tensor> {
    let total_len = offset + seq_len;
    let mask: Vec<f32> = (0..seq_len)
        .flat_map(|i| {
            (0..total_len).map(move |j| {
                if j <= offset + i {
                    0.0
                } else {
                    f32::NEG_INFINITY
                }
            })
        })
        .collect();

    Ok(Tensor::new(mask.as_slice(), device)?.reshape((1, 1, seq_len, total_len))?)
}

/// Apply RoPE rotation to a tensor.
///
/// `x` has shape `[batch, heads, seq_len, head_dim]`.
/// `cos` and `sin` have shape `[seq_len, head_dim/2]`.
fn apply_rope_rotation(x: &Tensor, cos: &Tensor, sin: &Tensor) -> Result<Tensor> {
    let (_b, _h, _seq, d) = x.dims4()?;
    let x1 = x.narrow(D::Minus1, 0, d / 2)?;
    let x2 = x.narrow(D::Minus1, d / 2, d / 2)?;

    // Broadcast cos/sin from [seq_len, half_dim] to [1, 1, seq_len, half_dim]
    let cos = cos
        .unsqueeze(0)?
        .unsqueeze(0)?
        .to_dtype(x.dtype())?
        .broadcast_as(x1.shape())?;
    let sin = sin
        .unsqueeze(0)?
        .unsqueeze(0)?
        .to_dtype(x.dtype())?
        .broadcast_as(x1.shape())?;

    // Standard RoPE: [x1*cos - x2*sin, x2*cos + x1*sin]
    let rotated = Tensor::cat(
        &[
            &(x1.mul(&cos)? - x2.mul(&sin)?)?,
            &(x2.mul(&cos)? + x1.mul(&sin)?)?,
        ],
        D::Minus1,
    )?;

    Ok(rotated)
}

/// Rotary position embedding (standard RoPE)
pub struct RotaryEmbedding {
    cos: Tensor,
    sin: Tensor,
    cos_vec: Vec<f32>,
    sin_vec: Vec<f32>,
    half_dim: usize,
    max_seq_len: usize,
}

impl RotaryEmbedding {
    pub fn new(dim: usize, max_seq_len: usize, theta: f64, device: &Device) -> Result<Self> {
        let half_dim = dim / 2;
        let inv_freq: Vec<f32> = (0..dim)
            .step_by(2)
            .map(|i| 1.0 / (theta as f32).powf(i as f32 / dim as f32))
            .collect();

        let mut cos_vec = Vec::with_capacity(max_seq_len * half_dim);
        let mut sin_vec = Vec::with_capacity(max_seq_len * half_dim);
        for pos in 0..max_seq_len {
            let p = pos as f32;
            for &freq in &inv_freq {
                let angle = p * freq;
                cos_vec.push(angle.cos());
                sin_vec.push(angle.sin());
            }
        }

        let cos = Tensor::from_vec(cos_vec.clone(), (max_seq_len, half_dim), device)?;
        let sin = Tensor::from_vec(sin_vec.clone(), (max_seq_len, half_dim), device)?;

        Ok(Self {
            cos,
            sin,
            cos_vec,
            sin_vec,
            half_dim,
            max_seq_len,
        })
    }

    pub fn apply(&self, q: &Tensor, k: &Tensor, offset: usize) -> Result<(Tensor, Tensor)> {
        let seq_len = q.dim(2)?;
        let cos = self.cos.i(offset..offset + seq_len)?;
        let sin = self.sin.i(offset..offset + seq_len)?;

        let q_rot = apply_rope_rotation(q, &cos, &sin)?;
        let k_rot = apply_rope_rotation(k, &cos, &sin)?;

        Ok((q_rot, k_rot))
    }

    #[inline]
    pub fn cpu_cos_sin(&self, offset: usize) -> Option<(&[f32], &[f32])> {
        if offset < self.max_seq_len {
            let start = offset * self.half_dim;
            let end = start + self.half_dim;
            Some((&self.cos_vec[start..end], &self.sin_vec[start..end]))
        } else {
            None
        }
    }
}

/// Multimodal Rotary Embedding (MRoPE) for 3D positions (temporal, height, width)
///
/// Uses interleaved layout matching Qwen3-TTS's rope_scaling configuration.
/// For TTS, all 3 position dimensions use the same value, so precomputed
/// rotary tables are identical to standard RoPE while avoiding per-layer
/// trigonometry recomputation.
pub struct MRoPE {
    inv_freq: Tensor,
    device: Device,
    cached: RotaryEmbedding,
}

impl MRoPE {
    /// Create MRoPE with specified mrope_section
    pub fn new(
        dim: usize,
        theta: f64,
        _mrope_section: [usize; 3],
        device: &Device,
    ) -> Result<Self> {
        let inv_freq: Vec<f32> = (0..dim)
            .step_by(2)
            .map(|i| 1.0 / (theta as f32).powf(i as f32 / dim as f32))
            .collect();
        let inv_freq = Tensor::new(inv_freq.as_slice(), device)?;
        let cached = RotaryEmbedding::new(dim, 2048, theta, device)?;

        Ok(Self {
            inv_freq,
            device: device.clone(),
            cached,
        })
    }

    /// Apply MRoPE to query and key tensors
    pub fn apply(
        &self,
        q: &Tensor,
        k: &Tensor,
        offset: usize,
        seq_len: usize,
    ) -> Result<(Tensor, Tensor)> {
        if offset + seq_len <= self.cached.max_seq_len {
            return self.cached.apply(q, k, offset);
        }

        let positions: Vec<f32> = (offset..offset + seq_len).map(|i| i as f32).collect();
        let pos = Tensor::new(positions.as_slice(), &self.device)?; // [seq_len]
        let pos_col = pos.unsqueeze(1)?; // [seq_len, 1]
        let inv_freq_row = self.inv_freq.unsqueeze(0)?; // [1, head_dim/2]
        let freqs = pos_col.matmul(&inv_freq_row)?; // [seq_len, head_dim/2]
        let cos = freqs.cos()?;
        let sin = freqs.sin()?;

        let q_rot = apply_rope_rotation(q, &cos, &sin)?;
        let k_rot = apply_rope_rotation(k, &cos, &sin)?;

        Ok((q_rot, k_rot))
    }

    #[inline]
    pub fn cpu_cos_sin(&self, offset: usize) -> Option<(&[f32], &[f32])> {
        self.cached.cpu_cos_sin(offset)
    }
}

/// Either standard RoPE or MRoPE (multimodal)
pub enum RoPEType {
    Standard(RotaryEmbedding),
    Multimodal(MRoPE),
}

impl RoPEType {
    /// Apply rotary embedding to Q and K tensors
    pub fn apply(&self, q: &Tensor, k: &Tensor, offset: usize) -> Result<(Tensor, Tensor)> {
        match self {
            RoPEType::Standard(rope) => rope.apply(q, k, offset),
            RoPEType::Multimodal(mrope) => {
                let seq_len = q.dim(2)?;
                mrope.apply(q, k, offset, seq_len)
            }
        }
    }

    #[inline]
    pub fn cpu_cos_sin(&self, offset: usize) -> Option<(&[f32], &[f32])> {
        match self {
            RoPEType::Standard(rope) => rope.cpu_cos_sin(offset),
            RoPEType::Multimodal(mrope) => mrope.cpu_cos_sin(offset),
        }
    }
}

/// Multi-head attention with grouped-query attention and QK normalization
pub struct Attention {
    qkv_proj: FastLinear,
    o_proj: FastLinear,
    q_norm: RmsNorm,
    k_norm: RmsNorm,
    q_norm_w: Vec<f32>,
    k_norm_w: Vec<f32>,
    eps: f64,
    num_heads: usize,
    num_kv_heads: usize,
    head_dim: usize,
    scale: f64,
}

impl Attention {
    pub fn new(config: &Qwen3TTSConfig, vb: VarBuilder) -> Result<Self> {
        Self::new_with_quant(config, vb, None)
    }

    pub fn new_with_quant(
        config: &Qwen3TTSConfig,
        vb: VarBuilder,
        qdtype: Option<GgmlDType>,
    ) -> Result<Self> {
        let hidden_size = config.hidden_size;
        let num_heads = config.num_attention_heads;
        let num_kv_heads = config.num_kv_heads();
        let head_dim = config.head_dim();
        let q_dim = num_heads * head_dim;
        let kv_dim = num_kv_heads * head_dim;

        let qkv_proj = FastLinear::load_fused(
            hidden_size,
            &[
                (vb.pp("q_proj"), q_dim),
                (vb.pp("k_proj"), kv_dim),
                (vb.pp("v_proj"), kv_dim),
            ],
            qdtype,
        )?;
        let o_proj = FastLinear::load(q_dim, hidden_size, false, vb.pp("o_proj"), qdtype)?;

        // QK normalization: RMSNorm applied per-head after projection
        let q_norm = rms_norm(head_dim, config.rms_norm_eps, vb.pp("q_norm"))?;
        let k_norm = rms_norm(head_dim, config.rms_norm_eps, vb.pp("k_norm"))?;

        let (q_norm_w, k_norm_w) = if vb.device().is_cpu() {
            let qw = vb
                .pp("q_norm")
                .get(head_dim, "weight")?
                .to_dtype(candle_core::DType::F32)?
                .to_vec1::<f32>()?;
            let kw = vb
                .pp("k_norm")
                .get(head_dim, "weight")?
                .to_dtype(candle_core::DType::F32)?
                .to_vec1::<f32>()?;
            (qw, kw)
        } else {
            (Vec::new(), Vec::new())
        };

        Ok(Self {
            qkv_proj,
            o_proj,
            q_norm,
            k_norm,
            q_norm_w,
            k_norm_w,
            eps: config.rms_norm_eps,
            num_heads,
            num_kv_heads,
            head_dim,
            scale: 1.0 / (head_dim as f64).sqrt(),
        })
    }

    pub fn forward(
        &self,
        hidden_states: &Tensor,
        rope: &RoPEType,
        attention_mask: Option<&Tensor>,
        mut kv_cache: Option<&mut AnyKVCache>,
        offset: usize,
    ) -> Result<Tensor> {
        let (batch, seq_len, _) = hidden_states.dims3()?;
        let q_dim = self.num_heads * self.head_dim;
        let kv_dim = self.num_kv_heads * self.head_dim;

        // Fast CPU single-token decode path (zero intermediate Tensor allocations)
        if hidden_states.device().is_cpu()
            && batch == 1
            && seq_len == 1
            && attention_mask.is_none()
            && !self.q_norm_w.is_empty()
        {
            if let (Some(AnyKVCache::Cpu(cpu_cache)), Some((cos, sin))) =
                (kv_cache.as_deref_mut(), rope.cpu_cos_sin(offset))
            {
                let qkv = self.qkv_proj.forward(hidden_states)?;
                let mut q = vec![0.0f32; q_dim];
                let mut k = vec![0.0f32; kv_dim];
                let mut v = vec![0.0f32; kv_dim];
                let mut copied = false;
                if let Some(res) = with_cpu_f32(&qkv, |s| {
                    if s.len() == q_dim + 2 * kv_dim {
                        q.copy_from_slice(&s[..q_dim]);
                        k.copy_from_slice(&s[q_dim..q_dim + kv_dim]);
                        v.copy_from_slice(&s[q_dim + kv_dim..]);
                        copied = true;
                    }
                    Ok(())
                }) {
                    res?;
                }
                if copied {
                    rms_norm_heads_inplace(
                        &mut q,
                        self.num_heads,
                        self.head_dim,
                        &self.q_norm_w,
                        self.eps as f32,
                    );
                    rms_norm_heads_inplace(
                        &mut k,
                        self.num_kv_heads,
                        self.head_dim,
                        &self.k_norm_w,
                        self.eps as f32,
                    );
                    apply_rope_inplace(&mut q, self.num_heads, self.head_dim, cos, sin);
                    apply_rope_inplace(&mut k, self.num_kv_heads, self.head_dim, cos, sin);
                    let mut attn_out = vec![0.0f32; q_dim];
                    cpu_cache.append_and_attend_single(
                        &q,
                        &k,
                        &v,
                        self.num_heads,
                        self.scale as f32,
                        &mut attn_out,
                    );
                    let attn_t = Tensor::from_vec(attn_out, (1, 1, q_dim), hidden_states.device())?;
                    return self.o_proj.forward(&attn_t);
                }
            }
        }

        // Standard / prefill / GPU path with fused QKV projection
        let qkv = self.qkv_proj.forward(hidden_states)?;
        let q = qkv.narrow(D::Minus1, 0, q_dim)?;
        let k = qkv.narrow(D::Minus1, q_dim, kv_dim)?;
        let v = qkv.narrow(D::Minus1, q_dim + kv_dim, kv_dim)?;

        // Reshape to [batch, seq, heads, head_dim] for QK norm
        let q = q.reshape((batch, seq_len, self.num_heads, self.head_dim))?;
        let k = k.reshape((batch, seq_len, self.num_kv_heads, self.head_dim))?;
        let v = v.reshape((batch, seq_len, self.num_kv_heads, self.head_dim))?;

        // Apply QK normalization (per-head RMSNorm)
        let q = self.q_norm.forward(&q)?;
        let k = self.k_norm.forward(&k)?;

        // Transpose to [batch, heads, seq, head_dim]
        let q = q.transpose(1, 2)?;
        let k = k.transpose(1, 2)?;
        let v = v.transpose(1, 2)?;

        // Apply rotary embeddings
        let (q, k) = rope.apply(&q, &k, offset)?;

        // Update KV cache
        let (k, v) = if let Some(cache) = kv_cache {
            cache.update(&k, &v)?
        } else {
            (k, v)
        };

        // ---- Attention computation ----
        // Priority: flash-attn (CUDA) > Metal SDPA > manual matmul fallback

        #[cfg(feature = "flash-attn")]
        let use_flash = q.device().is_cuda();
        #[cfg(not(feature = "flash-attn"))]
        let use_flash = false;

        let attn_output = if use_flash {
            #[cfg(feature = "flash-attn")]
            {
                // Flash Attention 2: handles GQA natively (no repeat_kv needed),
                // uses causal=true instead of an explicit attention mask.
                // Requires half-precision — cast f32→bf16 for the kernel, cast back after.
                let _ = attention_mask;
                let input_dtype = q.dtype();
                // flash_attn expects [B, S, H, D] — transpose back from [B, H, S, D]
                let q = q
                    .transpose(1, 2)?
                    .to_dtype(candle_core::DType::BF16)?
                    .contiguous()?;
                let k = k
                    .transpose(1, 2)?
                    .to_dtype(candle_core::DType::BF16)?
                    .contiguous()?;
                let v = v
                    .transpose(1, 2)?
                    .to_dtype(candle_core::DType::BF16)?
                    .contiguous()?;
                let softmax_scale = self.scale as f32;
                let attn_output = flash_attn(&q, &k, &v, softmax_scale, /* causal */ true)?;
                // [B, S_q, H_q, D] → cast back → [B, S_q, hidden]
                attn_output.to_dtype(input_dtype)?.reshape((
                    batch,
                    seq_len,
                    self.num_heads * self.head_dim,
                ))?
            }
            #[cfg(not(feature = "flash-attn"))]
            unreachable!()
        } else if q.device().is_metal() && attention_mask.is_none() {
            // Metal SDPA for decode steps (seq_len=1, no mask needed).
            // Fused tiled kernel with native GQA; 2-pass for k_seq >= 1024.
            // Layout: [B, H, S, D] — already in this form after transpose.
            let q = q.contiguous()?;
            let k = k.contiguous()?;
            let v = v.contiguous()?;
            let attn_output = candle_nn::ops::sdpa(
                &q,
                &k,
                &v,
                /* mask */ None,
                /* causal */ true,
                self.scale as f32,
                /* softcapping */ 1.0,
            )?;
            attn_output.transpose(1, 2)?.reshape((
                batch,
                seq_len,
                self.num_heads * self.head_dim,
            ))?
        } else {
            // CPU/CUDA-without-flash fallback: manual scaled dot-product attention
            let k = self.repeat_kv(&k)?;
            let v = self.repeat_kv(&v)?;
            let q = q.contiguous()?;
            let k = k.contiguous()?;
            let v = v.contiguous()?;
            let attn_weights =
                (q.matmul(&k.transpose(D::Minus2, D::Minus1)?.contiguous()?)? * self.scale)?;
            let attn_weights = if let Some(mask) = attention_mask {
                let mask = mask.to_dtype(attn_weights.dtype())?;
                attn_weights.broadcast_add(&mask)?
            } else {
                attn_weights
            };
            let attn_weights = candle_nn::ops::softmax_last_dim(&attn_weights)?;
            let attn_output = attn_weights.matmul(&v)?;
            attn_output.transpose(1, 2)?.reshape((
                batch,
                seq_len,
                self.num_heads * self.head_dim,
            ))?
        };

        Ok(self.o_proj.forward(&attn_output)?)
    }

    fn repeat_kv(&self, x: &Tensor) -> Result<Tensor> {
        let n_rep = self.num_heads / self.num_kv_heads;
        if n_rep == 1 {
            return Ok(x.clone());
        }

        let (batch, num_kv_heads, seq_len, head_dim) = x.dims4()?;
        let x = x
            .unsqueeze(2)?
            .expand((batch, num_kv_heads, n_rep, seq_len, head_dim))?
            .reshape((batch, num_kv_heads * n_rep, seq_len, head_dim))?;
        Ok(x)
    }
}

/// MLP block with SwiGLU activation
pub struct MLP {
    gate_up_proj: FastLinear,
    down_proj: FastLinear,
    intermediate_size: usize,
}

impl MLP {
    pub fn new(config: &Qwen3TTSConfig, vb: VarBuilder) -> Result<Self> {
        Self::new_with_quant(config, vb, None)
    }

    pub fn new_with_quant(
        config: &Qwen3TTSConfig,
        vb: VarBuilder,
        qdtype: Option<GgmlDType>,
    ) -> Result<Self> {
        let hidden_size = config.hidden_size;
        let intermediate_size = config.intermediate_size;

        let gate_up_proj = FastLinear::load_fused(
            hidden_size,
            &[
                (vb.pp("gate_proj"), intermediate_size),
                (vb.pp("up_proj"), intermediate_size),
            ],
            qdtype,
        )?;
        let down_proj = FastLinear::load(
            intermediate_size,
            hidden_size,
            false,
            vb.pp("down_proj"),
            qdtype,
        )?;

        Ok(Self {
            gate_up_proj,
            down_proj,
            intermediate_size,
        })
    }

    pub fn forward(&self, x: &Tensor) -> Result<Tensor> {
        let gu = self.gate_up_proj.forward(x)?;
        let fused = fast_swiglu_fused(&gu, self.intermediate_size)?;
        self.down_proj.forward(&fused)
    }
}

/// Transformer decoder layer
pub struct DecoderLayer {
    self_attn: Attention,
    mlp: MLP,
    input_layernorm: RmsNorm,
    input_layernorm_w: Tensor,
    eps: f64,
    post_attention_layernorm: FusedRmsNorm,
}

impl DecoderLayer {
    pub fn new(config: &Qwen3TTSConfig, vb: VarBuilder) -> Result<Self> {
        Self::new_with_quant(config, vb, None)
    }

    pub fn new_with_quant(
        config: &Qwen3TTSConfig,
        vb: VarBuilder,
        qdtype: Option<GgmlDType>,
    ) -> Result<Self> {
        let in_norm_vb = vb.pp("input_layernorm");
        let input_layernorm = rms_norm(config.hidden_size, config.rms_norm_eps, in_norm_vb.clone())?;
        let input_layernorm_w = in_norm_vb
            .get(config.hidden_size, "weight")?
            .to_dtype(candle_core::DType::F32)?;
        Ok(Self {
            self_attn: Attention::new_with_quant(config, vb.pp("self_attn"), qdtype)?,
            mlp: MLP::new_with_quant(config, vb.pp("mlp"), qdtype)?,
            input_layernorm,
            input_layernorm_w,
            eps: config.rms_norm_eps,
            post_attention_layernorm: FusedRmsNorm::load(
                config.hidden_size,
                config.rms_norm_eps,
                vb.pp("post_attention_layernorm"),
            )?,
        })
    }

    pub fn forward(
        &self,
        hidden_states: &Tensor,
        rope: &RoPEType,
        attention_mask: Option<&Tensor>,
        kv_cache: Option<&mut AnyKVCache>,
        offset: usize,
    ) -> Result<Tensor> {
        // Self-attention with residual
        let residual = hidden_states;
        let hidden_states = if hidden_states.device().is_cpu()
            && hidden_states.dtype() == candle_core::DType::F32
        {
            fast_rms_norm(hidden_states, &self.input_layernorm_w, self.eps)?
        } else {
            self.input_layernorm.forward(hidden_states)?
        };
        let hidden_states =
            self.self_attn
                .forward(&hidden_states, rope, attention_mask, kv_cache, offset)?;

        // Fused: residual add + post_attention_layernorm in one kernel (CUDA/CPU)
        let (normed, hidden_states) = self
            .post_attention_layernorm
            .forward_residual(&hidden_states, residual)?;

        // MLP with residual
        let mlp_out = self.mlp.forward(&normed)?;
        let hidden_states = (hidden_states + mlp_out)?;

        Ok(hidden_states)
    }
}

// KVCache, PreAllocKVCache, and AnyKVCache are defined in kv_cache.rs
pub use super::kv_cache::{AnyKVCache, KVCache, PreAllocKVCache};

#[cfg(test)]
mod tests {
    use super::*;
    use candle_core::DType;
    use candle_nn::VarMap;

    fn create_mock_vb(device: &Device) -> VarBuilder<'static> {
        let varmap = VarMap::new();
        VarBuilder::from_varmap(&varmap, DType::F32, device)
    }

    fn small_config() -> Qwen3TTSConfig {
        Qwen3TTSConfig {
            vocab_size: 1000,
            hidden_size: 64,
            intermediate_size: 128,
            num_hidden_layers: 2,
            num_attention_heads: 4,
            num_key_value_heads: Some(2),
            max_position_embeddings: 512,
            rope_theta: 10000.0,
            rms_norm_eps: 1e-6,
            ..Default::default()
        }
    }

    #[test]
    fn test_rotary_embedding_creation() {
        let device = Device::Cpu;
        let rope = RotaryEmbedding::new(64, 512, 10000.0, &device).unwrap();
        // Verify cos/sin shapes match expected dim
        assert_eq!(rope.cos.dims()[1], 32); // dim / 2
    }

    #[test]
    fn test_rotary_embedding_shape() {
        let device = Device::Cpu;
        let rope = RotaryEmbedding::new(64, 512, 10000.0, &device).unwrap();

        // cos and sin should be [max_seq_len, dim/2]
        assert_eq!(rope.cos.dims()[0], 512);
        assert_eq!(rope.cos.dims()[1], 32); // dim / 2
        assert_eq!(rope.sin.dims()[0], 512);
        assert_eq!(rope.sin.dims()[1], 32);
    }

    #[test]
    fn test_rotary_embedding_apply() {
        let device = Device::Cpu;
        let rope = RotaryEmbedding::new(16, 512, 10000.0, &device).unwrap();

        // q, k: [batch, heads, seq, head_dim]
        let q = Tensor::randn(0.0f32, 1.0, (2, 4, 10, 16), &device).unwrap();
        let k = Tensor::randn(0.0f32, 1.0, (2, 4, 10, 16), &device).unwrap();

        let (q_rot, k_rot) = rope.apply(&q, &k, 0).unwrap();

        assert_eq!(q_rot.dims(), q.dims());
        assert_eq!(k_rot.dims(), k.dims());
    }

    #[test]
    fn test_rotary_embedding_with_offset() {
        let device = Device::Cpu;
        let rope = RotaryEmbedding::new(16, 512, 10000.0, &device).unwrap();

        let q = Tensor::randn(0.0f32, 1.0, (1, 2, 5, 16), &device).unwrap();
        let k = Tensor::randn(0.0f32, 1.0, (1, 2, 5, 16), &device).unwrap();

        let (q_rot, k_rot) = rope.apply(&q, &k, 100).unwrap();

        assert_eq!(q_rot.dims(), &[1, 2, 5, 16]);
        assert_eq!(k_rot.dims(), &[1, 2, 5, 16]);
    }

    #[test]
    fn test_kv_cache_new() {
        let cache = KVCache::new();
        assert!(cache.k.is_none());
        assert!(cache.v.is_none());
    }

    #[test]
    fn test_kv_cache_update() {
        let device = Device::Cpu;
        let mut cache = KVCache::new();

        let k1 = Tensor::randn(0.0f32, 1.0, (1, 2, 4, 16), &device).unwrap();
        let k_out = cache.update_k(&k1).unwrap();
        assert_eq!(k_out.dims(), &[1, 2, 4, 16]);

        let k2 = Tensor::randn(0.0f32, 1.0, (1, 2, 3, 16), &device).unwrap();
        let k_out = cache.update_k(&k2).unwrap();
        assert_eq!(k_out.dims(), &[1, 2, 7, 16]); // 4 + 3 = 7
    }

    #[test]
    fn test_kv_cache_reset() {
        let device = Device::Cpu;
        let mut cache = KVCache::new();

        let k = Tensor::randn(0.0f32, 1.0, (1, 2, 4, 16), &device).unwrap();
        cache.update_k(&k).unwrap();
        assert!(cache.k.is_some());

        cache.reset();
        assert!(cache.k.is_none());
        assert!(cache.v.is_none());
    }

    #[test]
    fn test_mlp() {
        let device = Device::Cpu;
        let config = small_config();
        let vb = create_mock_vb(&device);

        let mlp = MLP::new(&config, vb).unwrap();

        // Input: [batch=2, seq=10, hidden=64]
        let input = Tensor::randn(0.0f32, 1.0, (2, 10, 64), &device).unwrap();
        let output = mlp.forward(&input).unwrap();

        assert_eq!(output.dims(), &[2, 10, 64]);
    }

    #[test]
    fn test_attention() {
        let device = Device::Cpu;
        let config = small_config();
        let vb = create_mock_vb(&device);

        let attn = Attention::new(&config, vb).unwrap();

        assert_eq!(attn.num_heads, 4);
        assert_eq!(attn.num_kv_heads, 2);
        assert_eq!(attn.head_dim, 16); // 64 / 4 = 16
    }

    #[test]
    fn test_attention_forward() {
        let device = Device::Cpu;
        let config = small_config();
        let vb = create_mock_vb(&device);

        let attn = Attention::new(&config, vb).unwrap();
        let rope = RoPEType::Standard(RotaryEmbedding::new(16, 512, 10000.0, &device).unwrap());

        // Input: [batch=1, seq=10, hidden=64]
        let input = Tensor::randn(0.0f32, 1.0, (1, 10, 64), &device).unwrap();
        let output = attn.forward(&input, &rope, None, None, 0).unwrap();

        assert_eq!(output.dims(), &[1, 10, 64]);
    }

    #[test]
    fn test_attention_with_cache() {
        let device = Device::Cpu;
        let config = small_config();
        let vb = create_mock_vb(&device);

        let attn = Attention::new(&config, vb).unwrap();
        let rope = RoPEType::Standard(RotaryEmbedding::new(16, 512, 10000.0, &device).unwrap());
        let mut cache = AnyKVCache::Concat(KVCache::new());

        // First forward
        let input1 = Tensor::randn(0.0f32, 1.0, (1, 5, 64), &device).unwrap();
        let _out1 = attn
            .forward(&input1, &rope, None, Some(&mut cache), 0)
            .unwrap();

        // Second forward with cache
        let input2 = Tensor::randn(0.0f32, 1.0, (1, 3, 64), &device).unwrap();
        let out2 = attn
            .forward(&input2, &rope, None, Some(&mut cache), 5)
            .unwrap();

        assert_eq!(out2.dims(), &[1, 3, 64]);
    }

    #[test]
    fn test_decoder_layer() {
        let device = Device::Cpu;
        let config = small_config();
        let vb = create_mock_vb(&device);

        let layer = DecoderLayer::new(&config, vb).unwrap();
        let rope = RoPEType::Standard(RotaryEmbedding::new(16, 512, 10000.0, &device).unwrap());
        let mut cache = AnyKVCache::Concat(KVCache::new());

        let input = Tensor::randn(0.0f32, 1.0, (1, 8, 64), &device).unwrap();
        let output = layer
            .forward(&input, &rope, None, Some(&mut cache), 0)
            .unwrap();

        assert_eq!(output.dims(), &[1, 8, 64]);
    }

    #[test]
    fn test_qwen3_tts_kv_caches_creation() {
        // Test that KV caches can be created for a model
        let kv_caches: Vec<AnyKVCache> =
            (0..2).map(|_| AnyKVCache::Concat(KVCache::new())).collect();
        // Just verify KV caches can be created
        assert_eq!(kv_caches.len(), 2);
    }

    #[test]
    fn test_repeat_kv_no_repeat() {
        let device = Device::Cpu;
        let config = Qwen3TTSConfig {
            num_attention_heads: 4,
            num_key_value_heads: Some(4), // Same as num_heads
            hidden_size: 64,
            ..small_config()
        };
        let vb = create_mock_vb(&device);

        let attn = Attention::new(&config, vb).unwrap();

        let x = Tensor::randn(0.0f32, 1.0, (1, 4, 10, 16), &device).unwrap();
        let repeated = attn.repeat_kv(&x).unwrap();

        // Should be unchanged when n_rep = 1
        assert_eq!(repeated.dims(), x.dims());
    }

    #[test]
    fn test_repeat_kv_with_repeat() {
        let device = Device::Cpu;
        let config = Qwen3TTSConfig {
            num_attention_heads: 8,
            num_key_value_heads: Some(2), // 8/2 = 4x repeat
            hidden_size: 128,
            ..small_config()
        };
        let vb = create_mock_vb(&device);

        let attn = Attention::new(&config, vb).unwrap();

        // [batch=1, kv_heads=2, seq=10, head_dim=16]
        let x = Tensor::randn(0.0f32, 1.0, (1, 2, 10, 16), &device).unwrap();
        let repeated = attn.repeat_kv(&x).unwrap();

        // Should expand to [1, 8, 10, 16]
        assert_eq!(repeated.dims(), &[1, 8, 10, 16]);
    }
}
