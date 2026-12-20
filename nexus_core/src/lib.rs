//! Nexus core: the PC side of the split model engine.
//!
//! This crate owns the versioned split protocol, its sealed envelope, the
//! PC-side stage state machine, layer-range planning and the real Llama 3.2 1B
//! suffix runtime. The Flutter app keeps every screen, pairing, permissions
//! and the shared iroh endpoint (UDP 51823); it hands split ALPN bytes to this
//! core over a local process pipe and writes the sealed replies back to the
//! phone. The phone sees the same protocol it already speaks.

pub mod bridge;
pub mod crypto;
pub mod engine;
pub mod layer;
pub mod protocol;
pub mod reference;
pub mod stage;
