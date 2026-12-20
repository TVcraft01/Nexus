//! The PC-side stage state machine, ported from `lib/split/split_stage.dart`.
//!
//! One session at a time, permission checked before prepare and on every
//! prefill/step, strict coordinator sequence and position order, duplicate and
//! reordered frames refused, one sampled token per request and a hard idle
//! deadline. Compute is behind [SuffixCompute] so tests drive the reference
//! model and the real Llama suffix with the same machine.

use std::cell::RefCell;
use std::rc::Rc;
use std::time::{Duration, Instant};

use crate::engine::{ModelError, SuffixCompute};
use crate::protocol::{
    codes, SplitMessage, SplitMessageType, SplitTensor, MAX_PROMPT_TOKENS, MAX_TOKENS,
};

/// How long a stage session may hear nothing before it is dropped.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StageDeadlines {
    pub idle: Duration,
}

impl Default for StageDeadlines {
    fn default() -> Self {
        Self {
            idle: Duration::from_secs(20),
        }
    }
}

impl StageDeadlines {
    /// Deadlines for the real Llama 3.2 1B split.
    pub fn real() -> Self {
        Self {
            idle: Duration::from_secs(30),
        }
    }
}

pub type ModelRef = Rc<RefCell<dyn SuffixCompute>>;

/// Loads (or returns a cached) suffix half for a model hash.
pub trait ModelLoader {
    fn load(&self, model_hash: &str) -> Result<ModelRef, ModelError>;
}

/// One request's outbound messages plus what happened.
#[derive(Debug, Default)]
pub struct StageOutcome {
    pub messages: Vec<SplitMessage>,
    pub rejected: Option<String>,
    pub close: bool,
}

impl StageOutcome {
    fn push(&mut self, message: SplitMessage) {
        self.messages.push(message);
    }
}

pub struct SplitStage {
    loader: Rc<dyn ModelLoader>,
    can_serve: Rc<dyn Fn() -> bool>,
    deadlines: StageDeadlines,
    on_rejected: Option<Rc<dyn Fn(&str)>>,
    model: Option<ModelRef>,
    session_id: Option<String>,
    last_coord_seq: i64,
    stage_seq: i64,
    expected_next_pos: i64,
    max_tokens: i64,
    generated: i64,
    got_prefill: bool,
    done: bool,
    last_activity: Option<Instant>,
    closed: bool,
}

impl SplitStage {
    pub fn new(
        loader: Rc<dyn ModelLoader>,
        can_serve: Rc<dyn Fn() -> bool>,
        deadlines: StageDeadlines,
        on_rejected: Option<Rc<dyn Fn(&str)>>,
    ) -> Self {
        Self {
            loader,
            can_serve,
            deadlines,
            on_rejected,
            model: None,
            session_id: None,
            last_coord_seq: -1,
            stage_seq: 0,
            expected_next_pos: 0,
            max_tokens: 0,
            generated: 0,
            got_prefill: false,
            done: false,
            last_activity: None,
            closed: false,
        }
    }

    pub fn has_active_session(&self) -> bool {
        self.session_id.is_some()
    }

    pub fn session_id(&self) -> Option<&str> {
        self.session_id.as_deref()
    }

    pub fn close(&mut self) {
        self.closed = true;
        self.reset_session();
    }

    fn next_seq(&mut self) -> i64 {
        let seq = self.stage_seq;
        self.stage_seq += 1;
        seq
    }

    fn reset_session(&mut self) {
        self.session_id = None;
        self.model = None;
        self.last_coord_seq = -1;
        self.stage_seq = 0;
        self.expected_next_pos = 0;
        self.max_tokens = 0;
        self.generated = 0;
        self.got_prefill = false;
        self.done = false;
        self.last_activity = None;
    }

    fn reject(
        &mut self,
        session: &str,
        code: &'static str,
        seq: i64,
        reset: bool,
        outcome: &mut StageOutcome,
    ) {
        self.on_rejected.as_ref().map(|cb| cb(code));
        outcome.rejected = Some(code.to_string());
        if reset {
            self.reset_session();
        }
        outcome.push(SplitMessage::error(session, seq, code, ""));
    }

