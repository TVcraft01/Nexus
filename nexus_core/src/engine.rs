//! Model runtimes for the PC stage.
//!
//! The tiny reference suffix is pure Rust. The real Llama 3.2 1B suffix uses
//! the same pinned, patched llama.cpp helper the Dart app already ships
//! (`native/split_engine`, C ABI `nexus_split_*`), loaded at runtime. That
//! keeps one model implementation and one source of token ids while the Rust
//! core owns the protocol, the layer range and the stage state machine.

use std::cell::RefCell;
use std::ffi::{c_char, c_float, c_int, c_void, CString};
use std::path::{Path, PathBuf};
use std::rc::Rc;

use libloading::Library;

use crate::layer::{
    LayerRange, ModelSpec, REAL_EOS_TOKEN, REAL_HIDDEN_DIM, REAL_LAYER_CUT, REAL_MODEL_BYTES,
    REAL_MODEL_HASH, REAL_PC_SUFFIX_NEED_BYTES, REAL_TOKENIZER_HASH, REAL_TOTAL_LAYERS,
    REAL_VOCAB_SIZE,
};
use crate::protocol::codes;
use crate::reference::{
    reference_model_hash, reference_tokenizer_hash, ReferenceSuffix, REF_DIM, REF_EOS_TOKEN,
    REF_LAYER_CUT, REF_TOTAL_LAYERS, REF_VOCAB_SIZE,
};
use crate::stage::ModelRef;

/// A model failure with a fixed protocol code and a plain sentence.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelError {
    pub code: &'static str,
    pub message: String,
}

impl ModelError {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

impl std::fmt::Display for ModelError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "ModelError({}: {})", self.code, self.message)
    }
}

impl std::error::Error for ModelError {}

/// The suffix half, as the stage sees it.
pub trait SuffixCompute {
    fn model_hash(&self) -> &str;
    fn tokenizer_hash(&self) -> &str;
    fn layer_cut(&self) -> usize;
    fn total_layers(&self) -> usize;
    fn hidden_dim(&self) -> usize;
    fn vocab_size(&self) -> usize;
    fn eos_token(&self) -> i64;
    fn reset(&mut self) -> Result<(), ModelError>;
    fn sample_prefill(&mut self, rows: &[Vec<f32>]) -> Result<i64, ModelError>;
    fn sample_step(&mut self, hidden: &[f32], pos: usize) -> Result<i64, ModelError>;
}

/// The reference suffix behind [SuffixCompute].
pub struct ReferenceSuffixAdapter {
    suffix: ReferenceSuffix,
}

impl ReferenceSuffixAdapter {
    pub fn new() -> Self {
        Self {
            suffix: ReferenceSuffix,
        }
    }
}

impl Default for ReferenceSuffixAdapter {
    fn default() -> Self {
        Self::new()
    }
}

impl SuffixCompute for ReferenceSuffixAdapter {
    fn model_hash(&self) -> &str {
        reference_model_hash()
    }
    fn tokenizer_hash(&self) -> &str {
        reference_tokenizer_hash()
    }
    fn layer_cut(&self) -> usize {
        REF_LAYER_CUT
    }
    fn total_layers(&self) -> usize {
        REF_TOTAL_LAYERS
    }
    fn hidden_dim(&self) -> usize {
        REF_DIM
    }
    fn vocab_size(&self) -> usize {
        REF_VOCAB_SIZE
    }
    fn eos_token(&self) -> i64 {
        REF_EOS_TOKEN
    }
    fn reset(&mut self) -> Result<(), ModelError> {
        Ok(())
    }
    fn sample_prefill(&mut self, rows: &[Vec<f32>]) -> Result<i64, ModelError> {
        for row in rows {
            if row.len() != REF_DIM {
                return Err(ModelError::new(codes::TENSOR_MISMATCH, ""));
            }
        }
        Ok(self.suffix.sample_prefill(rows))
    }
    fn sample_step(&mut self, hidden: &[f32], _pos: usize) -> Result<i64, ModelError> {
        if hidden.len() != REF_DIM {
            return Err(ModelError::new(codes::TENSOR_MISMATCH, ""));
        }
        Ok(self.suffix.sample(hidden))
    }
}

