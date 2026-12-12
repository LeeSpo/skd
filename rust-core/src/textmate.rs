use std::sync::OnceLock;
use syntect::easy::ScopeRangeIterator;
use syntect::parsing::{ParseState, Scope, ScopeStack, SyntaxReference, SyntaxSet};
use syntect::util::LinesWithEndings;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextMateCapture {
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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextMateToken {
    pub utf16_start: u32,
    pub utf16_len: u32,
    pub capture: TextMateCapture,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Utf16Range {
    pub location: u64,
    pub length: u64,
}

struct ScopeMatchers {
    comment: Scope,
    punctuation_comment: Scope,
    string: Scope,
    punctuation_string: Scope,
    constant_numeric: Scope,
    constant_language: Scope,
    constant_character_escape: Scope,
    constant_other_placeholder: Scope,
    constant: Scope,
    keyword_control_conditional: Scope,
    keyword_control_loop: Scope,
    keyword_control_repeat: Scope,
    keyword_control_flow: Scope,
    keyword_control_import: Scope,
    keyword_declaration_function: Scope,
    keyword_operator_word: Scope,
    keyword_operator: Scope,
    keyword: Scope,
    storage_type_function: Scope,
    storage: Scope,
    entity_name_function: Scope,
    support_function: Scope,
    variable_function: Scope,
    entity_name_type: Scope,
    entity_other_inherited_class: Scope,
    support_type_property_name: Scope,
    support_type: Scope,
    support_class: Scope,
    entity_other_attribute_name: Scope,
    entity_name_tag: Scope,
    entity_name_section: Scope,
    entity_name_label: Scope,
    entity_name: Scope,
    meta_mapping_key: Scope,
    meta_object_literal_key: Scope,
    variable_language: Scope,
    variable_parameter: Scope,
    variable_other_member: Scope,
    variable_other_property: Scope,
    variable_other_constant: Scope,
    variable: Scope,
    support_constant: Scope,
    support_variable: Scope,
    markup_heading: Scope,
    markup_bold: Scope,
    markup_italic: Scope,
    markup_inline_raw: Scope,
    markup_raw: Scope,
    markup_underline_link: Scope,
    markup_quote: Scope,
    meta_preprocessor: Scope,
    punctuation_section_interpolation: Scope,
    punctuation_definition_template_expression: Scope,
    meta_embedded: Scope,
    source: Scope,
}

impl ScopeMatchers {
    fn new() -> Self {
        let s = |name: &str| Scope::new(name).expect("valid static TextMate scope");
        Self {
            comment: s("comment"),
            punctuation_comment: s("punctuation.definition.comment"),
            string: s("string"),
            punctuation_string: s("punctuation.definition.string"),
            constant_numeric: s("constant.numeric"),
            constant_language: s("constant.language"),
            constant_character_escape: s("constant.character.escape"),
            constant_other_placeholder: s("constant.other.placeholder"),
            constant: s("constant"),
            keyword_control_conditional: s("keyword.control.conditional"),
            keyword_control_loop: s("keyword.control.loop"),
            keyword_control_repeat: s("keyword.control.repeat"),
            keyword_control_flow: s("keyword.control.flow"),
            keyword_control_import: s("keyword.control.import"),
            keyword_declaration_function: s("keyword.declaration.function"),
            keyword_operator_word: s("keyword.operator.word"),
            keyword_operator: s("keyword.operator"),
            keyword: s("keyword"),
            storage_type_function: s("storage.type.function"),
            storage: s("storage"),
            entity_name_function: s("entity.name.function"),
            support_function: s("support.function"),
            variable_function: s("variable.function"),
            entity_name_type: s("entity.name.type"),
            entity_other_inherited_class: s("entity.other.inherited-class"),
            support_type_property_name: s("support.type.property-name"),
            support_type: s("support.type"),
            support_class: s("support.class"),
            entity_other_attribute_name: s("entity.other.attribute-name"),
            entity_name_tag: s("entity.name.tag"),
            entity_name_section: s("entity.name.section"),
            entity_name_label: s("entity.name.label"),
            entity_name: s("entity.name"),
            meta_mapping_key: s("meta.mapping.key"),
            meta_object_literal_key: s("meta.object-literal.key"),
            variable_language: s("variable.language"),
            variable_parameter: s("variable.parameter"),
            variable_other_member: s("variable.other.member"),
            variable_other_property: s("variable.other.property"),
            variable_other_constant: s("variable.other.constant"),
            variable: s("variable"),
            support_constant: s("support.constant"),
            support_variable: s("support.variable"),
            markup_heading: s("markup.heading"),
            markup_bold: s("markup.bold"),
            markup_italic: s("markup.italic"),
            markup_inline_raw: s("markup.inline.raw"),
            markup_raw: s("markup.raw"),
            markup_underline_link: s("markup.underline.link"),
            markup_quote: s("markup.quote"),
            meta_preprocessor: s("meta.preprocessor"),
            punctuation_section_interpolation: s("punctuation.section.interpolation"),
            punctuation_definition_template_expression: s(
                "punctuation.definition.template-expression",
            ),
            meta_embedded: s("meta.embedded"),
            source: s("source"),
        }
    }

    fn classify(&self, scopes: &[Scope]) -> Option<TextMateCapture> {
        // Comments override inner tokens (except nested code blocks if any).
        for &scope in scopes {
            if self.comment.is_prefix_of(scope) || self.punctuation_comment.is_prefix_of(scope) {
                return Some(TextMateCapture::Comment);
            }
        }

        let in_mapping_key = scopes.iter().any(|&scope| {
            self.meta_mapping_key.is_prefix_of(scope)
                || self.meta_object_literal_key.is_prefix_of(scope)
        });

        for &scope in scopes.iter().rev() {
            if self.meta_embedded.is_prefix_of(scope) || self.source.is_prefix_of(scope) {
                // Embedded expressions inside strings stop here before hitting outer string scopes.
                continue;
            }
            if self.punctuation_section_interpolation.is_prefix_of(scope)
                || self
                    .punctuation_definition_template_expression
                    .is_prefix_of(scope)
            {
                return Some(TextMateCapture::Keyword);
            }
            if self.support_type_property_name.is_prefix_of(scope) {
                return Some(TextMateCapture::Property);
            }
            if self.constant_numeric.is_prefix_of(scope) {
                return Some(TextMateCapture::Number);
            }
            if self.constant_language.is_prefix_of(scope) {
                return Some(TextMateCapture::Boolean);
            }
            if self.constant_character_escape.is_prefix_of(scope)
                || self.constant_other_placeholder.is_prefix_of(scope)
            {
                return Some(TextMateCapture::Keyword);
            }
            if self.constant.is_prefix_of(scope) || self.support_constant.is_prefix_of(scope) {
                return Some(TextMateCapture::Type);
            }
            if self.string.is_prefix_of(scope) || self.punctuation_string.is_prefix_of(scope) {
                if in_mapping_key {
                    return Some(TextMateCapture::Property);
                }
                return Some(TextMateCapture::String);
            }
            if self.keyword_control_conditional.is_prefix_of(scope) {
                return Some(TextMateCapture::Conditional);
            }
            if self.keyword_control_loop.is_prefix_of(scope)
                || self.keyword_control_repeat.is_prefix_of(scope)
            {
                return Some(TextMateCapture::Repeat);
            }
            if self.keyword_control_flow.is_prefix_of(scope) {
                return Some(TextMateCapture::KeywordReturn);
            }
            if self.keyword_control_import.is_prefix_of(scope) {
                return Some(TextMateCapture::Include);
            }
            if self.keyword_declaration_function.is_prefix_of(scope)
                || self.storage_type_function.is_prefix_of(scope)
            {
                return Some(TextMateCapture::KeywordFunction);
            }
            if self.keyword_operator.is_prefix_of(scope) {
                if self.keyword_operator_word.is_prefix_of(scope) {
                    return Some(TextMateCapture::Keyword);
                }
                return None;
            }
            if self.keyword.is_prefix_of(scope) || self.storage.is_prefix_of(scope) {
                return Some(TextMateCapture::Keyword);
            }
            if self.entity_name_function.is_prefix_of(scope)
                || self.support_function.is_prefix_of(scope)
                || self.variable_function.is_prefix_of(scope)
            {
                return Some(TextMateCapture::Function);
            }
            if self.entity_name_tag.is_prefix_of(scope) {
                return Some(TextMateCapture::Tag);
            }
            if self.entity_other_attribute_name.is_prefix_of(scope) {
                return Some(TextMateCapture::TypeAlternate);
            }
            if self.entity_name_type.is_prefix_of(scope)
                || self.entity_other_inherited_class.is_prefix_of(scope)
                || self.support_type.is_prefix_of(scope)
                || self.support_class.is_prefix_of(scope)
            {
                return Some(TextMateCapture::Type);
            }
            if self.entity_name_section.is_prefix_of(scope) {
                return Some(TextMateCapture::Keyword);
            }
            if self.entity_name_label.is_prefix_of(scope) || self.entity_name.is_prefix_of(scope) {
                return Some(TextMateCapture::Function);
            }
            if self.variable_language.is_prefix_of(scope) {
                return Some(TextMateCapture::VariableBuiltin);
            }
            if self.variable_parameter.is_prefix_of(scope) {
                return Some(TextMateCapture::Parameter);
            }
            if self.variable_other_member.is_prefix_of(scope)
                || self.variable_other_property.is_prefix_of(scope)
            {
                return Some(TextMateCapture::Property);
            }
            if self.variable_other_constant.is_prefix_of(scope) {
                return Some(TextMateCapture::Type);
            }
            if self.variable.is_prefix_of(scope) || self.support_variable.is_prefix_of(scope) {
                return Some(TextMateCapture::Variable);
            }
            if self.markup_heading.is_prefix_of(scope) {
                return Some(TextMateCapture::Keyword);
            }
            if self.markup_bold.is_prefix_of(scope) || self.markup_italic.is_prefix_of(scope) {
                return Some(TextMateCapture::Type);
            }
            if self.markup_inline_raw.is_prefix_of(scope) || self.markup_raw.is_prefix_of(scope) {
                return Some(TextMateCapture::String);
            }
            if self.markup_underline_link.is_prefix_of(scope) {
                return Some(TextMateCapture::Function);
            }
            if self.markup_quote.is_prefix_of(scope) {
                return Some(TextMateCapture::Comment);
            }
            if self.meta_preprocessor.is_prefix_of(scope) {
                return Some(TextMateCapture::Include);
            }
        }
        None
    }
}

fn syntax_set() -> &'static SyntaxSet {
    static SET: OnceLock<SyntaxSet> = OnceLock::new();
    SET.get_or_init(two_face::syntax::extra_newlines)
}

fn scope_matchers() -> &'static ScopeMatchers {
    static MATCHERS: OnceLock<ScopeMatchers> = OnceLock::new();
    MATCHERS.get_or_init(ScopeMatchers::new)
}