    fn reject_active(&mut self, code: &'static str, outcome: &mut StageOutcome) {
        let Some(session) = self.session_id.clone() else {
            return;
        };
        let seq = self.next_seq();
        self.reject(&session, code, seq, true, outcome);
    }

    /// Process one coordinator message. Health is answered without permission
    /// or session state; prepare starts a session; prefill/step run compute.
    pub fn on_message(&mut self, msg: SplitMessage, now: Instant) -> StageOutcome {
        let mut outcome = StageOutcome::default();
        if self.closed {
            return outcome;
        }
        if msg.msg_type == SplitMessageType::Health {
            let nonce = msg.nonce.clone().unwrap_or_default();
            outcome.push(SplitMessage::health_reply(msg.session_id, nonce));
            return outcome;
        }
        if msg.msg_type == SplitMessageType::Prepare {
            self.on_prepare(msg, now, &mut outcome);
            return outcome;
        }
        let Some(session) = self.session_id.clone() else {
            // Unknown session: seq 0, never counted as active.
            self.reject(
                &msg.session_id,
                codes::UNKNOWN_SESSION,
                0,
                false,
                &mut outcome,
            );
            // Dart's _reject() does not reset when there is no session; keep
            // the connection alive for a later valid prepare.
            return outcome;
        };
        if msg.session_id != session {
            self.reject(
                &msg.session_id,
                codes::UNKNOWN_SESSION,
                0,
                false,
                &mut outcome,
            );
            return outcome;
        }
        if msg.msg_type == SplitMessageType::Abort || msg.msg_type == SplitMessageType::Error {
            self.reset_session();
            return outcome;
        }
        if msg.seq != self.last_coord_seq + 1 {
            let code = if msg.seq <= self.last_coord_seq {
                codes::DUPLICATE_FRAME
            } else {
                codes::REORDERED_FRAME
            };
            self.reject_active(code, &mut outcome);
            return outcome;
        }
        if !(self.can_serve)() {
            self.reject_active(codes::PERMISSION_REVOKED, &mut outcome);
            return outcome;
        }
        let Some(model) = self.model.clone() else {
            self.reject_active(codes::UNKNOWN_SESSION, &mut outcome);
            return outcome;
        };
        let hidden_dim = { model.borrow().hidden_dim() };
        match msg.msg_type {
            SplitMessageType::Prefill => {
                if self.got_prefill {
                    self.reject_active(codes::DUPLICATE_FRAME, &mut outcome);
                    return outcome;
                }
                let Some(tensor) = msg.tensor.as_ref() else {
                    self.reject_active(codes::TENSOR_MISMATCH, &mut outcome);
                    return outcome;
                };
                if tensor.shape.len() != 2
                    || tensor.shape[1] != hidden_dim
                    || tensor.shape[0] < 1
                    || tensor.shape[0] > MAX_PROMPT_TOKENS
                {
                    self.reject_active(codes::TENSOR_MISMATCH, &mut outcome);
                    return outcome;
                }
                let rows_count = tensor.shape[0];
                let mut rows: Vec<Vec<f32>> = Vec::with_capacity(rows_count);
                for r in 0..rows_count {
                    rows.push(tensor.values[r * hidden_dim..(r + 1) * hidden_dim].to_vec());
                }
                let token = match model.borrow_mut().sample_prefill(&rows) {
                    Ok(token) => token,
                    Err(_) => {
                        self.reject_active(codes::STAGE_ERROR, &mut outcome);
                        return outcome;
                    }
                };
                self.generated = 1;
                let eos = model.borrow().eos_token();
                let done = token == eos || self.generated >= self.max_tokens;
                self.got_prefill = true;
                self.last_coord_seq = msg.seq;
                self.expected_next_pos = rows_count as i64;
                self.done = done;
                let seq = self.next_seq();
                outcome.push(SplitMessage::token(session, seq, token, 0, done));
                self.last_activity = Some(now);
            }
            SplitMessageType::Step => {
                if !self.got_prefill || self.done {
                    self.reject_active(codes::REORDERED_FRAME, &mut outcome);
                    return outcome;
                }
                let Some(pos) = msg.pos else {
                    self.reject_active(codes::BAD_MESSAGE, &mut outcome);
                    return outcome;
                };
                let Some(tensor) = msg.tensor.as_ref() else {
                    self.reject_active(codes::TENSOR_MISMATCH, &mut outcome);
                    return outcome;
                };
                if pos < self.expected_next_pos {
                    self.reject_active(codes::DUPLICATE_FRAME, &mut outcome);
                    return outcome;
                }
                if pos > self.expected_next_pos {
                    self.reject_active(codes::REORDERED_FRAME, &mut outcome);
                    return outcome;
                }
                if tensor.shape.len() != 1 || tensor.shape[0] != hidden_dim {
                    self.reject_active(codes::TENSOR_MISMATCH, &mut outcome);
                    return outcome;
                }
                let hidden = tensor.values.clone();
                let token = match model.borrow_mut().sample_step(&hidden, pos as usize) {
                    Ok(token) => token,
                    Err(_) => {
                        self.reject_active(codes::STAGE_ERROR, &mut outcome);
                        return outcome;
                    }
                };
                self.generated += 1;
                let eos = model.borrow().eos_token();
                let done = token == eos || self.generated >= self.max_tokens;
                self.last_coord_seq = msg.seq;
                self.expected_next_pos = pos + 1;
                self.done = done;
                let seq = self.next_seq();
                outcome.push(SplitMessage::token(session, seq, token, pos, done));
                self.last_activity = Some(now);
            }
            _ => {
                self.reject_active(codes::BAD_MESSAGE, &mut outcome);
            }
        }
        outcome
    }

