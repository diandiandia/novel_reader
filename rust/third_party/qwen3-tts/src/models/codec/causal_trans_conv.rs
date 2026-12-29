//! Causal Transposed 1D Convolution
//!
//! A ConvTranspose1d that maintains causality by trimming output.
//! Used for upsampling in the audio decoder.
//!
//! Matches the official Qwen3-TTS implementation which trims ceil(pad) from
//! both left and right sides, where pad = kernel_size - stride.

use anyhow::Result;
use candle_core::{DType, Module, Tensor};
use candle_nn::{conv_transpose1d, ConvTranspose1d, ConvTranspose1dConfig, VarBuilder};
use rayon::prelude::*;

use super::super::cpu_ops::with_cpu_f32;

/// Pre-packed CPU fast path for `CausalTransConv1d` when `kernel_size % stride == 0`
/// and `right_trim == kernel_size - stride` (exact `l_in * stride` causal upsampling).
/// Eliminates Candle's large `Col2Im1D` scatter buffer and output trimming copy.
struct CpuTransConvFastPath {
    in_ch: usize,
    out_ch: usize,
    stride: usize,
    /// `phase_weights[q]` has shape `[out_ch * stride, in_ch]` row-major, where
    /// row `oc * stride + r`, col `ic` holds `weight[ic, oc, q * stride + r]`.
    phase_weights: Vec<Vec<f32>>,
    bias: Option<Vec<f32>>,
}

fn build_cpu_trans_conv_fast(
    weight: &Tensor,
    bias: Option<&Tensor>,
    stride: usize,
    right_trim: usize,
) -> Option<CpuTransConvFastPath> {
    if !weight.device().is_cpu() || weight.dtype() != DType::F32 || stride == 0 {
        return None;
    }
    let (in_ch, out_ch, k) = weight.dims3().ok()?;
    if k < stride || k % stride != 0 || right_trim != k - stride {
        return None;
    }
    let w_data = weight.contiguous().ok()?.flatten_all().ok()?.to_vec1::<f32>().ok()?;
    let b_data = match bias {
        Some(b) => {
            if !b.device().is_cpu() || b.dtype() != DType::F32 {
                return None;
            }
            Some(b.contiguous().ok()?.flatten_all().ok()?.to_vec1::<f32>().ok()?)
        }
        None => None,
    };

    let n_phases = k / stride;
    let m = out_ch * stride;
    let mut phase_weights = Vec::with_capacity(n_phases);
    for q in 0..n_phases {
        let mut mat = vec![0.0f32; m * in_ch];
        for oc in 0..out_ch {
            for r in 0..stride {
                let j = q * stride + r;
                let dst_row = (oc * stride + r) * in_ch;
                for ic in 0..in_ch {
                    mat[dst_row + ic] = w_data[(ic * out_ch + oc) * k + j];
                }
            }
        }
        phase_weights.push(mat);
    }

    Some(CpuTransConvFastPath {
        in_ch,
        out_ch,
        stride,
        phase_weights,
        bias: b_data,
    })
}

/// Causal Transposed 1D Convolution
///
/// Applies ConvTranspose1d and trims the output to match the official model.
/// The trim amount is `ceil(kernel_size - stride)` from both left and right.
///
/// Note: This produces output shorter than `input * stride` when kernel > stride.
/// This matches the official Qwen3-TTS tokenizer behavior.
pub struct CausalTransConv1d {
    conv: ConvTranspose1d,
    /// Number of samples to trim from the right of output
    right_trim: usize,
    cpu_fast: Option<CpuTransConvFastPath>,
}

impl CausalTransConv1d {
    /// Create a new causal transposed conv1d layer.
    ///
    /// # Arguments
    /// * `in_channels` - Number of input channels
    /// * `out_channels` - Number of output channels
    /// * `kernel_size` - Size of the convolving kernel
    /// * `stride` - Stride of the convolution (upsampling factor)
    /// * `vb` - Variable builder for loading weights
    pub fn new(
        in_channels: usize,
        out_channels: usize,
        kernel_size: usize,
        stride: usize,
        vb: VarBuilder,
    ) -> Result<Self> {
        let config = ConvTranspose1dConfig {
            padding: 0,
            output_padding: 0,
            stride,
            dilation: 1,
            groups: 1,
        };

        let conv = conv_transpose1d(in_channels, out_channels, kernel_size, config, vb)?;

        // Match official Qwen3-TTS/Mimi implementation:
        // Only trim from the right side for exact input * stride output
        // This maintains causality while preserving length
        let right_trim = kernel_size.saturating_sub(stride);
        let cpu_fast = build_cpu_trans_conv_fast(conv.weight(), conv.bias(), stride, right_trim);

        Ok(Self {
            conv,
            right_trim,
            cpu_fast,
        })
    }