fn resolve_syntax_index(filename: &str, text: &str) -> Option<usize> {
    let ss = syntax_set();
    let basename = filename.rsplit(['/', '\\']).next().unwrap_or(filename);
    let ext = basename.rsplit_once('.').map(|(_, ext)| ext).unwrap_or("");

    let mut found = ss.find_syntax_by_extension(basename);
    if found.is_none() && !ext.is_empty() {
        found = ss.find_syntax_by_extension(ext);
    }
    if found.is_none() {
        let alias = match basename.to_ascii_lowercase().as_str() {
            ".bashrc" | ".bash_profile" | ".bash_logout" | ".zshrc" | ".zshenv" | ".zprofile"
            | ".profile" => Some("sh"),
            ".env" => Some("env"),
            "dockerfile" | "containerfile" => Some("Dockerfile"),
            "cmakelists.txt" => Some("CMakeLists.txt"),
            _ => match ext.to_ascii_lowercase().as_str() {
                "conf" | "cfg" | "cnf" => Some("ini"),
                "service" | "timer" | "socket" | "mount" | "target" => Some("ini"),
                "jsonc" | "json5" => Some("json"),
                "mdx" => Some("md"),
                _ => None,
            },
        };
        if let Some(alias) = alias {
            found = ss
                .find_syntax_by_extension(alias)
                .or_else(|| ss.find_syntax_by_token(alias));
        }
    }
    if found.is_none() {
        let first_line = LinesWithEndings::from(text).next().unwrap_or("");
        found = ss.find_syntax_by_first_line(first_line);
    }

    let syntax = found?;
    if syntax.name == "Plain Text" {
        return None;
    }
    ss.syntaxes().iter().position(|s| s.name == syntax.name)
}