// ---------------------------------------------------------------------------
// Dynamic loader for the shared llama.cpp split helper
// ---------------------------------------------------------------------------

type LoadFn = unsafe extern "C" fn(
    *const c_char,
    c_int,
    c_int,
    c_int,
    c_int,
    *mut c_char,
    usize,
) -> *mut c_void;
type FreeFn = unsafe extern "C" fn(*mut c_void);
type HandleIntFn = unsafe extern "C" fn(*mut c_void) -> c_int;
type HandleU64Fn = unsafe extern "C" fn(*mut c_void) -> u64;
type TokenizeFn = unsafe extern "C" fn(
    *mut c_void,
    *const c_char,
    *mut c_int,
    c_int,
    *mut c_char,
    usize,
) -> c_int;
type DetokenizeFn =
    unsafe extern "C" fn(*mut c_void, *const c_int, c_int, *mut c_char, c_int) -> c_int;
type SuffixPrefillFn = unsafe extern "C" fn(
    *mut c_void,
    *const c_float,
    c_int,
    *mut c_int,
    *mut c_char,
    usize,
) -> c_int;
type SuffixStepFn = unsafe extern "C" fn(
    *mut c_void,
    *const c_float,
    c_int,
    *mut c_int,
    *mut c_char,
    usize,
) -> c_int;
type FullPrefillFn =
    unsafe extern "C" fn(*mut c_void, *const c_int, c_int, *mut c_int, *mut c_char, usize) -> c_int;
type FullStepFn =
    unsafe extern "C" fn(*mut c_void, c_int, c_int, *mut c_int, *mut c_char, usize) -> c_int;

struct NativeLib {
    _library: Library,
    load: LoadFn,
    free: FreeFn,
    reset: HandleIntFn,
    layers: HandleIntFn,
    layer_start: HandleIntFn,
    hidden: HandleIntFn,
    vocab: HandleIntFn,
    eos: HandleIntFn,
    model_bytes: HandleU64Fn,
    kv_bytes: HandleU64Fn,
    tokenize: TokenizeFn,
    detokenize: DetokenizeFn,
    suffix_prefill: SuffixPrefillFn,
    suffix_step: SuffixStepFn,
    full_prefill: FullPrefillFn,
    full_step: FullStepFn,
}

unsafe fn symbol<T: Copy>(library: &Library, name: &[u8]) -> Result<T, ModelError> {
    let value = library
        .get::<T>(name)
        .map_err(|_| ModelError::new(codes::NATIVE_UNAVAILABLE, ""))?;
    Ok(*value)
}

impl NativeLib {
    fn open() -> Result<Rc<Self>, ModelError> {
        let mut candidates: Vec<PathBuf> = Vec::new();
        if let Ok(explicit) = std::env::var("NEXUS_SPLIT_LIBRARY") {
            let trimmed = explicit.trim();
            if !trimmed.is_empty() {
                candidates.push(PathBuf::from(trimmed));
            }
        } else {
            candidates.push(PathBuf::from("libnexus_split.so"));
            if let Ok(exe) = std::env::current_exe() {
                if let Some(dir) = exe.parent() {
                    candidates.push(dir.join("libnexus_split.so"));
                    candidates.push(dir.join("lib").join("libnexus_split.so"));
                    candidates.push(dir.join("..").join("lib").join("libnexus_split.so"));
                    candidates.push(
                        dir.join("..")
                            .join("..")
                            .join("..")
                            .join("build")
                            .join("split_engine_linux")
                            .join("libnexus_split.so"),
                    );
                }
            }
            if let Ok(cwd) = std::env::current_dir() {
                candidates.push(
                    cwd.join("build")
                        .join("split_engine_linux")
                        .join("libnexus_split.so"),
                );
                candidates.push(
                    cwd.join("build")
                        .join("linux")
                        .join("x64")
                        .join("release")
                        .join("bundle")
                        .join("lib")
                        .join("libnexus_split.so"),
                );
            }
        }
        let mut last_error: Option<ModelError> = None;
        for candidate in candidates {
            match Self::open_path(&candidate) {
                Ok(lib) => return Ok(Rc::new(lib)),
                Err(error) => last_error = Some(error),
            }
        }
        Err(last_error.unwrap_or_else(|| ModelError::new(codes::NATIVE_UNAVAILABLE, "")))
    }