    /// Create from raw weight and bias tensors.
    ///
    /// Weight should have shape [in_channels, out_channels, kernel_size].
    pub fn from_weights(weight: Tensor, bias: Option<Tensor>, stride: usize) -> Result<Self> {
        let kernel_size = weight.dim(2)?;

        let config = ConvTranspose1dConfig {
            padding: 0,
            output_padding: 0,
            stride,
            dilation: 1,
            groups: 1,
        };

        let right_trim = kernel_size.saturating_sub(stride);
        let cpu_fast = build_cpu_trans_conv_fast(&weight, bias.as_ref(), stride, right_trim);
        let conv = ConvTranspose1d::new(weight, bias, config);

        // Match official Qwen3-TTS/Mimi implementation:
        // Only trim from the right side for exact input * stride output
        // This maintains causality while preserving length
        Ok(Self {
            conv,
            right_trim,
            cpu_fast,
        })
    }

    /// Forward pass with causal output trimming.
    ///
    /// Input shape: [batch, in_channels, seq_len]
    /// Output shape: [batch, out_channels, seq_len * stride]
    pub fn forward(&self, x: &Tensor) -> Result<Tensor> {
        if let Some(fast) = &self.cpu_fast {
            if x.device().is_cpu() && x.dtype() == DType::F32 && x.is_contiguous() {
                if let Ok((1, in_ch_x, l_in)) = x.dims3() {
                    if in_ch_x == fast.in_ch && l_in > 0 {
                        let mut out_opt: Option<Result<Tensor>> = None;
                        with_cpu_f32(x, |xs| {
                            let m = fast.out_ch * fast.stride;
                            let l_out = l_in * fast.stride;
                            let mut buf = vec![0.0f32; m * l_in];
                            let num_threads = rayon::current_num_threads();
                            let parallelism = if num_threads > 1 {
                                gemm::Parallelism::Rayon(num_threads)
                            } else {
                                gemm::Parallelism::None
                            };
                            let tile_len =
                                (512 * 1024 / m.max(1)).clamp(256, 4096).min(l_in);
                            let mut t0 = 0usize;
                            while t0 < l_in {
                                let t1 = (t0 + tile_len).min(l_in);
                                if let Some(b) = &fast.bias {
                                    for oc in 0..fast.out_ch {
                                        let bv = b[oc];
                                        for r in 0..fast.stride {
                                            let row_off = (oc * fast.stride + r) * l_in;
                                            buf[row_off + t0..row_off + t1].fill(bv);
                                        }
                                    }
                                }
                                for (q, w_mat) in fast.phase_weights.iter().enumerate() {
                                    let out_lo = t0.max(q);
                                    if out_lo >= t1 {
                                        continue;
                                    }
                                    let len = t1 - out_lo;
                                    let in_lo = out_lo - q;
                                    let is_first_overwrite = fast.bias.is_none() && q == 0;
                                    let alpha = if is_first_overwrite { 0.0f32 } else { 1.0f32 };
                                    let read_dst = !is_first_overwrite;
                                    unsafe {
                                        gemm::gemm(
                                            m,
                                            len,
                                            fast.in_ch,
                                            buf.as_mut_ptr().add(out_lo),
                                            1,
                                            l_in as isize,
                                            read_dst,
                                            w_mat.as_ptr(),
                                            1,
                                            fast.in_ch as isize,
                                            xs.as_ptr().add(in_lo),
                                            1,
                                            l_in as isize,
                                            alpha,
                                            1.0f32,
                                            false,
                                            false,
                                            false,
                                            parallelism,
                                        );
                                    }
                                }
                                t0 = t1;
                            }
                            let mut out = vec![0.0f32; fast.out_ch * l_out];
                            let stride = fast.stride;
                            out.par_chunks_mut(l_out)
                                .enumerate()
                                .for_each(|(oc, dst_row)| {
                                    let phase_base = oc * stride * l_in;
                                    for r in 0..stride {
                                        let src_row = &buf[phase_base + r * l_in..phase_base + (r + 1) * l_in];
                                        for m_idx in 0..l_in {
                                            dst_row[m_idx * stride + r] = src_row[m_idx];
                                        }
                                    }
                                });
                            out_opt = Some(
                                Tensor::from_vec(out, (1, fast.out_ch, l_out), x.device())
                                    .map_err(Into::into),
                            );
                            Ok(())
                        });
                        if let Some(res) = out_opt {
                            return res;
                        }
                    }
                }
            }
        }
        // Apply transposed convolution
        let out = self.conv.forward(x)?;

        // Trim output for causality
        let out_len = out.dim(2)?;
        if self.right_trim > 0 {
            let end = out_len.saturating_sub(self.right_trim);
            Ok(out.narrow(2, 0, end)?)
        } else {
            Ok(out)
        }
    }

    /// Get the stride (upsampling factor)
    pub fn stride(&self) -> usize {
        self.conv.config().stride
    }
}