#[derive(Clone)]
struct LineEntry {
    text: String,
    utf16_start: usize,
    utf16_len: usize,
    state_after: Option<(ParseState, ScopeStack)>,
    tokens: Option<Vec<TextMateToken>>,
}

impl LineEntry {
    fn new(text: String, utf16_start: usize) -> Self {
        let utf16_len = text.encode_utf16().count();
        Self {
            text,
            utf16_start,
            utf16_len,
            state_after: None,
            tokens: None,
        }
    }
}

pub struct TextMateDocument {
    filename: String,
    syntax_index: Option<usize>,
    lines: Vec<LineEntry>,
    total_utf16_len: usize,
}

const MAX_SYNC_REPARSE_LINES: usize = 256;

impl TextMateDocument {
    pub fn new(filename: String, text: String) -> Self {
        let syntax_index = resolve_syntax_index(&filename, &text);
        let mut doc = Self {
            filename,
            syntax_index,
            lines: Vec::new(),
            total_utf16_len: 0,
        };
        doc.build_lines(&text);
        doc
    }

    pub fn syntax_name(&self) -> &str {
        match self.syntax_index {
            Some(idx) => &syntax_set().syntaxes()[idx].name,
            None => "Plain Text",
        }
    }

    pub fn utf16_length(&self) -> u64 {
        self.total_utf16_len as u64
    }

