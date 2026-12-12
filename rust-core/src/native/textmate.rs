use crate::textmate::{TextMateCapture, TextMateDocument, TextMateToken, Utf16Range};
use std::sync::Mutex;

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum NativeTextMateCapture {
    Include,
    Keyword,
    Boolean,
    Repeat,
    Conditional,
    Tag,
    Comment,
    Variable,
    Property,
    Function,
    Number,
    String,
    Type,
    Parameter,
    TypeAlternate,
    VariableBuiltin,
    KeywordReturn,
    KeywordFunction,
}

impl From<TextMateCapture> for NativeTextMateCapture {
    fn from(value: TextMateCapture) -> Self {
        match value {
            TextMateCapture::Include => Self::Include,
            TextMateCapture::Keyword => Self::Keyword,
            TextMateCapture::Boolean => Self::Boolean,
            TextMateCapture::Repeat => Self::Repeat,
            TextMateCapture::Conditional => Self::Conditional,
            TextMateCapture::Tag => Self::Tag,
            TextMateCapture::Comment => Self::Comment,
            TextMateCapture::Variable => Self::Variable,
            TextMateCapture::Property => Self::Property,
            TextMateCapture::Function => Self::Function,
            TextMateCapture::Number => Self::Number,
            TextMateCapture::String => Self::String,
            TextMateCapture::Type => Self::Type,
            TextMateCapture::Parameter => Self::Parameter,
            TextMateCapture::TypeAlternate => Self::TypeAlternate,
            TextMateCapture::VariableBuiltin => Self::VariableBuiltin,
            TextMateCapture::KeywordReturn => Self::KeywordReturn,
            TextMateCapture::KeywordFunction => Self::KeywordFunction,
        }
    }
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct NativeTextMateHighlight {
    pub location: u64,
    pub length: u64,
    pub capture: NativeTextMateCapture,
}

impl From<TextMateToken> for NativeTextMateHighlight {
    fn from(value: TextMateToken) -> Self {
        Self {
            location: value.utf16_start as u64,
            length: value.utf16_len as u64,
            capture: value.capture.into(),
        }
    }
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct NativeTextMateRange {
    pub location: u64,
    pub length: u64,
}

impl From<Utf16Range> for NativeTextMateRange {
    fn from(value: Utf16Range) -> Self {
        Self {
            location: value.location,
            length: value.length,
        }
    }
}

#[derive(uniffi::Object)]
pub struct NativeTextMateDocument {
    inner: Mutex<TextMateDocument>,
}

#[uniffi::export]
impl NativeTextMateDocument {
    #[uniffi::constructor]
    pub fn new(filename: String, text: String) -> Self {
        Self {
            inner: Mutex::new(TextMateDocument::new(filename, text)),
        }
    }

    pub fn syntax_name(&self) -> String {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.syntax_name().to_owned()
    }

    pub fn utf16_length(&self) -> u64 {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.utf16_length()
    }

    pub fn set_text(&self, text: String) {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.set_text(text);
    }

    pub fn apply_edit(
        &self,
        location: u64,
        old_length: u64,
        new_text: String,
    ) -> NativeTextMateRange {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.apply_edit(location, old_length, &new_text).into()
    }

    pub fn query_highlights(&self, location: u64, length: u64) -> Vec<NativeTextMateHighlight> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .query_highlights(location, length)
            .into_iter()
            .map(Into::into)
            .collect()
    }
}