    fn open_path(path: &Path) -> Result<Self, ModelError> {
        let library = unsafe { Library::new(path) }
            .map_err(|_| ModelError::new(codes::NATIVE_UNAVAILABLE, ""))?;
        unsafe {
            Ok(Self {
                load: symbol(&library, b"nexus_split_load")?,
                free: symbol(&library, b"nexus_split_free")?,
                reset: symbol(&library, b"nexus_split_reset")?,
                layers: symbol(&library, b"nexus_split_model_layers")?,
                layer_start: symbol(&library, b"nexus_split_model_layer_start")?,
                hidden: symbol(&library, b"nexus_split_model_hidden")?,
                vocab: symbol(&library, b"nexus_split_model_vocab")?,
                eos: symbol(&library, b"nexus_split_model_eos")?,
                model_bytes: symbol(&library, b"nexus_split_model_bytes")?,
                kv_bytes: symbol(&library, b"nexus_split_kv_bytes")?,
                tokenize: symbol(&library, b"nexus_split_tokenize")?,
                detokenize: symbol(&library, b"nexus_split_detokenize")?,
                suffix_prefill: symbol(&library, b"nexus_split_suffix_prefill")?,
                suffix_step: symbol(&library, b"nexus_split_suffix_step")?,
                full_prefill: symbol(&library, b"nexus_split_full_prefill")?,
                full_step: symbol(&library, b"nexus_split_full_step")?,
                _library: library,
            })
        }
    }
}

struct NativeHandle {
    lib: Rc<NativeLib>,
    handle: *mut c_void,
}

impl NativeHandle {
    fn load(
        lib: Rc<NativeLib>,
        path: &Path,
        layer_start: i32,
        layer_end: i32,
        n_ctx: i32,
        threads: i32,
    ) -> Result<Self, ModelError> {
        let c_path = CString::new(path.to_string_lossy().as_bytes()).map_err(|_| {
            ModelError::new(codes::MODEL_LOAD_FAILED, "The model path is not valid.")
        })?;
        let mut err = [0u8; 512];
        let handle = unsafe {
            (lib.load)(
                c_path.as_ptr(),
                layer_start,
                layer_end,
                n_ctx,
                threads,
                err.as_mut_ptr() as *mut c_char,
                err.len(),
            )
        };
        if handle.is_null() {
            return Err(ModelError::new(
                codes::MODEL_LOAD_FAILED,
                error_text(&err, "The model file could not be loaded."),
            ));
        }
        Ok(Self { lib, handle })
    }

    fn int(&self, f: HandleIntFn) -> i32 {
        unsafe { f(self.handle) }
    }

    fn u64(&self, f: HandleU64Fn) -> u64 {
        unsafe { f(self.handle) }
    }
}

impl Drop for NativeHandle {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe { (self.lib.free)(self.handle) };
            self.handle = std::ptr::null_mut();
        }
    }
}

fn error_text(buf: &[u8], fallback: &str) -> String {
    let end = buf.iter().position(|b| *b == 0).unwrap_or(buf.len());
    let text = String::from_utf8_lossy(&buf[..end]).trim().to_string();
    if text.is_empty() {
        fallback.to_string()
    } else {
        text
    }
}

fn ensure_free_memory(needed: u64) -> Result<(), ModelError> {
    if let Some(free) = read_mem_available_bytes() {
        if free < needed {
            return Err(ModelError::new(
                codes::NOT_ENOUGH_MEMORY,
                "Not enough free memory to load the model layers. Close other apps and try again.",
            ));
        }
    }
    Ok(())
}

/// `MemAvailable` from `/proc/meminfo`, or None off Linux.
pub fn read_mem_available_bytes() -> Option<u64> {
    #[cfg(target_os = "linux")]
    {
        let info = std::fs::read_to_string("/proc/meminfo").ok()?;
        for line in info.lines() {
            if let Some(rest) = line.strip_prefix("MemAvailable:") {
                let kb: u64 = rest.split_whitespace().next()?.parse().ok()?;
                return Some(kb * 1024);
            }
        }
        None
    }
    #[cfg(not(target_os = "linux"))]
    {
        None
    }
}

