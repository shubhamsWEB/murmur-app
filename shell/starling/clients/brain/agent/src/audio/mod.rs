//! Port of src/starling/audio/ (Starling, MIT): the decisions on a recording (voice activity, early transcription,
//! what an utterance asks for). Speech-to-text itself is the app's own, behind `stt::STT`.
pub mod early;
pub mod local_speech;
pub mod sha256;
pub mod sources;
pub mod stt;
pub mod utterance;
pub mod vad;
pub mod voice;
