//! Lightweight localization resolver for CLI output (zh / en / ja / ko / de / fr / es).

use std::env;

pub fn current_lang() -> &'static str {
    let raw = env::var("LIDKEEP_LANG")
        .or_else(|_| env::var("LANG"))
        .unwrap_or_else(|_| "en".to_string())
        .to_ascii_lowercase();
    if raw.starts_with("zh") {
        "zh"
    } else if raw.starts_with("ja") {
        "ja"
    } else if raw.starts_with("ko") {
        "ko"
    } else if raw.starts_with("de") {
        "de"
    } else if raw.starts_with("fr") {
        "fr"
    } else if raw.starts_with("es") {
        "es"
    } else {
        "en"
    }
}

pub fn is_zh() -> bool {
    current_lang() == "zh"
}