/// The PC's Llama 3.2 1B suffix: layers [cut, total), final norm and head.
pub struct NativeSuffix {
    handle: NativeHandle,
    layers: usize,
    layer_start: usize,
    hidden: usize,
    vocab: usize,
    eos: i64,
    weight_bytes: u64,
    kv_bytes: u64,
    n_ctx: usize,
}

impl NativeSuffix {
    /// Load layers `[layer_start, layer_end)`. `layer_end == 0` means the last
    /// layer (the C helper's convention, same as the Dart worker call).
    pub fn load(
        path: &Path,
        layer_start: usize,
        layer_end: usize,
        n_ctx: usize,
        threads: usize,
    ) -> Result<Self, ModelError> {
        ensure_free_memory(REAL_PC_SUFFIX_NEED_BYTES)?;
        let lib = NativeLib::open()?;
        let expected_layers = if layer_end == 0 {
            REAL_TOTAL_LAYERS.checked_sub(layer_start).ok_or_else(|| {
                ModelError::new(codes::MODEL_LOAD_FAILED, "The layer cut is not valid.")
            })?
        } else {
            layer_end.checked_sub(layer_start).ok_or_else(|| {
                ModelError::new(codes::MODEL_LOAD_FAILED, "The layer cut is not valid.")
            })?
        };
        let handle = NativeHandle::load(
            lib,
            path,
            layer_start as i32,
            layer_end as i32,
            n_ctx as i32,
            threads.max(1) as i32,
        )?;
        let layers = handle.int(handle.lib.layers).max(0) as usize;
        let actual_start = handle.int(handle.lib.layer_start).max(0) as usize;
        let hidden = handle.int(handle.lib.hidden).max(0) as usize;
        let vocab = handle.int(handle.lib.vocab).max(0) as usize;
        let eos = handle.int(handle.lib.eos) as i64;
        let weight_bytes = handle.u64(handle.lib.model_bytes);
        let kv_bytes = handle.u64(handle.lib.kv_bytes);
        if layers != expected_layers
            || actual_start != layer_start
            || hidden != REAL_HIDDEN_DIM
            || vocab != REAL_VOCAB_SIZE
        {
            return Err(ModelError::new(
                codes::MODEL_MISMATCH,
                "The model file on the PC is not Llama 3.2 1B Q4_K_M.",
            ));
        }
        Ok(Self {
            handle,
            layers,
            layer_start: actual_start,
            hidden,
            vocab,
            eos,
            weight_bytes,
            kv_bytes,
            n_ctx,
        })
    }

    pub fn layers(&self) -> usize {
        self.layers
    }

    pub fn layer_start(&self) -> usize {
        self.layer_start
    }

    pub fn weight_bytes(&self) -> u64 {
        self.weight_bytes
    }

    pub fn kv_bytes(&self) -> u64 {
        self.kv_bytes
    }

    pub fn context_size(&self) -> usize {
        self.n_ctx
    }
}

