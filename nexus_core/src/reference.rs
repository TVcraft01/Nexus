//! The tiny deterministic reference model, ported from
//! `lib/split/reference_model.dart`.
//!
//! The PC stage only needs the suffix half: two layers, the output projection
//! and greedy sampling. The weights are generated from the same seed and
//! rounded to 32-bit floats at the same steps, so the sampled token ids match
//! the Dart engine exactly.

use std::sync::OnceLock;

use sha2::{Digest, Sha256};

pub const REF_VOCAB: [&str; 24] = [
    "<eos>", "<unk>", "the", "nexus", "split", "lab", "runs", "on", "two", "devices", "a", "tiny",
    "model", "phone", "pc", "hello", "world", "fast", "slow", "test", "one", "token", "at", "time",
];
pub const REF_EOS_TOKEN: i64 = 0;
pub const REF_UNK_TOKEN: i64 = 1;
pub const REF_VOCAB_SIZE: usize = 24;
pub const REF_DIM: usize = 16;
pub const REF_PREFIX_LAYERS: usize = 2;
pub const REF_SUFFIX_LAYERS: usize = 2;
pub const REF_TOTAL_LAYERS: usize = 4;
pub const REF_LAYER_CUT: usize = 2;
pub const REF_MAX_TOKENS: usize = 6;
pub const REF_DEFAULT_PROMPT: &str = "the nexus split lab runs on two devices";

struct Lcg {
    state: u32,
}

impl Lcg {
    fn next(&mut self) -> f64 {
        self.state = self
            .state
            .wrapping_mul(1_664_525)
            .wrapping_add(1_013_904_223);
        (self.state as f64 / 0xffff_ffffu32 as f64) * 2.0 - 1.0
    }

    fn vector(&mut self, length: usize, scale: f64) -> Vec<f32> {
        let mut out = Vec::with_capacity(length);
        for _ in 0..length {
            out.push((self.next() * scale) as f32);
        }
        out
    }
}

#[derive(Debug)]
pub struct ReferenceWeights {
    pub embedding: Vec<f32>,
    pub prefix_weights: Vec<Vec<f32>>,
    pub prefix_biases: Vec<Vec<f32>>,
    pub suffix_weights: Vec<Vec<f32>>,
    pub suffix_biases: Vec<Vec<f32>>,
    pub output_weights: Vec<f32>,
    pub output_bias: Vec<f32>,
}

impl ReferenceWeights {
    fn build() -> Self {
        let mut rng = Lcg { state: 0x5eed_1234 };
        let embedding = rng.vector(REF_VOCAB_SIZE * REF_DIM, 0.6);
        let mut prefix_weights = Vec::new();
        let mut prefix_biases = Vec::new();
        let mut suffix_weights = Vec::new();
        let mut suffix_biases = Vec::new();
        for layer in 0..REF_TOTAL_LAYERS {
            let w = rng.vector(REF_DIM * REF_DIM, 0.28);
            let b = rng.vector(REF_DIM, 0.1);
            if layer < REF_LAYER_CUT {
                prefix_weights.push(w);
                prefix_biases.push(b);
            } else {
                suffix_weights.push(w);
                suffix_biases.push(b);
            }
        }
        let output_weights = rng.vector(REF_VOCAB_SIZE * REF_DIM, 0.5);
        let mut output_bias = rng.vector(REF_VOCAB_SIZE, 0.15);
        output_bias[REF_EOS_TOKEN as usize] = -2.5;
        Self {
            embedding,
            prefix_weights,
            prefix_biases,
            suffix_weights,
            suffix_biases,
            output_weights,
            output_bias,
        }
    }

    fn canonical_bytes(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(
            format!(
                "nexus.refmodel.v1|{}|{}|{}|{}|{}|",
                REF_VOCAB_SIZE, REF_DIM, REF_PREFIX_LAYERS, REF_SUFFIX_LAYERS, REF_TOTAL_LAYERS
            )
            .as_bytes(),
        );
        fn take(out: &mut Vec<u8>, values: &[f32]) {
            for value in values {
                out.extend_from_slice(&value.to_le_bytes());
            }
        }
        take(&mut out, &self.embedding);
        for w in &self.prefix_weights {
            take(&mut out, w);
        }
        for b in &self.prefix_biases {
            take(&mut out, b);
        }
        for w in &self.suffix_weights {
            take(&mut out, w);
        }
        for b in &self.suffix_biases {
            take(&mut out, b);
        }
        take(&mut out, &self.output_weights);
        take(&mut out, &self.output_bias);
        out
    }
}

