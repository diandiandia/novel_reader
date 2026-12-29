//! SnakeBeta Activation Function
//!
//! A modified Snake activation with separate trainable parameters for
//! frequency (alpha) and magnitude (beta).
//!
//! Formula: x + (1/β) * sin²(α * x)
//! where α = exp(alpha_param) and β = exp(beta_param)

use anyhow::Result;
use candle_core::{DType, Module, Tensor};
use candle_nn::VarBuilder;
use rayon::prelude::*;

use super::super::cpu_ops::with_cpu_f32;

/// SnakeBeta activation function
///
/// Reference: "Neural Networks Fail to Learn Periodic Functions and How to Fix It"
/// (<https://arxiv.org/abs/2006.08195>)
pub struct SnakeBeta {
    /// Learned frequency parameter (exponentiated before use)
    alpha: Tensor,
    /// Learned magnitude parameter (exponentiated before use)
    beta: Tensor,
    /// Precomputed `exp(alpha)` for fast CPU forward
    alpha_exp: Vec<f32>,
    /// Precomputed `1 / (exp(beta) + epsilon)` for fast CPU forward
    inv_beta: Vec<f32>,
    /// Small constant to prevent division by zero
    epsilon: f64,
}

impl SnakeBeta {
    fn precompute_cpu(alpha: &Tensor, beta: &Tensor, epsilon: f64) -> (Vec<f32>, Vec<f32>) {
        if !alpha.device().is_cpu() || !beta.device().is_cpu() {
            return (Vec::new(), Vec::new());
        }
        let Ok(a) = alpha.to_dtype(DType::F32).and_then(|t| t.to_vec1::<f32>()) else {
            return (Vec::new(), Vec::new());
        };
        let Ok(b) = beta.to_dtype(DType::F32).and_then(|t| t.to_vec1::<f32>()) else {
            return (Vec::new(), Vec::new());
        };
        let eps = epsilon as f32;
        let alpha_exp: Vec<f32> = a.into_iter().map(|v| v.exp()).collect();
        let inv_beta: Vec<f32> = b.into_iter().map(|v| 1.0f32 / (v.exp() + eps)).collect();
        (alpha_exp, inv_beta)
    }

    /// Create a new SnakeBeta activation.
    ///
    /// # Arguments
    /// * `channels` - Number of channels (alpha and beta have shape `[channels]`)
    /// * `vb` - Variable builder for loading weights
    pub fn new(channels: usize, vb: VarBuilder) -> Result<Self> {
        let alpha = vb.get((channels,), "alpha")?;
        let beta = vb.get((channels,), "beta")?;
        let epsilon = 1e-9;
        let (alpha_exp, inv_beta) = Self::precompute_cpu(&alpha, &beta, epsilon);

        Ok(Self {
            alpha,
            beta,
            alpha_exp,
            inv_beta,
            epsilon,
        })
    }

    /// Create from raw weight tensors.
    ///
    /// Alpha and beta should have shape `[channels]`.
    pub fn from_weights(alpha: Tensor, beta: Tensor) -> Result<Self> {
        let epsilon = 1e-9;
        let (alpha_exp, inv_beta) = Self::precompute_cpu(&alpha, &beta, epsilon);
        Ok(Self {
            alpha,
            beta,
            alpha_exp,
            inv_beta,
            epsilon,
        })
    }