impl SuffixCompute for NativeSuffix {
    fn model_hash(&self) -> &str {
        REAL_MODEL_HASH
    }
    fn tokenizer_hash(&self) -> &str {
        REAL_TOKENIZER_HASH
    }
    fn layer_cut(&self) -> usize {
        REAL_LAYER_CUT
    }
    fn total_layers(&self) -> usize {
        REAL_TOTAL_LAYERS
    }
    fn hidden_dim(&self) -> usize {
        self.hidden
    }
    fn vocab_size(&self) -> usize {
        self.vocab
    }
    fn eos_token(&self) -> i64 {
        // The Dart split suffix reports the pinned Llama 3.2 EOS id.
        let _ = self.eos;
        REAL_EOS_TOKEN
    }
    fn reset(&mut self) -> Result<(), ModelError> {
        let rc = unsafe { (self.handle.lib.reset)(self.handle.handle) };
        if rc != 0 {
            return Err(ModelError::new(
                codes::STAGE_ERROR,
                "The model context could not be reset.",
            ));
        }
        Ok(())
    }
    fn sample_prefill(&mut self, rows: &[Vec<f32>]) -> Result<i64, ModelError> {
        if rows.is_empty() {
            return Err(ModelError::new(codes::TENSOR_MISMATCH, ""));
        }
        let mut flat = Vec::with_capacity(rows.len() * self.hidden);
        for row in rows {
            if row.len() != self.hidden {
                return Err(ModelError::new(codes::TENSOR_MISMATCH, ""));
            }
            flat.extend_from_slice(row);
        }
        let mut token: c_int = 0;
        let mut err = [0u8; 512];
        let rc = unsafe {
            (self.handle.lib.suffix_prefill)(
                self.handle.handle,
                flat.as_ptr(),
                rows.len() as c_int,
                &mut token,
                err.as_mut_ptr() as *mut c_char,
                err.len(),
            )
        };
        if rc != 0 {
            return Err(ModelError::new(
                codes::STAGE_ERROR,
                error_text(&err, "The PC stage could not run the request."),
            ));
        }
        Ok(token as i64)
    }
    fn sample_step(&mut self, hidden: &[f32], pos: usize) -> Result<i64, ModelError> {
        if hidden.len() != self.hidden {
            return Err(ModelError::new(codes::TENSOR_MISMATCH, ""));
        }
        let mut token: c_int = 0;
        let mut err = [0u8; 512];
        let rc = unsafe {
            (self.handle.lib.suffix_step)(
                self.handle.handle,
                hidden.as_ptr(),
                pos as c_int,
                &mut token,
                err.as_mut_ptr() as *mut c_char,
                err.len(),
            )
        };
        if rc != 0 {
            return Err(ModelError::new(
                codes::STAGE_ERROR,
                error_text(&err, "The PC stage could not run the request."),
            ));
        }
        Ok(token as i64)
    }
}

/// Cache and loader behind the stage's `prepare` requests.
pub struct ModelCache {
    model_path: Option<PathBuf>,
    layer_start: usize,
    layer_end: usize,
    n_ctx: usize,
    threads: usize,
    cached_suffix: RefCell<Option<ModelRef>>,
}

impl ModelCache {
    pub fn new(
        model_path: Option<PathBuf>,
        layer_start: usize,
        layer_end: usize,
        n_ctx: usize,
        threads: usize,
    ) -> Self {
        Self {
            model_path,
            layer_start,
            layer_end,
            n_ctx,
            threads: if threads == 0 {
                std::thread::available_parallelism()
                    .map(|n| n.get().min(4))
                    .unwrap_or(4)
            } else {
                threads
            },
            cached_suffix: RefCell::new(None),
        }
    }

    fn load_real_suffix(&self) -> Result<ModelRef, ModelError> {
        if let Some(cached) = self.cached_suffix.borrow().as_ref() {
            return Ok(Rc::clone(cached));
        }
        let Some(path) = self.model_path.as_ref() else {
            return Err(ModelError::new(
                codes::MODEL_MISSING,
                "Llama 3.2 1B is not on this PC yet. Download it on the PC first.",
            ));
        };
        let metadata = std::fs::metadata(path).map_err(|_| {
            ModelError::new(
                codes::MODEL_MISSING,
                "Llama 3.2 1B is not on this PC yet. Download it on the PC first.",
            )
        })?;
        if metadata.len() != REAL_MODEL_BYTES {
            return Err(ModelError::new(
                codes::MODEL_MISSING,
                "Llama 3.2 1B is not on this PC yet. Download it on the PC first.",
            ));
        }
        // The Dart engine passes layerEnd = 0 to mean "through the last layer".
        let layer_end = if self.layer_end == REAL_TOTAL_LAYERS {
            0
        } else {
            self.layer_end
        };
        let suffix =
            NativeSuffix::load(path, self.layer_start, layer_end, self.n_ctx, self.threads)?;
        let model: ModelRef = Rc::new(RefCell::new(suffix));
        *self.cached_suffix.borrow_mut() = Some(Rc::clone(&model));
        Ok(model)
    }
}

impl crate::stage::ModelLoader for ModelCache {
    fn load(&self, model_hash: &str) -> Result<ModelRef, ModelError> {
        if model_hash == reference_model_hash() {
            let model: ModelRef = Rc::new(RefCell::new(ReferenceSuffixAdapter::new()));
            return Ok(model);
        }
        if model_hash == REAL_MODEL_HASH {
            return self.load_real_suffix();
        }
        Err(ModelError::new(codes::MODEL_MISMATCH, ""))
    }
}