    pub fn set_text(&mut self, text: String) {
        self.syntax_index = resolve_syntax_index(&self.filename, &text);
        self.build_lines(&text);
    }

    fn build_lines(&mut self, text: &str) {
        self.lines.clear();
        let mut offset = 0usize;
        for slice in LinesWithEndings::from(text) {
            let entry = LineEntry::new(slice.to_owned(), offset);
            offset += entry.utf16_len;
            self.lines.push(entry);
        }
        self.total_utf16_len = offset;
    }

    fn syntax(&self) -> Option<&'static SyntaxReference> {
        self.syntax_index.map(|idx| &syntax_set().syntaxes()[idx])
    }

    fn line_index_for_utf16_offset(&self, offset: usize) -> usize {
        if self.lines.is_empty() {
            return 0;
        }
        let idx = self
            .lines
            .partition_point(|line| line.utf16_start <= offset);
        idx.saturating_sub(1)
    }

    fn line_index_for_utf16_end(&self, end_offset: usize, start_line: usize) -> usize {
        if self.lines.is_empty() {
            return 0;
        }
        if end_offset <= self.lines[start_line].utf16_start + self.lines[start_line].utf16_len {
            return start_line;
        }
        let idx = self
            .lines
            .partition_point(|line| line.utf16_start < end_offset);
        idx.saturating_sub(1).max(start_line)
    }

    pub fn apply_edit(&mut self, location: u64, old_length: u64, new_text: &str) -> Utf16Range {
        let old_start = (location as usize).min(self.total_utf16_len);
        let old_end = old_start
            .saturating_add(old_length as usize)
            .min(self.total_utf16_len);

        if self.lines.is_empty() {
            self.build_lines(new_text);
            if self.syntax_index.is_none() {
                self.syntax_index = resolve_syntax_index(&self.filename, new_text);
            }
            return Utf16Range {
                location: 0,
                length: self.total_utf16_len as u64,
            };
        }

        let (first_line, last_line, combined) = if old_start == self.total_utf16_len
            && self.lines.last().is_some_and(|l| l.text.ends_with('\n'))
        {
            (self.lines.len(), self.lines.len(), new_text.to_owned())
        } else {
            let first = self.line_index_for_utf16_offset(old_start);
            let last = self.line_index_for_utf16_end(old_end, first);
            let prefix_byte = utf16_to_byte_offset(
                &self.lines[first].text,
                old_start - self.lines[first].utf16_start,
            );
            let suffix_byte = utf16_to_byte_offset(
                &self.lines[last].text,
                old_end - self.lines[last].utf16_start,
            );
            let prefix = &self.lines[first].text[..prefix_byte];
            let suffix = &self.lines[last].text[suffix_byte..];
            let mut buf = String::with_capacity(prefix.len() + new_text.len() + suffix.len());
            buf.push_str(prefix);
            buf.push_str(new_text);
            buf.push_str(suffix);
            (first, last, buf)
        };

        let base_utf16 = if first_line < self.lines.len() {
            self.lines[first_line].utf16_start
        } else {
            self.total_utf16_len
        };

        let mut replacement = Vec::new();
        let mut cur_utf16 = base_utf16;
        for slice in LinesWithEndings::from(&combined) {
            let entry = LineEntry::new(slice.to_owned(), cur_utf16);
            cur_utf16 += entry.utf16_len;
            replacement.push(entry);
        }

        let rep_count = replacement.len();
        if first_line == self.lines.len() {
            self.lines.extend(replacement);
        } else {
            self.lines.splice(first_line..=last_line, replacement);
        }

        for idx in (first_line + rep_count)..self.lines.len() {
            self.lines[idx].utf16_start = cur_utf16;
            cur_utf16 += self.lines[idx].utf16_len;
        }
        self.total_utf16_len = cur_utf16;

        if first_line == 0 && self.syntax_index.is_none() {
            let first_text = self.lines.first().map(|l| l.text.as_str()).unwrap_or("");
            self.syntax_index = resolve_syntax_index(&self.filename, first_text);
        }

        let Some(syntax) = self.syntax() else {
            let inv_end = (first_line + rep_count)
                .checked_sub(1)
                .and_then(|i| self.lines.get(i))
                .map(|l| l.utf16_start + l.utf16_len)
                .unwrap_or(base_utf16);
            return Utf16Range {
                location: base_utf16 as u64,
                length: inv_end.saturating_sub(base_utf16) as u64,
            };
        };

        if first_line >= self.lines.len() {
            return Utf16Range {
                location: base_utf16 as u64,
                length: 0,
            };
        }

        // Only propagate through lines that were already parsed (or the newly edited lines),
        // up to MAX_SYNC_REPARSE_LINES to guarantee typing remains non-blocking.
        let (mut parse_state, mut scope_stack) = if first_line == 0 {
            (ParseState::new(syntax), ScopeStack::new())
        } else if let Some(prev_state) = self.lines[first_line - 1].state_after.clone() {
            prev_state
        } else {
            let edited_end = (first_line + rep_count)
                .checked_sub(1)
                .and_then(|i| self.lines.get(i))
                .map(|l| l.utf16_start + l.utf16_len)
                .unwrap_or(base_utf16);
            return Utf16Range {
                location: base_utf16 as u64,
                length: edited_end.saturating_sub(base_utf16) as u64,
            };
        };

        let ss = syntax_set();
        let matchers = scope_matchers();
        let mut idx = first_line;
        let mut parsed_count = 0usize;
        let mut inv_end = base_utf16;

        while idx < self.lines.len() {
            let is_edited = idx < first_line + rep_count;
            let prev_state = self.lines[idx].state_after.take();
            if !is_edited && prev_state.is_none() {
                break;
            }
            if parsed_count >= MAX_SYNC_REPARSE_LINES {
                for line in &mut self.lines[idx..] {
                    line.state_after = None;
                    line.tokens = None;
                }
                inv_end = self.total_utf16_len;
                break;
            }

            let tokens = parse_cached_line(
                &self.lines[idx].text,
                &mut parse_state,
                &mut scope_stack,
                ss,
                matchers,
            );
            self.lines[idx].tokens = Some(tokens);
            let new_state = (parse_state.clone(), scope_stack.clone());
            let converged = !is_edited
                && prev_state
                    .as_ref()
                    .is_some_and(|old| old.0 == new_state.0 && old.1 == new_state.1);
            self.lines[idx].state_after = Some(new_state);
            inv_end = self.lines[idx].utf16_start + self.lines[idx].utf16_len;
            parsed_count += 1;
            idx += 1;

            if converged {
                break;
            }
        }

        Utf16Range {
            location: base_utf16 as u64,
            length: inv_end.saturating_sub(base_utf16) as u64,
        }
    }

    pub fn query_highlights(&mut self, location: u64, length: u64) -> Vec<TextMateToken> {
        let Some(syntax) = self.syntax() else {
            return Vec::new();
        };
        if self.lines.is_empty() || length == 0 {
            return Vec::new();
        }
        let query_start = (location as usize).min(self.total_utf16_len);
        let query_end = query_start
            .saturating_add(length as usize)
            .min(self.total_utf16_len);
        if query_start >= query_end {
            return Vec::new();
        }

        let first_line = self.line_index_for_utf16_offset(query_start);
        let last_line = self.line_index_for_utf16_end(query_end, first_line);

        let mut parse_from = first_line;
        while parse_from > 0 && self.lines[parse_from - 1].state_after.is_none() {
            parse_from -= 1;
        }
        while parse_from <= last_line
            && self.lines[parse_from].state_after.is_some()
            && self.lines[parse_from].tokens.is_some()
        {
            parse_from += 1;
        }

        if parse_from <= last_line {
            let (mut parse_state, mut scope_stack) = if parse_from == 0 {
                (ParseState::new(syntax), ScopeStack::new())
            } else {
                self.lines[parse_from - 1]
                    .state_after
                    .clone()
                    .unwrap_or_else(|| (ParseState::new(syntax), ScopeStack::new()))
            };
            let ss = syntax_set();
            let matchers = scope_matchers();
            for idx in parse_from..=last_line {
                let tokens = parse_cached_line(
                    &self.lines[idx].text,
                    &mut parse_state,
                    &mut scope_stack,
                    ss,
                    matchers,
                );
                self.lines[idx].tokens = Some(tokens);
                self.lines[idx].state_after = Some((parse_state.clone(), scope_stack.clone()));
            }
        }

        let mut out = Vec::new();
        for line in &self.lines[first_line..=last_line] {
            let Some(tokens) = &line.tokens else {
                continue;
            };
            for token in tokens {
                let abs_start = line.utf16_start + token.utf16_start as usize;
                let abs_end = abs_start + token.utf16_len as usize;
                let clamped_start = abs_start.max(query_start);
                let clamped_end = abs_end.min(query_end);
                if clamped_start < clamped_end {
                    out.push(TextMateToken {
                        utf16_start: clamped_start as u32,
                        utf16_len: (clamped_end - clamped_start) as u32,
                        capture: token.capture,
                    });
                }
            }
        }
        out
    }
}

