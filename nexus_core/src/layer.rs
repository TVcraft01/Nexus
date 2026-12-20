//! Layer ranges, cuts and model constants shared by the Rust core.
//!
//! The split is a single pipeline boundary: the phone owns `[0, cut)` and the
//! PC owns `[cut, total)`. A range is validated before a model is loaded so a
//! bad cut fails with one fixed error instead of producing garbage.

use crate::reference;

/// Llama 3.2 1B Instruct Q4_K_M identity, matching `lib/core/llm.dart`.
pub const REAL_MODEL_LABEL: &str = "Llama 3.2 1B Instruct";
pub const REAL_MODEL_FILE: &str = "llama-3.2-1b-instruct-q4_k_m.gguf";
pub const REAL_MODEL_HASH: &str =
    "3f5a22426976ab26cfe84dba63c1d08391717abb1af893e10f1b2968d862dcc1";
pub const REAL_MODEL_BYTES: u64 = 807_694_368;
pub const REAL_TOKENIZER_HASH: &str =
    "2231f06cfd3114fbb90adf9aa65017319f661d8d0458b18dc266c18bff820703";
pub const REAL_TOTAL_LAYERS: usize = 16;
pub const REAL_LAYER_CUT: usize = 8;
pub const REAL_HIDDEN_DIM: usize = 2048;
pub const REAL_VOCAB_SIZE: usize = 128_256;
pub const REAL_EOS_TOKEN: i64 = 128_009;
pub const REAL_CONTEXT_SIZE: usize = 512;
pub const REAL_MAX_PROMPT_TOKENS: usize = 64;
pub const REAL_MAX_TOKENS: usize = 32;
pub const REAL_DEFAULT_PROMPT: &str = "Name the capital of France in one short sentence.";

/// Free memory the PC needs before loading layers 8-15.
pub const REAL_PC_SUFFIX_NEED_BYTES: u64 = 650 * 1024 * 1024;
/// Free memory for the PC-alone baseline (full model).
pub const REAL_PC_FULL_NEED_BYTES: u64 = 1300 * 1024 * 1024;

/// A contiguous layer range `[start, end)`. `end` is never zero internally.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LayerRange {
    pub start: usize,
    pub end: usize,
}

impl LayerRange {
    pub fn new(start: usize, end: usize, total_layers: usize) -> Result<Self, LayerError> {
        if total_layers == 0 || start >= end || end > total_layers {
            return Err(LayerError("layer_range_invalid"));
        }
        Ok(Self { start, end })
    }

    /// The C helper uses `layer_end == 0` for "to the last layer".
    pub fn c_layer_end(self) -> i32 {
        self.end as i32
    }

    pub fn owned_layers(self) -> usize {
        self.end - self.start
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LayerError(pub &'static str);

impl std::fmt::Display for LayerError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.0)
    }
}

impl std::error::Error for LayerError {}

/// The one-boundary split plan: phone prefix, PC suffix.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LayerPlan {
    pub total_layers: usize,
    pub cut: usize,
    pub prefix: LayerRange,
    pub suffix: LayerRange,
}

impl LayerPlan {
    pub fn from_cut(total_layers: usize, cut: usize) -> Result<Self, LayerError> {
        if total_layers < 2 {
            return Err(LayerError("layer_total_invalid"));
        }
        if cut == 0 || cut >= total_layers {
            return Err(LayerError("layer_cut_invalid"));
        }
        Ok(Self {
            total_layers,
            cut,
            prefix: LayerRange { start: 0, end: cut },
            suffix: LayerRange {
                start: cut,
                end: total_layers,
            },
        })
    }

    pub fn llama_1b() -> Self {
        Self::from_cut(REAL_TOTAL_LAYERS, REAL_LAYER_CUT).expect("fixed Llama split is valid")
    }

    pub fn reference() -> Self {
        Self::from_cut(reference::REF_TOTAL_LAYERS, reference::REF_LAYER_CUT)
            .expect("fixed reference split is valid")
    }
}

/// Facts a loaded model must agree on before a session starts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelSpec {
    pub model_hash: String,
    pub tokenizer_hash: String,
    pub layer_cut: usize,
    pub total_layers: usize,
    pub hidden_dim: usize,
    pub vocab_size: usize,
    pub eos_token: i64,
}

impl ModelSpec {
    pub fn llama_1b() -> Self {
        Self {
            model_hash: REAL_MODEL_HASH.to_string(),
            tokenizer_hash: REAL_TOKENIZER_HASH.to_string(),
            layer_cut: REAL_LAYER_CUT,
            total_layers: REAL_TOTAL_LAYERS,
            hidden_dim: REAL_HIDDEN_DIM,
            vocab_size: REAL_VOCAB_SIZE,
            eos_token: REAL_EOS_TOKEN,
        }
    }

    pub fn reference() -> Self {
        Self {
            model_hash: reference::reference_model_hash().to_string(),
            tokenizer_hash: reference::reference_tokenizer_hash().to_string(),
            layer_cut: reference::REF_LAYER_CUT,
            total_layers: reference::REF_TOTAL_LAYERS,
            hidden_dim: reference::REF_DIM,
            vocab_size: reference::REF_VOCAB_SIZE,
            eos_token: reference::REF_EOS_TOKEN,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn llama_plan_is_phone_0_to_7_and_pc_8_to_15() {
        let plan = LayerPlan::llama_1b();
        assert_eq!(plan.prefix, LayerRange { start: 0, end: 8 });
        assert_eq!(plan.suffix, LayerRange { start: 8, end: 16 });
        assert_eq!(plan.prefix.owned_layers(), 8);
        assert_eq!(plan.suffix.owned_layers(), 8);
        assert_eq!(plan.total_layers, 16);
        assert_eq!(plan.cut, 8);
    }

    #[test]
    fn reference_plan_is_2_plus_2() {
        let plan = LayerPlan::reference();
        assert_eq!(plan.prefix, LayerRange { start: 0, end: 2 });
        assert_eq!(plan.suffix, LayerRange { start: 2, end: 4 });
    }

    #[test]
    fn bad_cuts_are_refused() {
        assert!(LayerPlan::from_cut(16, 0).is_err());
        assert!(LayerPlan::from_cut(16, 16).is_err());
        assert!(LayerPlan::from_cut(16, 17).is_err());
        assert!(LayerPlan::from_cut(1, 1).is_err());
        assert!(LayerPlan::from_cut(16, 1).is_ok());
        assert!(LayerPlan::from_cut(16, 15).is_ok());
        assert!(LayerRange::new(8, 8, 16).is_err());
        assert!(LayerRange::new(8, 17, 16).is_err());
        assert!(LayerRange::new(0, 16, 16).is_ok());
    }

    #[test]
    fn real_spec_matches_the_dart_engine() {
        let spec = ModelSpec::llama_1b();
        assert_eq!(spec.model_hash, REAL_MODEL_HASH);
        assert_eq!(spec.tokenizer_hash, REAL_TOKENIZER_HASH);
        assert_eq!(spec.layer_cut, 8);
        assert_eq!(spec.total_layers, 16);
        assert_eq!(spec.hidden_dim, 2048);
        assert_eq!(spec.vocab_size, 128_256);
        assert_eq!(spec.eos_token, 128_009);
        assert_eq!(REAL_MODEL_BYTES, 807_694_368);
    }
}