// ---------------------------------------------------------------------------
// Full-model baseline runtime (PC alone)
// ---------------------------------------------------------------------------

/// The full Llama 3.2 1B on one PC, used for the lab's speed baseline.
pub struct NativeFull {
    handle: NativeHandle,
    hidden: usize,
    vocab: usize,
    eos: i64,
    weight_bytes: u64,
    kv_bytes: u64,
}

impl NativeFull {
    pub fn load(path: &Path, n_ctx: usize, threads: usize) -> Result<Self, ModelError> {
        if std::fs::metadata(path).map(|m| m.len()).ok() != Some(REAL_MODEL_BYTES) {
            return Err(ModelError::new(
                codes::MODEL_MISSING,
                "Llama 3.2 1B is not on this PC yet. Download it on the PC first.",
            ));
        }
        ensure_free_memory(crate::layer::REAL_PC_FULL_NEED_BYTES)?;
        let lib = NativeLib::open()?;
        let handle = NativeHandle::load(lib, path, 0, 0, n_ctx as i32, threads.max(1) as i32)?;
        let layers = handle.int(handle.lib.layers).max(0) as usize;
        let hidden = handle.int(handle.lib.hidden).max(0) as usize;
        let vocab = handle.int(handle.lib.vocab).max(0) as usize;
        let eos = handle.int(handle.lib.eos) as i64;
        if layers != REAL_TOTAL_LAYERS || hidden != REAL_HIDDEN_DIM || vocab != REAL_VOCAB_SIZE {
            return Err(ModelError::new(
                codes::MODEL_MISMATCH,
                "The model file on the PC is not Llama 3.2 1B Q4_K_M.",
            ));
        }
        let weight_bytes = handle.u64(handle.lib.model_bytes);
        let kv_bytes = handle.u64(handle.lib.kv_bytes);
        Ok(Self {
            handle,
            hidden,
            vocab,
            eos,
            weight_bytes,
            kv_bytes,
        })
    }

    pub fn weight_bytes(&self) -> u64 {
        self.weight_bytes
    }
    pub fn kv_bytes(&self) -> u64 {
        self.kv_bytes
    }
    pub fn hidden_dim(&self) -> usize {
        self.hidden
    }
    pub fn vocab_size(&self) -> usize {
        self.vocab
    }
    pub fn eos_token(&self) -> i64 {
        self.eos
    }

    pub fn reset(&mut self) -> Result<(), ModelError> {
        let rc = unsafe { (self.handle.lib.reset)(self.handle.handle) };
        if rc != 0 {
            return Err(ModelError::new(
                codes::STAGE_ERROR,
                "The model context could not be reset.",
            ));
        }
        Ok(())
    }

    /// Apply the model's chat template to one user message and tokenize it.
    pub fn tokenize(&self, prompt: &str, max_tokens: usize) -> Result<Vec<i64>, ModelError> {
        let c_text = CString::new(prompt)
            .map_err(|_| ModelError::new(codes::BAD_MESSAGE, "The prompt is not valid."))?;
        let mut out = vec![0 as c_int; max_tokens];
        let mut err = [0u8; 512];
        let n = unsafe {
            (self.handle.lib.tokenize)(
                self.handle.handle,
                c_text.as_ptr(),
                out.as_mut_ptr(),
                max_tokens as c_int,
                err.as_mut_ptr() as *mut c_char,
                err.len(),
            )
        };
        if n < 0 {
            return Err(ModelError::new(
                codes::MODEL_LOAD_FAILED,
                error_text(&err, "The prompt could not be tokenized."),
            ));
        }
        Ok(out[..n as usize].iter().map(|t| *t as i64).collect())
    }