fn parse_cached_line(
    line: &str,
    parse_state: &mut ParseState,
    scope_stack: &mut ScopeStack,
    ss: &SyntaxSet,
    matchers: &ScopeMatchers,
) -> Vec<TextMateToken> {
    // Normalize CRLF -> LF for syntect's newline-mode grammars so end-of-line regexes match.
    let parse_input_owned;
    let parse_input: &str = if let Some(stripped) = line.strip_suffix("\r\n") {
        parse_input_owned = format!("{stripped}\n");
        &parse_input_owned
    } else {
        line
    };

    let Ok(ops) = parse_state.parse_line(parse_input, ss) else {
        return Vec::new();
    };

    let mut tokens: Vec<TextMateToken> = Vec::new();
    let mut utf16_pos = 0u32;
    let original_is_crlf = line.ends_with("\r\n");
    let parse_len = parse_input.len();

    for (range, op) in ScopeRangeIterator::new(&ops, parse_input) {
        if scope_stack.apply(op).is_err() {
            continue;
        }
        if range.is_empty() {
            continue;
        }
        let slice = &parse_input[range.clone()];
        // Account for the extra '\r' before the trailing '\n' if the original line used CRLF.
        let mut slice_utf16 = slice.encode_utf16().count() as u32;
        if original_is_crlf && range.end == parse_len {
            slice_utf16 += 1;
        }

        if let Some(capture) = matchers.classify(&scope_stack.scopes) {
            if let Some(last) = tokens.last_mut() {
                if last.capture == capture && last.utf16_start + last.utf16_len == utf16_pos {
                    last.utf16_len += slice_utf16;
                    utf16_pos += slice_utf16;
                    continue;
                }
            }
            tokens.push(TextMateToken {
                utf16_start: utf16_pos,
                utf16_len: slice_utf16,
                capture,
            });
        }
        utf16_pos += slice_utf16;
    }

    tokens
}