fn weights() -> &'static ReferenceWeights {
    static WEIGHTS: OnceLock<ReferenceWeights> = OnceLock::new();
    WEIGHTS.get_or_init(ReferenceWeights::build)
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// SHA-256 of the reference weights, matching `ReferenceModel.modelHash`.
pub fn reference_model_hash() -> &'static str {
    static HASH: OnceLock<String> = OnceLock::new();
    HASH.get_or_init(|| {
        let mut sha = Sha256::new();
        sha.update(weights().canonical_bytes());
        hex(&sha.finalize())
    })
}

/// SHA-256 of the reference vocabulary, matching `ReferenceModel.tokenizerHash`.
pub fn reference_tokenizer_hash() -> &'static str {
    static HASH: OnceLock<String> = OnceLock::new();
    HASH.get_or_init(|| {
        let mut sha = Sha256::new();
        sha.update(REF_VOCAB.join("\n").as_bytes());
        hex(&sha.finalize())
    })
}

/// `y[i] = tanh(b[i] + sum_j W[i*dim+j] * x[j])`, with the same deterministic
/// exp approximation and f32 stores as the Dart model.
fn affine_tanh(x: &[f32], weights: &[f32], bias: &[f32], dim: usize) -> Vec<f32> {
    let mut y = vec![0.0f32; dim];
    for i in 0..dim {
        let mut sum = bias[i] as f64;
        let row = i * dim;
        for j in 0..dim {
            sum += weights[row + j] as f64 * x[j] as f64;
        }
        let e = sum.clamp(-20.0, 20.0);
        let ex = det_exp(e);
        let t = (ex - 1.0) / (ex + 1.0);
        y[i] = t as f32;
    }
    y
}

fn det_exp(x: f64) -> f64 {
    let mut term = 1.0f64;
    let mut sum = 1.0f64;
    for i in 1..=18 {
        term *= x / i as f64;
        sum += term;
    }
    sum
}

/// The stage's half: the remaining layers, output projection, greedy sampling.
pub struct ReferenceSuffix;

impl ReferenceSuffix {
    pub fn sample(&self, hidden: &[f32]) -> i64 {
        let w = weights();
        let dim = REF_DIM;
        let mut h = hidden.to_vec();
        for layer in 0..w.suffix_weights.len() {
            h = affine_tanh(&h, &w.suffix_weights[layer], &w.suffix_biases[layer], dim);
        }
        let mut best: i64 = 0;
        let mut best_score = f64::NEG_INFINITY;
        for v in 0..REF_VOCAB_SIZE {
            let mut score = w.output_bias[v] as f64;
            let row = v * dim;
            for j in 0..dim {
                score += w.output_weights[row + j] as f64 * h[j] as f64;
            }
            if score > best_score {
                best_score = score;
                best = v as i64;
            }
        }
        best
    }

    pub fn sample_prefill(&self, rows: &[Vec<f32>]) -> i64 {
        let mut last = 0i64;
        for row in rows {
            last = self.sample(row);
        }
        last
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hashes_are_stable_hex_and_distinct() {
        let model = reference_model_hash();
        let tok = reference_tokenizer_hash();
        assert_eq!(model.len(), 64);
        assert_eq!(tok.len(), 64);
        assert_ne!(model, tok);
        assert!(model.bytes().all(|b| b.is_ascii_hexdigit()));
        assert_eq!(model, reference_model_hash());
        assert_eq!(tok, reference_tokenizer_hash());
    }

    #[test]
    fn known_reference_hashes_match_the_dart_engine() {
        // Printed by `test/split_reference_model_test.dart` on the Dart side.
        assert_eq!(
            reference_model_hash(),
            "c00ae7326eb1e7058478ef45baf8ce48bf3d4ac67f045de0311cddd00805e1ef"
        );
        assert_eq!(
            reference_tokenizer_hash(),
            "5a87fc9a9238a2516f8f6b096e400332ce1bd5d8af9452684891fbe24142e8a4"
        );
    }

    #[test]
    fn suffix_is_deterministic_and_returns_valid_tokens() {
        let suffix = ReferenceSuffix;
        let hidden = vec![0.05f32; REF_DIM];
        let a = suffix.sample(&hidden);
        let b = suffix.sample(&hidden);
        assert_eq!(a, b);
        assert!((0..REF_VOCAB_SIZE as i64).contains(&a));
        let rows = vec![hidden.clone(), hidden];
        assert_eq!(suffix.sample_prefill(&rows), b);
    }
}
