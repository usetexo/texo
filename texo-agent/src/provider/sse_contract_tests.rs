use super::Sse;

fn fragmented(wire: &[u8], chunk: usize) -> Vec<String> {
    let mut parser = Sse::default();
    wire.chunks(chunk).flat_map(|part| parser.feed(part).unwrap()).collect()
}

#[test]
fn equivalent_line_endings_and_all_chunk_boundaries() {
    for end in ["\n", "\r\n", "\r"] {
        let wire = format!("data: 你好{end}{end}data:second{end}{end}");
        for chunk in 1..=wire.len() {
            assert_eq!(fragmented(wire.as_bytes(), chunk), ["你好", "second"], "end={end:?} chunk={chunk}");
        }
    }
}

#[test]
fn mixed_endings_and_split_crlf_do_not_add_blank_events() {
    let wire = b"data: first\r\ndata: second\rdata:third\n\r\ndata: fourth\r\n\r\n";
    for chunk in 1..=wire.len() {
        assert_eq!(fragmented(wire, chunk), ["first\nsecond\nthird", "fourth"]);
    }
}

#[test]
fn one_initial_bom_is_ignored_even_when_split() {
    for end in ["\n", "\r\n", "\r"] {
        let wire = format!("\u{feff}data: 你好{end}{end}");
        for chunk in 1..=wire.len() {
            assert_eq!(fragmented(wire.as_bytes(), chunk), ["你好"]);
        }
    }
}

#[test]
fn later_bom_and_whitespace_are_payload_not_normalized() {
    let wire = "data: \u{feff}保留  \n\n\u{feff}data: ignored\n\ndata:  leading\ndata:\tleading-tab\n\n";
    assert_eq!(fragmented(wire.as_bytes(), 1), ["\u{feff}保留  ", " leading\n\tleading-tab"]);
    assert!(fragmented("\u{feff}\u{feff}data: ignored\n\n".as_bytes(), 1).is_empty());
}

#[test]
fn comments_unknown_fields_case_and_bare_data_follow_field_rules() {
    let wire = b": comment\nData: ignored\nmetadata: ignored\ndata\ndata:\ndata: value\n\n";
    assert_eq!(fragmented(wire, 1), ["\n\nvalue"]);
    assert_eq!(fragmented(b"data\n\n", 1), [""]);
}

#[test]
fn eof_does_not_dispatch_an_unterminated_event() {
    for end in ["\n", "\r\n", "\r"] {
        let wire = format!("data: committed{end}{end}data: draft{end}");
        assert_eq!(fragmented(wire.as_bytes(), 1), ["committed"]);
    }
    assert!(fragmented(b"data: draft", 1).is_empty());
}

#[test]
fn line_limit_is_independent_of_http_packet_size() {
    let payload = "x".repeat(600_000);
    let wire = format!("data: {payload}\n\ndata: {payload}\n\n");
    assert_eq!(fragmented(wire.as_bytes(), wire.len()), [payload.clone(), payload]);
}

#[test]
fn overlong_line_is_rejected_across_fragments() {
    let mut parser = Sse::default();
    assert!(parser.feed(b"data: ").unwrap().is_empty());
    for _ in 0..1023 { assert!(parser.feed(&[b'x'; 1024]).unwrap().is_empty()); }
    assert!(parser.feed(&[b'x'; 1024]).is_err());
}

#[test]
fn invalid_utf8_is_still_rejected_without_payload_repair() {
    assert!(Sse::default().feed(b"data: \xff\n\n").is_err());
}