fn utf16_to_byte_offset(s: &str, target_utf16: usize) -> usize {
    let mut utf16_acc = 0usize;
    for (byte_idx, ch) in s.char_indices() {
        if utf16_acc >= target_utf16 {
            return byte_idx;
        }
        utf16_acc += ch.len_utf16();
    }
    s.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_common_server_and_code_syntaxes() {
        assert_eq!(
            TextMateDocument::new("deploy.sh".into(), "".into()).syntax_name(),
            "Bourne Again Shell (bash)"
        );
        assert_eq!(
            TextMateDocument::new(".zshrc".into(), "".into()).syntax_name(),
            "Bourne Again Shell (bash)"
        );
        assert_eq!(
            TextMateDocument::new("Dockerfile".into(), "".into()).syntax_name(),
            "Dockerfile"
        );
        assert_eq!(
            TextMateDocument::new("Cargo.toml".into(), "".into()).syntax_name(),
            "TOML"
        );
        assert_eq!(
            TextMateDocument::new("docker-compose.yml".into(), "".into()).syntax_name(),
            "YAML"
        );
        assert_eq!(
            TextMateDocument::new("config.json".into(), "".into()).syntax_name(),
            "JSON"
        );
        assert_eq!(
            TextMateDocument::new("nginx.conf".into(), "".into()).syntax_name(),
            "nginx"
        );
        assert_eq!(
            TextMateDocument::new("my.service".into(), "".into()).syntax_name(),
            "INI"
        );
        assert_eq!(
            TextMateDocument::new("app.ts".into(), "".into()).syntax_name(),
            "TypeScript"
        );
        assert_eq!(
            TextMateDocument::new("script".into(), "#!/usr/bin/env python3\n".into()).syntax_name(),
            "Python"
        );
        assert_eq!(
            TextMateDocument::new("notes.txt".into(), "plain".into()).syntax_name(),
            "Plain Text"
        );
    }

    #[test]
    fn edit_edge_cases_empty_and_append_and_emoji() {
        let mut doc = TextMateDocument::new("app.py".into(), "".into());
        assert_eq!(doc.utf16_length(), 0);
        assert!(doc.query_highlights(0, 10).is_empty());

        let _ = doc.apply_edit(0, 0, "x = \"😀\"\n");
        assert_eq!(
            doc.utf16_length(),
            "x = \"😀\"\n".encode_utf16().count() as u64
        );
        let tokens = doc.query_highlights(0, doc.utf16_length());
        assert!(tokens.iter().any(|t| t.capture == TextMateCapture::String));

        // Append after trailing newline
        let eof = doc.utf16_length();
        let _ = doc.apply_edit(eof, 0, "y = 42");
        assert_eq!(
            doc.utf16_length(),
            "x = \"😀\"\ny = 42".encode_utf16().count() as u64
        );
        let tokens2 = doc.query_highlights(0, doc.utf16_length());
        assert!(tokens2.iter().any(|t| t.capture == TextMateCapture::Number));

        // Delete entire document
        let all_len = doc.utf16_length();
        let _ = doc.apply_edit(0, all_len, "");
        assert_eq!(doc.utf16_length(), 0);
        assert!(doc.query_highlights(0, 10).is_empty());
    }

    #[test]
    fn highlights_utf16_offsets_for_cjk_emoji_and_crlf() {
        let src = "// 你好 😀\r\nlet name = \"world\";\r\n";
        let mut doc = TextMateDocument::new("main.rs".into(), src.into());
        let len = doc.utf16_length();
        assert_eq!(len, src.encode_utf16().count() as u64);

        let tokens = doc.query_highlights(0, len);
        assert!(!tokens.is_empty());
        // Check invariants: sorted, non-overlapping, within bounds.
        let mut last_end = 0u64;
        for tok in &tokens {
            let start = tok.utf16_start as u64;
            let end = start + tok.utf16_len as u64;
            assert!(start >= last_end, "overlapping token: {tok:?}");
            assert!(end <= len, "out of bounds token: {tok:?} > {len}");
            last_end = end;
        }
        assert!(tokens.iter().any(|t| t.capture == TextMateCapture::Comment));
        assert!(tokens.iter().any(|t| t.capture == TextMateCapture::String));
    }

    #[test]
    fn incremental_edit_updates_offsets_and_multiline_state() {
        let initial = "let a = 1;\nlet b = 2;\n";
        let mut doc = TextMateDocument::new("test.rs".into(), initial.into());
        let _ = doc.query_highlights(0, doc.utf16_length());

        // Insert "/* " at start of line 0 -> turns both lines into comments.
        let inv = doc.apply_edit(0, 0, "/* ");
        assert_eq!(inv.location, 0);
        assert_eq!(inv.length, doc.utf16_length());

        let tokens = doc.query_highlights(0, doc.utf16_length());
        assert!(tokens.iter().all(|t| t.capture == TextMateCapture::Comment));

        // Close comment on line 0: "/* x */ "
        let inv2 = doc.apply_edit(3, 0, "x */ ");
        assert_eq!(inv2.location, 0);
        let tokens2 = doc.query_highlights(0, doc.utf16_length());
        assert!(tokens2
            .iter()
            .any(|t| t.capture == TextMateCapture::Comment));
        assert!(tokens2.iter().any(|t| t.capture == TextMateCapture::Number));
    }

    #[test]
    fn json_and_yaml_highlight_keys_and_values() {
        let mut json_doc = TextMateDocument::new(
            "config.json".into(),
            "{\"host\": \"example.com\", \"port\": 22, \"tls\": true}".into(),
        );
        let json_tokens = json_doc.query_highlights(0, json_doc.utf16_length());
        assert!(json_tokens
            .iter()
            .any(|t| t.capture == TextMateCapture::Property));
        assert!(json_tokens
            .iter()
            .any(|t| t.capture == TextMateCapture::String));
        assert!(json_tokens
            .iter()
            .any(|t| t.capture == TextMateCapture::Number));
        assert!(json_tokens
            .iter()
            .any(|t| t.capture == TextMateCapture::Boolean));

        let mut yaml_doc = TextMateDocument::new(
            "app.yml".into(),
            "server:\n  host: localhost # comment\n  port: 8080\n".into(),
        );
        let yaml_tokens = yaml_doc.query_highlights(0, yaml_doc.utf16_length());
        assert!(yaml_tokens
            .iter()
            .any(|t| t.capture == TextMateCapture::Comment));
        assert!(yaml_tokens
            .iter()
            .any(|t| t.capture == TextMateCapture::Number));
    }
}
