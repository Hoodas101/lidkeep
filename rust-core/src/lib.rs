pub mod display;
pub mod ffi;
pub mod l10n;
pub mod power;
pub mod proc;
pub mod smc;
pub mod state;

pub const CORE_VERSION: &str = env!("CARGO_PKG_VERSION");