impl Module for CausalTransConv1d {
    fn forward(&self, x: &Tensor) -> candle_core::Result<Tensor> {
        CausalTransConv1d::forward(self, x).map_err(|e| candle_core::Error::Msg(e.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use candle_core::{DType, Device};

    #[test]
    fn test_causal_trans_conv_shape() {
        let device = Device::Cpu;

        // Create random weights: [in_channels, out_channels, kernel_size]
        // Note: ConvTranspose1d weight is [in, out, kernel], not [out, in, kernel]
        // kernel=4, stride=2
        let weight = Tensor::randn(0.0f32, 0.1, (64, 32, 4), &device).unwrap();
        let bias = Tensor::randn(0.0f32, 0.1, (32,), &device).unwrap();

        let conv = CausalTransConv1d::from_weights(weight, Some(bias), 2).unwrap();

        // Official behavior: trim only from right side
        assert_eq!(conv.right_trim, 2);

        // Input: [batch=1, channels=64, seq=10]
        let input = Tensor::randn(0.0f32, 1.0, (1, 64, 10), &device).unwrap();
        let output = conv.forward(&input).unwrap();

        // Output: raw = (10-1)*2 + 4 = 22, trim 2 from right -> 20 = 10 * 2
        // This gives exact input * stride upsampling
        assert_eq!(output.dims(), &[1, 32, 20]);
    }

    #[test]
    fn test_causal_trans_conv_stride_equals_kernel() {
        // When stride == kernel_size, no trimming needed
        let device = Device::Cpu;

        let weight = Tensor::randn(0.0f32, 0.1, (32, 32, 2), &device).unwrap();
        let bias = Tensor::zeros((32,), DType::F32, &device).unwrap();

        let conv = CausalTransConv1d::from_weights(weight, Some(bias), 2).unwrap();
        // No trimming needed when kernel == stride
        assert_eq!(conv.right_trim, 0);

        let input = Tensor::randn(0.0f32, 1.0, (1, 32, 5), &device).unwrap();
        let output = conv.forward(&input).unwrap();

        // 5 * 2 = 10 (exact upsampling when kernel == stride)
        assert_eq!(output.dims(), &[1, 32, 10]);
    }

    #[test]
    fn test_causal_trans_conv_various_strides() {
        // Test with kernel = 2 * stride (typical decoder block configuration)
        let device = Device::Cpu;

        // (kernel, stride) -> expected output for input_len=4
        // Official formula: output = input * stride (exact upsampling with right-only trim)
        let test_cases = [
            (16, 8, 32), // 4*8 = 32
            (10, 5, 20), // 4*5 = 20
            (8, 4, 16),  // 4*4 = 16
            (6, 3, 12),  // 4*3 = 12
        ];

        for (kernel_size, stride, expected_len) in test_cases {
            let weight = Tensor::randn(0.0f32, 0.1, (16, 8, kernel_size), &device).unwrap();
            let bias = Tensor::zeros((8,), DType::F32, &device).unwrap();

            let conv = CausalTransConv1d::from_weights(weight, Some(bias), stride).unwrap();

            // Verify trimming: only trim from right side
            let expected_right_trim = kernel_size - stride;
            assert_eq!(conv.right_trim, expected_right_trim);

            let input = Tensor::randn(0.0f32, 1.0, (1, 16, 4), &device).unwrap();
            let output = conv.forward(&input).unwrap();

            assert_eq!(
                output.dims(),
                &[1, 8, expected_len],
                "Failed for kernel={}, stride={}",
                kernel_size,
                stride
            );
        }
    }

    #[test]
    fn test_cpu_fast_matches_candle_reference() {
        let device = Device::Cpu;
        for (in_ch, out_ch, k, stride, l_in, with_bias) in [
            (16, 8, 16, 8, 25, true),
            (16, 8, 10, 5, 300, false),
            (12, 6, 8, 4, 280, true),
            (8, 4, 6, 3, 270, true),
            (8, 8, 4, 2, 1, true), // l_in == 1 edge case
        ] {
            let weight = Tensor::randn(0.0f32, 0.25, (in_ch, out_ch, k), &device).unwrap();
            let bias = if with_bias {
                Some(Tensor::randn(0.0f32, 0.25, (out_ch,), &device).unwrap())
            } else {
                None
            };
            let fast = CausalTransConv1d::from_weights(weight, bias, stride).unwrap();
            assert!(fast.cpu_fast.is_some());

            let x = Tensor::randn(0.0f32, 1.0, (1, in_ch, l_in), &device).unwrap();
            let got = fast.forward(&x).unwrap();
            let raw = fast.conv.forward(&x).unwrap();
            let end = raw.dim(2).unwrap().saturating_sub(fast.right_trim);
            let ref_out = raw.narrow(2, 0, end).unwrap();
            let max_diff: f32 = (&got - &ref_out)
                .unwrap()
                .abs()
                .unwrap()
                .max_all()
                .unwrap()
                .to_scalar()
                .unwrap();
            assert!(
                max_diff < 1e-4,
                "trans conv mismatch (in={in_ch} out={out_ch} k={k} s={stride} l={l_in} b={with_bias}): {max_diff}"
            );
        }
    }
}