    /// Forward pass.
    ///
    /// Input shape: [batch, channels, seq_len]
    /// Output shape: [batch, channels, seq_len]
    pub fn forward(&self, x: &Tensor) -> Result<Tensor> {
        if x.device().is_cpu()
            && x.dtype() == DType::F32
            && x.is_contiguous()
            && !self.alpha_exp.is_empty()
        {
            if let Ok((batch, channels, seq_len)) = x.dims3() {
                if channels == self.alpha_exp.len() && seq_len > 0 {
                    let mut out_opt: Option<Result<Tensor>> = None;
                    with_cpu_f32(x, |xs| {
                        let mut out = vec![0.0f32; xs.len()];
                        out.par_chunks_mut(seq_len)
                            .enumerate()
                            .for_each(|(bc, dst_row)| {
                                let c = bc % channels;
                                let a = self.alpha_exp[c];
                                let ib = self.inv_beta[c];
                                let src_row = &xs[bc * seq_len..(bc + 1) * seq_len];
                                for i in 0..seq_len {
                                    let v = src_row[i];
                                    let s = (a * v).sin();
                                    dst_row[i] = v + ib * (s * s);
                                }
                            });
                        let _ = batch;
                        out_opt = Some(
                            Tensor::from_vec(out, x.shape().clone(), x.device()).map_err(Into::into),
                        );
                        Ok(())
                    });
                    if let Some(res) = out_opt {
                        return res;
                    }
                }
            }
        }

        // Reshape alpha and beta for broadcasting: [channels] -> [1, channels, 1]
        let alpha = self.alpha.unsqueeze(0)?.unsqueeze(2)?;
        let beta = self.beta.unsqueeze(0)?.unsqueeze(2)?;

        // Exponentiate parameters
        let alpha = alpha.exp()?;
        let beta = beta.exp()?;

        // Compute sin²(alpha * x)
        let scaled_x = x.broadcast_mul(&alpha)?;
        let sin_term = scaled_x.sin()?.sqr()?;

        // Compute 1/(beta + epsilon)
        let inv_beta = (beta + self.epsilon)?.recip()?;

        // x + (1/beta) * sin²(alpha * x)
        let scaled_sin = sin_term.broadcast_mul(&inv_beta)?;
        Ok((x + scaled_sin)?)
    }
}

impl Module for SnakeBeta {
    fn forward(&self, x: &Tensor) -> candle_core::Result<Tensor> {
        SnakeBeta::forward(self, x).map_err(|e| candle_core::Error::Msg(e.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use candle_core::{DType, Device};

    #[test]
    fn test_snake_beta_shape() {
        let device = Device::Cpu;

        // Create alpha and beta with zeros (will exp to 1.0)
        let alpha = Tensor::zeros((64,), DType::F32, &device).unwrap();
        let beta = Tensor::zeros((64,), DType::F32, &device).unwrap();

        let snake = SnakeBeta::from_weights(alpha, beta).unwrap();

        let input = Tensor::randn(0.0f32, 1.0, (2, 64, 100), &device).unwrap();
        let output = snake.forward(&input).unwrap();

        assert_eq!(output.dims(), &[2, 64, 100]);
    }

    #[test]
    fn test_snake_beta_output_range() {
        let device = Device::Cpu;

        // With alpha=beta=0, we get exp(0)=1, so:
        // output = x + sin²(x), which is bounded by x + 1
        let alpha = Tensor::zeros((4,), DType::F32, &device).unwrap();
        let beta = Tensor::zeros((4,), DType::F32, &device).unwrap();

        let snake = SnakeBeta::from_weights(alpha, beta).unwrap();

        // Input in range [-1, 1]
        let input = Tensor::new(&[[[0.0f32, 0.5, -0.5, 1.0]]], &device)
            .unwrap()
            .broadcast_as((1, 4, 4))
            .unwrap();

        let output = snake.forward(&input).unwrap();

        // Output should be >= input (since we're adding a non-negative term)
        let input_sum: f32 = input.sum_all().unwrap().to_scalar().unwrap();
        let output_sum: f32 = output.sum_all().unwrap().to_scalar().unwrap();

        // sin²(x) is always >= 0, so output >= input
        assert!(output_sum >= input_sum - 0.01);
    }

    #[test]
    fn test_snake_beta_trainable_params() {
        let device = Device::Cpu;

        // Test that different alpha/beta give different outputs
        let alpha1 = Tensor::zeros((4,), DType::F32, &device).unwrap();
        let beta1 = Tensor::zeros((4,), DType::F32, &device).unwrap();

        let alpha2 = Tensor::ones((4,), DType::F32, &device).unwrap();
        let beta2 = Tensor::ones((4,), DType::F32, &device).unwrap();

        let snake1 = SnakeBeta::from_weights(alpha1, beta1).unwrap();
        let snake2 = SnakeBeta::from_weights(alpha2, beta2).unwrap();

        let input = Tensor::randn(0.0f32, 1.0, (1, 4, 10), &device).unwrap();

        let out1 = snake1.forward(&input).unwrap();
        let out2 = snake2.forward(&input).unwrap();

        // Outputs should differ
        let diff: f32 = (&out1 - &out2)
            .unwrap()
            .abs()
            .unwrap()
            .sum_all()
            .unwrap()
            .to_scalar()
            .unwrap();

        assert!(diff > 0.0);
    }
}