    pub fn detokenize(&self, tokens: &[i64]) -> Result<String, ModelError> {
        let ids: Vec<c_int> = tokens.iter().map(|t| *t as c_int).collect();
        let cap = 4096usize;
        let mut out = vec![0u8; cap];
        let n = unsafe {
            (self.handle.lib.detokenize)(
                self.handle.handle,
                ids.as_ptr(),
                ids.len() as c_int,
                out.as_mut_ptr() as *mut c_char,
                cap as c_int,
            )
        };
        if n < 0 {
            return Err(ModelError::new(
                codes::STAGE_ERROR,
                "The answer could not be decoded.",
            ));
        }
        let len = (n as usize).min(cap);
        Ok(String::from_utf8_lossy(&out[..len]).to_string())
    }

    pub fn full_prefill(&mut self, tokens: &[i64]) -> Result<i64, ModelError> {
        let ids: Vec<c_int> = tokens.iter().map(|t| *t as c_int).collect();
        let mut token: c_int = 0;
        let mut err = [0u8; 512];
        let rc = unsafe {
            (self.handle.lib.full_prefill)(
                self.handle.handle,
                ids.as_ptr(),
                ids.len() as c_int,
                &mut token,
                err.as_mut_ptr() as *mut c_char,
                err.len(),
            )
        };
        if rc != 0 {
            return Err(ModelError::new(
                codes::STAGE_ERROR,
                error_text(&err, "The model could not run the prompt."),
            ));
        }
        Ok(token as i64)
    }

    pub fn full_step(&mut self, token: i64, pos: usize) -> Result<i64, ModelError> {
        let mut out: c_int = 0;
        let mut err = [0u8; 512];
        let rc = unsafe {
            (self.handle.lib.full_step)(
                self.handle.handle,
                token as c_int,
                pos as c_int,
                &mut out,
                err.as_mut_ptr() as *mut c_char,
                err.len(),
            )
        };
        if rc != 0 {
            return Err(ModelError::new(
                codes::STAGE_ERROR,
                error_text(&err, "The model could not run a token."),
            ));
        }
        Ok(out as i64)
    }
}

/// Validate a layer range for the real Llama split before loading.
pub fn real_layer_range() -> Result<LayerRange, ModelError> {
    let plan = crate::layer::LayerPlan::llama_1b();
    LayerRange::new(plan.suffix.start, plan.suffix.end, plan.total_layers)
        .map_err(|_| ModelError::new(codes::LAYER_CUT_MISMATCH, ""))
}

/// The Llama spec constant, kept here for baseline callers.
pub fn real_spec() -> ModelSpec {
    ModelSpec::llama_1b()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stage::ModelLoader;

    #[test]
    fn model_cache_selects_reference_without_a_model_file() {
        let cache = ModelCache::new(None, 8, 16, 512, 2);
        let model = cache.load(reference_model_hash()).unwrap();
        assert_eq!(model.borrow().hidden_dim(), 16);
        assert_eq!(model.borrow().layer_cut(), 2);
        assert_eq!(model.borrow().eos_token(), 0);
    }

    #[test]
    fn model_cache_rejects_unknown_model_hash() {
        let cache = ModelCache::new(None, 8, 16, 512, 2);
        match cache.load("not-a-model") {
            Err(err) => assert_eq!(err.code, codes::MODEL_MISMATCH),
            Ok(_) => panic!("unknown model hash must fail"),
        }
    }

    #[test]
    fn model_cache_reports_missing_real_model() {
        let cache = ModelCache::new(Some(PathBuf::from("/no/such/llama.gguf")), 8, 16, 512, 2);
        match cache.load(REAL_MODEL_HASH) {
            Err(err) => {
                assert_eq!(err.code, codes::MODEL_MISSING);
                assert!(err.message.contains("Download it on the PC first"));
            }
            Ok(_) => panic!("missing model must fail"),
        }
    }

    #[test]
    fn real_layer_range_is_8_to_16() {
        let range = real_layer_range().unwrap();
        assert_eq!(range.start, 8);
        assert_eq!(range.end, 16);
        assert_eq!(range.owned_layers(), 8);
    }

    #[test]
    fn reference_suffix_steps_match_prefill_sampling() {
        let mut model = ReferenceSuffixAdapter::new();
        let hidden = vec![0.05f32; REF_DIM];
        let step = model.sample_step(&hidden, 0).unwrap();
        let prefill = model.sample_prefill(&[hidden]).unwrap();
        assert_eq!(step, prefill);
    }
}