    fn on_prepare(&mut self, msg: SplitMessage, now: Instant, outcome: &mut StageOutcome) {
        if let Some(active) = self.session_id.clone() {
            let code = if msg.session_id == active {
                codes::DUPLICATE_FRAME
            } else {
                codes::SESSION_BUSY
            };
            let seq = self.next_seq();
            self.reject(&msg.session_id, code, seq, true, outcome);
            return;
        }
        if !(self.can_serve)() {
            let seq = 0;
            self.reject(
                &msg.session_id,
                codes::PERMISSION_REQUIRED,
                seq,
                false,
                outcome,
            );
            return;
        }
        if msg.seq != 0 {
            self.reject(&msg.session_id, codes::REORDERED_FRAME, 0, false, outcome);
            return;
        }
        let model_hash = msg.model_hash.clone().unwrap_or_default();
        let model = match self.loader.load(&model_hash) {
            Ok(model) => model,
            Err(error) => {
                self.reject(&msg.session_id, error.code, 0, false, outcome);
                return;
            }
        };
        if !(self.can_serve)() {
            self.reject(
                &msg.session_id,
                codes::PERMISSION_REVOKED,
                0,
                false,
                outcome,
            );
            return;
        }
        let (model_hash_actual, tokenizer_hash, layer_cut, total_layers, hidden_dim) = {
            let m = model.borrow();
            (
                m.model_hash().to_string(),
                m.tokenizer_hash().to_string(),
                m.layer_cut(),
                m.total_layers(),
                m.hidden_dim(),
            )
        };
        if msg.tokenizer_hash.as_deref() != Some(tokenizer_hash.as_str()) {
            self.reject(
                &msg.session_id,
                codes::TOKENIZER_MISMATCH,
                0,
                false,
                outcome,
            );
            return;
        }
        if msg.layer_cut != Some(layer_cut as i64) {
            self.reject(
                &msg.session_id,
                codes::LAYER_CUT_MISMATCH,
                0,
                false,
                outcome,
            );
            return;
        }
        let spec_ok = msg
            .tensor
            .as_ref()
            .map(|t| t.shape.len() == 1 && t.shape[0] == hidden_dim)
            .unwrap_or(false);
        if !spec_ok {
            self.reject(&msg.session_id, codes::TENSOR_MISMATCH, 0, false, outcome);
            return;
        }
        let Some(max_tokens) = msg.max_tokens else {
            self.reject(&msg.session_id, codes::BAD_MESSAGE, 0, false, outcome);
            return;
        };
        if max_tokens < 1 || max_tokens > MAX_TOKENS as i64 {
            self.reject(&msg.session_id, codes::BAD_MESSAGE, 0, false, outcome);
            return;
        }
        if model.borrow_mut().reset().is_err() {
            self.reject(&msg.session_id, codes::MODEL_LOAD_FAILED, 0, false, outcome);
            return;
        }
        let spec = SplitTensor::zeros(vec![hidden_dim]).expect("one hidden vector fits");
        self.model = Some(model);
        self.session_id = Some(msg.session_id.clone());
        self.last_coord_seq = msg.seq;
        self.stage_seq = 0;
        self.expected_next_pos = 0;
        self.max_tokens = max_tokens;
        self.generated = 0;
        self.got_prefill = false;
        self.done = false;
        let seq = self.next_seq();
        outcome.push(
            SplitMessage::new(SplitMessageType::Ready, msg.session_id, seq)
                .with_model_hash(model_hash_actual)
                .with_tokenizer_hash(tokenizer_hash)
                .with_layer_cut(layer_cut as i64)
                .with_total_layers(total_layers as i64)
                .with_tensor(spec),
        );
        self.last_activity = Some(now);
    }

