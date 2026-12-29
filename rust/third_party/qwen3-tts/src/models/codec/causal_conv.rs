//! Causal 1D Convolution
//!
//! A Conv1d that only looks at past context by padding on the left.
//! This ensures the output at position t depends only on inputs at positions <= t.

use anyhow::Result;
use candle_core::{DType, Module, Tensor};
use candle_nn::{conv1d, Conv1d, Conv1dConfig, VarBuilder};
use rayon::prelude::*;

use super::super::cpu_ops::with_cpu_f32;

enum CpuConvFastPath {
    /// Zero-im2col, time-tiled multi-tap GEMM accumulation for `groups == 1, k > 1`.
    Standard {
        out_ch: usize,
        in_ch: usize,
        k: usize,
        dilation: usize,
        /// `tap_weights[j]` has shape `[out_ch, in_ch]` row-major.
        tap_weights: Vec<Vec<f32>>,
        bias: Option<Vec<f32>>,
    },
    /// Rayon-parallel depthwise convolution for `groups == in_ch == out_ch, k > 1`.
    Depthwise {
        channels: usize,
        k: usize,
        dilation: usize,
        /// Shape `[channels, k]` row-major.
        weights: Vec<f32>,
        bias: Option<Vec<f32>>,
    },
}

fn build_cpu_conv_fast(
    weight: &Tensor,
    bias: Option<&Tensor>,
    dilation: usize,
    groups: usize,
) -> Option<CpuConvFastPath> {
    if !weight.device().is_cpu() || weight.dtype() != DType::F32 {
        return None;
    }
    let (out_ch, in_ch_per_g, k) = weight.dims3().ok()?;
    if k <= 1 {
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

    if groups == 1 {
        let in_ch = in_ch_per_g;
        let mut tap_weights = Vec::with_capacity(k);
        for j in 0..k {
            let mut mat = Vec::with_capacity(out_ch * in_ch);
            for oc in 0..out_ch {
                let oc_base = oc * in_ch * k;
                for ic in 0..in_ch {
                    mat.push(w_data[oc_base + ic * k + j]);
                }
            }
            tap_weights.push(mat);
        }
        return Some(CpuConvFastPath::Standard {
            out_ch,
            in_ch,
            k,
            dilation,
            tap_weights,
            bias: b_data,
        });
    }

    if groups == out_ch && in_ch_per_g == 1 {
        return Some(CpuConvFastPath::Depthwise {
            channels: out_ch,
            k,
            dilation,
            weights: w_data,
            bias: b_data,
        });
    }

    None
}

/// Causal 1D Convolution
///
/// Pads the input on the left side to ensure causality.
/// The padding amount is `dilation * (kernel_size - 1)`.
pub struct CausalConv1d {
    conv: Conv1d,
    /// Left padding to add before convolution
    causal_padding: usize,
    /// Pre-squeezed [out_ch, in_ch] weight for pointwise (k=1, groups=1) fast path
    pointwise_w: Option<Tensor>,
    pointwise_b: Option<Tensor>,
    /// Pre-packed fast CPU path (zero-im2col GEMM for standard conv, rayon for depthwise)
    cpu_fast: Option<CpuConvFastPath>,
}

impl CausalConv1d {
    /// Create a new causal conv1d layer.
    ///
    /// # Arguments
    /// * `in_channels` - Number of input channels
    /// * `out_channels` - Number of output channels
    /// * `kernel_size` - Size of the convolving kernel
    /// * `dilation` - Spacing between kernel elements (default 1)
    /// * `vb` - Variable builder for loading weights
    pub fn new(
        in_channels: usize,
        out_channels: usize,
        kernel_size: usize,
        dilation: usize,
        vb: VarBuilder,
    ) -> Result<Self> {
        // Conv with no padding - we'll handle padding manually
        let config = Conv1dConfig {
            padding: 0,
            stride: 1,
            dilation,
            groups: 1,
            ..Default::default()
        };

        let conv = conv1d(in_channels, out_channels, kernel_size, config, vb)?;
        let causal_padding = dilation * (kernel_size - 1);
        let pointwise_w = if kernel_size == 1 && dilation == 1 {
            Some(conv.weight().squeeze(2)?)
        } else {
            None
        };
        let pointwise_b = if pointwise_w.is_some() {
            conv.bias().map(|b| b.unsqueeze(1)).transpose()?
        } else {
            None
        };
        let cpu_fast = build_cpu_conv_fast(conv.weight(), conv.bias(), dilation, 1);

        Ok(Self {
            conv,
            causal_padding,
            pointwise_w,
            pointwise_b,
            cpu_fast,
        })
    }

    /// Create from raw weight and bias tensors.
    ///
    /// Weight should have shape [out_channels, in_channels, kernel_size].
    pub fn from_weights(weight: Tensor, bias: Option<Tensor>, dilation: usize) -> Result<Self> {
        Self::from_weights_grouped(weight, bias, dilation, 1)
    }

    /// Create from raw weight and bias tensors with grouped convolution.
    ///
    /// Weight should have shape [out_channels, in_channels/groups, kernel_size].
    /// For depthwise conv, groups = in_channels = out_channels.
    pub fn from_weights_grouped(
        weight: Tensor,
        bias: Option<Tensor>,
        dilation: usize,
        groups: usize,
    ) -> Result<Self> {
        let kernel_size = weight.dim(2)?;
        let causal_padding = dilation * (kernel_size - 1);

        let config = Conv1dConfig {
            padding: 0,
            stride: 1,
            dilation,
            groups,
            ..Default::default()
        };

        let pointwise_w = if kernel_size == 1 && dilation == 1 && groups == 1 {
            Some(weight.squeeze(2)?)
        } else {
            None
        };
        let pointwise_b = if pointwise_w.is_some() {
            bias.as_ref().map(|b| b.unsqueeze(1)).transpose()?
        } else {
            None
        };
        let cpu_fast = build_cpu_conv_fast(&weight, bias.as_ref(), dilation, groups);

        let conv = Conv1d::new(weight, bias, config);

        Ok(Self {
            conv,
            causal_padding,
            pointwise_w,
            pointwise_b,
            cpu_fast,
        })
    }

    /// Forward pass with causal (left-only) padding.
    ///
    /// Input shape: [batch, in_channels, seq_len]
    /// Output shape: [batch, out_channels, seq_len]
    pub fn forward(&self, x: &Tensor) -> Result<Tensor> {
        if let Some(w) = &self.pointwise_w {
            if let Ok((1, in_ch, seq_len)) = x.dims3() {
                let x_2d = x.reshape((in_ch, seq_len))?;
                let out_2d = w.matmul(&x_2d)?;
                let out_2d = match &self.pointwise_b {
                    Some(b) => out_2d.broadcast_add(b)?,
                    None => out_2d,
                };
                return Ok(out_2d.unsqueeze(0)?);
            }
        }
        if let Some(fast) = &self.cpu_fast {
            if x.device().is_cpu() && x.dtype() == DType::F32 && x.is_contiguous() {
                if let Ok((1, in_ch_x, seq_len)) = x.dims3() {
                    if seq_len > 0 {
                        let mut out_opt: Option<Result<Tensor>> = None;
                        with_cpu_f32(x, |xs| {
                            let res = match fast {
                                CpuConvFastPath::Standard {
                                    out_ch,
                                    in_ch,
                                    k,
                                    dilation,
                                    tap_weights,
                                    bias,
                                } if in_ch_x == *in_ch => {
                                    let mut out = vec![0.0f32; out_ch * seq_len];
                                    let num_threads = rayon::current_num_threads();
                                    let parallelism = if num_threads > 1 {
                                        gemm::Parallelism::Rayon(num_threads)
                                    } else {
                                        gemm::Parallelism::None
                                    };
                                    // Keep active output tile hot in L2/L3 cache across all taps
                                    let tile_len =
                                        (512 * 1024 / (*out_ch).max(1)).clamp(256, 4096).min(seq_len);
                                    let mut t0 = 0usize;
                                    while t0 < seq_len {
                                        let t1 = (t0 + tile_len).min(seq_len);
                                        if let Some(b) = bias {
                                            for oc in 0..*out_ch {
                                                let row_off = oc * seq_len;
                                                out[row_off + t0..row_off + t1].fill(b[oc]);
                                            }
                                        }
                                        // Reverse order starts at j = k - 1 (shift == 0), covering full [t0, t1)
                                        for j in (0..*k).rev() {
                                            let shift = dilation * (k - 1 - j);
                                            let out_lo = t0.max(shift);
                                            if out_lo >= t1 {
                                                continue;
                                            }
                                            let len = t1 - out_lo;
                                            let in_lo = out_lo - shift;
                                            let is_first_overwrite = bias.is_none() && j == *k - 1;
                                            let alpha = if is_first_overwrite { 0.0f32 } else { 1.0f32 };
                                            let read_dst = !is_first_overwrite;
                                            let w_mat = &tap_weights[j];
                                            unsafe {
                                                gemm::gemm(
                                                    *out_ch,
                                                    len,
                                                    *in_ch,
                                                    out.as_mut_ptr().add(out_lo),
                                                    1,
                                                    seq_len as isize,
                                                    read_dst,
                                                    w_mat.as_ptr(),
                                                    1,
                                                    *in_ch as isize,
                                                    xs.as_ptr().add(in_lo),
                                                    1,
                                                    seq_len as isize,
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
                                    Tensor::from_vec(out, (1, *out_ch, seq_len), x.device())
                                        .map_err(Into::into)
                                }
                                CpuConvFastPath::Depthwise {
                                    channels,
                                    k,
                                    dilation,
                                    weights,
                                    bias,
                                } if in_ch_x == *channels => {
                                    let mut out = vec![0.0f32; channels * seq_len];
                                    let k_val = *k;
                                    let d_val = *dilation;
                                    let b_ref = bias.as_deref();
                                    out.par_chunks_mut(seq_len)
                                        .enumerate()
                                        .for_each(|(c, dst_row)| {
                                            let src_row = &xs[c * seq_len..(c + 1) * seq_len];
                                            let w_c = &weights[c * k_val..(c + 1) * k_val];
                                            let b_c = b_ref.map(|b| b[c]).unwrap_or(0.0f32);
                                            dst_row.fill(b_c);
                                            for j in 0..k_val {
                                                let shift = d_val * (k_val - 1 - j);
                                                if shift >= seq_len {
                                                    continue;
                                                }
                                                let wj = w_c[j];
                                                let dst = &mut dst_row[shift..seq_len];
                                                let src = &src_row[..seq_len - shift];
                                                for i in 0..dst.len() {
                                                    dst[i] += wj * src[i];
                                                }
                                            }
                                        });
                                    Tensor::from_vec(out, (1, *channels, seq_len), x.device())
                                        .map_err(Into::into)
                                }
                                _ => {
                                    let x_padded = if self.causal_padding > 0 {
                                        x.pad_with_zeros(2, self.causal_padding, 0)?
                                    } else {
                                        x.clone()
                                    };
                                    Ok(self.conv.forward(&x_padded)?)
                                }
                            };
                            out_opt = Some(res);
                            Ok(())
                        });
                        if let Some(res) = out_opt {
                            return res;
                        }
                    }
                }
            }
        }
        // Pad only on the left side for causality
        let x_padded = if self.causal_padding > 0 {
            x.pad_with_zeros(2, self.causal_padding, 0)?
        } else {
            x.clone()
        };

        Ok(self.conv.forward(&x_padded)?)
    }
}

impl Module for CausalConv1d {
    fn forward(&self, x: &Tensor) -> candle_core::Result<Tensor> {
        CausalConv1d::forward(self, x).map_err(|e| candle_core::Error::Msg(e.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use candle_core::{DType, Device};
    use candle_nn::VarMap;

    fn create_mock_vb(device: &Device) -> VarBuilder<'static> {
        let varmap = VarMap::new();
        VarBuilder::from_varmap(&varmap, DType::F32, device)
    }

    #[test]
    fn test_causal_conv_construction() {
        let device = Device::Cpu;
        let vb = create_mock_vb(&device);
        let conv = CausalConv1d::new(64, 128, 3, 1, vb).unwrap();
        assert_eq!(conv.causal_padding, 2); // dilation * (kernel_size - 1) = 1 * (3 - 1) = 2
    }

    #[test]
    fn test_causal_conv_dilation() {
        let device = Device::Cpu;
        let vb = create_mock_vb(&device);
        let conv = CausalConv1d::new(32, 32, 3, 5, vb).unwrap();
        // dilation=5, kernel_size=3 -> padding = 5 * (3 - 1) = 10
        assert_eq!(conv.causal_padding, 10);
    }

    #[test]
    fn test_causal_conv_forward_shape() {
        let device = Device::Cpu;
        let vb = create_mock_vb(&device);
        let conv = CausalConv1d::new(4, 8, 3, 1, vb).unwrap();

        // Input: [batch=1, channels=4, seq=10]
        let input = Tensor::randn(0.0f32, 1.0, (1, 4, 10), &device).unwrap();
        let output = conv.forward(&input).unwrap();

        // Output should preserve sequence length due to causal padding
        assert_eq!(output.dims(), &[1, 8, 10]);
    }

    #[test]
    fn test_causal_conv_preserves_length() {
        // Test that causal convolution preserves sequence length for various configs
        let device = Device::Cpu;

        for (kernel_size, dilation) in [(3, 1), (5, 1), (3, 2), (7, 3)] {
            let vb = create_mock_vb(&device);
            let conv = CausalConv1d::new(4, 8, kernel_size, dilation, vb).unwrap();

            let input = Tensor::randn(0.0f32, 1.0, (2, 4, 15), &device).unwrap();
            let output = conv.forward(&input).unwrap();

            assert_eq!(
                output.dims(),
                &[2, 8, 15],
                "Failed for kernel_size={}, dilation={}",
                kernel_size,
                dilation
            );
        }
    }

    #[test]
    fn test_causal_conv_from_weights() {
        let device = Device::Cpu;

        // Create random weights: [out_channels, in_channels, kernel_size]
        let weight = Tensor::randn(0.0f32, 1.0, (8, 4, 3), &device).unwrap();
        let bias = Tensor::randn(0.0f32, 1.0, (8,), &device).unwrap();

        let conv = CausalConv1d::from_weights(weight, Some(bias), 1).unwrap();

        let input = Tensor::randn(0.0f32, 1.0, (1, 4, 10), &device).unwrap();
        let output = conv.forward(&input).unwrap();

        assert_eq!(output.dims(), &[1, 8, 10]);
    }

    #[test]
    fn test_causal_conv_causality() {
        // Verify that output at position t doesn't depend on input at position t+1
        // We do this by checking that modifying future input doesn't change past output
        let device = Device::Cpu;

        let weight = Tensor::randn(0.0f32, 1.0, (4, 4, 3), &device).unwrap();
        let bias = Tensor::zeros((4,), DType::F32, &device).unwrap();
        let conv = CausalConv1d::from_weights(weight, Some(bias), 1).unwrap();

        // Input 1: [1, 4, 5] with some values
        let input1 = Tensor::randn(0.0f32, 1.0, (1, 4, 5), &device).unwrap();
        let output1 = conv.forward(&input1).unwrap();

        // Input 2: same as input1 but with different values at the last position (index 4)
        // Shape is [batch, channels, seq] = [1, 4, 5]
        // Candle uses row-major order, so we need to modify position 4 for each channel
        // Flattened order: [c0p0, c0p1, c0p2, c0p3, c0p4, c1p0, c1p1, ...]
        let input2_data: Vec<f32> = input1.flatten_all().unwrap().to_vec1().unwrap();
        let mut input2_data_modified = input2_data.clone();
        let seq_len = 5;
        // Modify position 4 (index 4) for each channel
        for c in 0..4 {
            input2_data_modified[c * seq_len + 4] += 100.0;
        }
        let input2 = Tensor::from_vec(input2_data_modified, (1, 4, 5), &device).unwrap();
        let output2 = conv.forward(&input2).unwrap();

        // Outputs at positions 0-3 should be identical (position 4 can differ)
        let out1_first4 = output1.narrow(2, 0, 4).unwrap();
        let out2_first4 = output2.narrow(2, 0, 4).unwrap();

        let diff: f32 = (&out1_first4 - &out2_first4)
            .unwrap()
            .abs()
            .unwrap()
            .sum_all()
            .unwrap()
            .to_scalar()
            .unwrap();

        assert!(
            diff < 1e-6,
            "Causal property violated: modifying future input changed past output, diff={}",
            diff
        );
    }

    #[test]
    fn test_cpu_fast_matches_candle_reference() {
        let device = Device::Cpu;
        for (in_ch, out_ch, k, dilation, seq, with_bias) in [
            (8, 12, 7, 1, 300, true),
            (8, 8, 7, 3, 300, false),
            (16, 16, 7, 9, 550, true),
            (8, 12, 3, 1, 17, true),
            (8, 8, 7, 9, 10, true), // seq < causal_padding edge case
        ] {
            let weight = Tensor::randn(0.0f32, 0.25, (out_ch, in_ch, k), &device).unwrap();
            let bias = if with_bias {
                Some(Tensor::randn(0.0f32, 0.25, (out_ch,), &device).unwrap())
            } else {
                None
            };
            let fast_conv = CausalConv1d::from_weights(weight.clone(), bias.clone(), dilation).unwrap();
            assert!(fast_conv.cpu_fast.is_some());

            let x = Tensor::randn(0.0f32, 1.0, (1, in_ch, seq), &device).unwrap();
            let got = fast_conv.forward(&x).unwrap();
            let pad = dilation * (k - 1);
            let x_padded = x.pad_with_zeros(2, pad, 0).unwrap();
            let ref_out = fast_conv.conv.forward(&x_padded).unwrap();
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
                "standard conv mismatch (in={in_ch} out={out_ch} k={k} d={dilation} seq={seq} b={with_bias}): {max_diff}"
            );
        }

        // Depthwise parity
        let dim = 32;
        let k = 7;
        let weight = Tensor::randn(0.0f32, 0.25, (dim, 1, k), &device).unwrap();
        let bias = Tensor::randn(0.0f32, 0.25, (dim,), &device).unwrap();
        let dw_conv = CausalConv1d::from_weights_grouped(weight, Some(bias), 1, dim).unwrap();
        assert!(dw_conv.cpu_fast.is_some());
        let x = Tensor::randn(0.0f32, 1.0, (1, dim, 129), &device).unwrap();
        let got = dw_conv.forward(&x).unwrap();
        let x_padded = x.pad_with_zeros(2, k - 1, 0).unwrap();
        let ref_out = dw_conv.conv.forward(&x_padded).unwrap();
        let max_diff: f32 = (&got - &ref_out)
            .unwrap()
            .abs()
            .unwrap()
            .max_all()
            .unwrap()
            .to_scalar()
            .unwrap();
        assert!(max_diff < 1e-4, "depthwise conv mismatch: {max_diff}");
    }
}