    /// Drop a session that has gone silent for longer than the idle deadline.
    pub fn tick(&mut self, now: Instant) -> StageOutcome {
        let mut outcome = StageOutcome::default();
        if self.closed {
            return outcome;
        }
        let Some(session) = self.session_id.clone() else {
            return outcome;
        };
        let Some(last) = self.last_activity else {
            return outcome;
        };
        if now.saturating_duration_since(last) >= self.deadlines.idle {
            let seq = self.next_seq();
            self.reject(&session, codes::TIMEOUT, seq, true, &mut outcome);
        }
        outcome
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::{ModelError, ReferenceSuffixAdapter, SuffixCompute};
    use crate::reference::{
        reference_model_hash, reference_tokenizer_hash, REF_DIM, REF_EOS_TOKEN, REF_LAYER_CUT,
        REF_MAX_TOKENS, REF_TOTAL_LAYERS,
    };
    use std::cell::Cell;

    struct RefLoader;

    impl ModelLoader for RefLoader {
        fn load(&self, model_hash: &str) -> Result<ModelRef, ModelError> {
            if model_hash != reference_model_hash() {
                return Err(ModelError::new(codes::MODEL_MISMATCH, ""));
            }
            Ok(Rc::new(RefCell::new(ReferenceSuffixAdapter::new())))
        }
    }

    fn prepare(session: &str, hash: &str, cut: i64) -> SplitMessage {
        SplitMessage::new(SplitMessageType::Prepare, session, 0)
            .with_model_hash(hash)
            .with_tokenizer_hash(reference_tokenizer_hash())
            .with_layer_cut(cut)
            .with_tensor(SplitTensor::zeros(vec![REF_DIM]).unwrap())
            .with_max_tokens(REF_MAX_TOKENS as i64)
    }

    fn prefill(session: &str, seq: i64, rows: usize) -> SplitMessage {
        SplitMessage::new(SplitMessageType::Prefill, session, seq)
            .with_tensor(SplitTensor::new(vec![rows, REF_DIM], vec![0.05; rows * REF_DIM]).unwrap())
    }

    fn step(session: &str, seq: i64, pos: i64) -> SplitMessage {
        SplitMessage::new(SplitMessageType::Step, session, seq)
            .with_pos(pos)
            .with_tensor(SplitTensor::new(vec![REF_DIM], vec![0.05; REF_DIM]).unwrap())
    }

    fn stage(allowed: Rc<Cell<bool>>) -> SplitStage {
        let can_serve = Rc::new(move || allowed.get());
        SplitStage::new(
            Rc::new(RefLoader),
            can_serve,
            StageDeadlines::default(),
            None,
        )
    }

    #[test]
    fn reference_session_answers_health_and_generates_tokens() {
        let allowed = Rc::new(Cell::new(true));
        let mut stage = stage(allowed);
        let now = Instant::now();
        let session = "abcdefgh12345678";

        let health = SplitMessage::new(SplitMessageType::Health, session, 0).with_nonce("n1");
        let out = stage.on_message(health, now);
        assert_eq!(out.messages.len(), 1);
        let reply = &out.messages[0];
        assert_eq!(reply.msg_type, SplitMessageType::Health);
        assert_eq!(reply.nonce.as_deref(), Some("n1"));
        assert_eq!(reply.reply, Some(true));
        assert_eq!(reply.seq, 0);

        let out = stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        assert!(out.rejected.is_none());
        let ready = &out.messages[0];
        assert_eq!(ready.msg_type, SplitMessageType::Ready);
        assert_eq!(ready.seq, 0);
        assert_eq!(ready.total_layers, Some(REF_TOTAL_LAYERS as i64));
        assert_eq!(ready.layer_cut, Some(REF_LAYER_CUT as i64));
        assert_eq!(ready.model_hash.as_deref(), Some(reference_model_hash()));
        assert_eq!(ready.tensor.as_ref().unwrap().shape, vec![REF_DIM]);

        let out = stage.on_message(prefill(session, 1, 3), now);
        assert!(out.rejected.is_none(), "{:?}", out.rejected);
        let first = out.messages[0].clone();
        assert_eq!(first.msg_type, SplitMessageType::Token);
        assert_eq!(first.pos, Some(0));
        assert_eq!(first.seq, 1);
        assert!(!first.done.unwrap() || first.token == Some(REF_EOS_TOKEN));

        let mut pos = 3;
        let mut seq = 2;
        let mut last = first;
        let mut count = 1;
        while !(last.done.unwrap_or(false)) && count < REF_MAX_TOKENS {
            let out = stage.on_message(step(session, seq, pos), now);
            assert!(out.rejected.is_none(), "{:?}", out.rejected);
            last = out.messages[0].clone();
            assert_eq!(last.msg_type, SplitMessageType::Token);
            assert_eq!(last.pos, Some(pos));
            pos += 1;
            seq += 1;
            count += 1;
        }
        assert!(last.done.unwrap());
        assert_eq!(count, REF_MAX_TOKENS);

        // Once done, another step is refused and the session resets.
        let out = stage.on_message(step(session, seq, pos), now);
        assert_eq!(out.rejected.as_deref(), Some(codes::REORDERED_FRAME));
        assert!(out.messages[0].msg_type == SplitMessageType::Error);
        assert!(!stage.has_active_session());
    }

    #[test]
    fn permission_is_checked_before_prepare_and_each_step() {
        let allowed = Rc::new(Cell::new(false));
        let mut stage = stage(allowed.clone());
        let now = Instant::now();
        let session = "abcdefgh12345678";
        let out = stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        assert_eq!(out.rejected.as_deref(), Some(codes::PERMISSION_REQUIRED));
        assert_eq!(
            out.messages[0].code.as_deref(),
            Some(codes::PERMISSION_REQUIRED)
        );
        assert!(!stage.has_active_session());

        allowed.set(true);
        let out = stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        assert!(out.rejected.is_none());
        let out = stage.on_message(prefill(session, 1, 1), now);
        assert!(out.rejected.is_none());

        allowed.set(false);
        let out = stage.on_message(step(session, 2, 1), now);
        assert_eq!(out.rejected.as_deref(), Some(codes::PERMISSION_REVOKED));
        assert!(!stage.has_active_session());
    }

    #[test]
    fn model_tokenizer_cut_and_tensor_mismatches_fail_before_prefill() {
        let mut stage = stage(Rc::new(Cell::new(true)));
        let now = Instant::now();
        let session = "abcdefgh12345678";
        let bad_model = prepare(session, "wrong-model", REF_LAYER_CUT as i64);
        assert_eq!(
            stage.on_message(bad_model, now).rejected.as_deref(),
            Some(codes::MODEL_MISMATCH)
        );

        let mut bad_tok = prepare(session, reference_model_hash(), REF_LAYER_CUT as i64);
        bad_tok.tokenizer_hash = Some("wrong".into());
        assert_eq!(
            stage.on_message(bad_tok, now).rejected.as_deref(),
            Some(codes::TOKENIZER_MISMATCH)
        );

        let bad_cut = prepare(session, reference_model_hash(), 3);
        assert_eq!(
            stage.on_message(bad_cut, now).rejected.as_deref(),
            Some(codes::LAYER_CUT_MISMATCH)
        );

        let mut bad_spec = prepare(session, reference_model_hash(), REF_LAYER_CUT as i64);
        bad_spec.tensor = Some(SplitTensor::zeros(vec![REF_DIM + 1]).unwrap());
        assert_eq!(
            stage.on_message(bad_spec, now).rejected.as_deref(),
            Some(codes::TENSOR_MISMATCH)
        );
        assert!(!stage.has_active_session());
    }

    #[test]
    fn duplicate_and_reordered_frames_are_refused() {
        let mut stage = stage(Rc::new(Cell::new(true)));
        let now = Instant::now();
        let session = "abcdefgh12345678";
        stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        let out = stage.on_message(prefill(session, 1, 2), now);
        assert_eq!(out.messages[0].pos, Some(0));
        // Duplicate seq (1 again) is refused.
        let out = stage.on_message(prefill(session, 1, 2), now);
        assert_eq!(out.rejected.as_deref(), Some(codes::DUPLICATE_FRAME));
        assert!(!stage.has_active_session());

        // Fresh session: reordered position is refused.
        stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        stage.on_message(prefill(session, 1, 2), now);
        let out = stage.on_message(step(session, 2, 3), now);
        assert_eq!(out.rejected.as_deref(), Some(codes::REORDERED_FRAME));
        assert!(!stage.has_active_session());
    }

    #[test]
    fn duplicate_prepare_and_session_busy_are_refused() {
        let mut stage = stage(Rc::new(Cell::new(true)));
        let now = Instant::now();
        let session = "abcdefgh12345678";
        stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        let out = stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        assert_eq!(out.rejected.as_deref(), Some(codes::DUPLICATE_FRAME));
        assert!(!stage.has_active_session());

        stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        let other = "zyxwvuts87654321";
        let out = stage.on_message(
            prepare(other, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        assert_eq!(out.rejected.as_deref(), Some(codes::SESSION_BUSY));
    }

    #[test]
    fn abort_resets_and_unknown_session_is_refused() {
        let mut stage = stage(Rc::new(Cell::new(true)));
        let now = Instant::now();
        let session = "abcdefgh12345678";
        let out = stage.on_message(prefill(session, 1, 2), now);
        assert_eq!(out.rejected.as_deref(), Some(codes::UNKNOWN_SESSION));
        assert_eq!(out.messages[0].msg_type, SplitMessageType::Error);

        stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        let out = stage.on_message(
            SplitMessage::new(SplitMessageType::Abort, session, 1).with_reason("user"),
            now,
        );
        assert!(out.messages.is_empty());
        assert!(!stage.has_active_session());
    }

    #[test]
    fn idle_timeout_drops_the_session() {
        let mut stage = stage(Rc::new(Cell::new(true)));
        let now = Instant::now();
        let session = "abcdefgh12345678";
        stage.on_message(
            prepare(session, reference_model_hash(), REF_LAYER_CUT as i64),
            now,
        );
        let out = stage.tick(now + Duration::from_secs(19));
        assert!(out.messages.is_empty());
        let out = stage.tick(now + Duration::from_secs(20));
        assert_eq!(out.rejected.as_deref(), Some(codes::TIMEOUT));
        assert_eq!(out.messages[0].msg_type, SplitMessageType::Error);
        assert!(!stage.has_active_session());
    }

    // Ensure a reference suffix is a valid SuffixCompute (type check).
    #[test]
    fn reference_suffix_adapter_is_a_compute() {
        let s: Box<dyn SuffixCompute> = Box::new(ReferenceSuffixAdapter::new());
        assert_eq!(s.model_hash(), reference_model_hash());
        assert_eq!(s.hidden_dim(), REF_DIM);
    }
}
