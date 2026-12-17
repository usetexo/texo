use super::*;

#[test]
fn paginated_references_resolve_without_marking_unread_text_as_read() {
    let html = format!(
        "<main><a href='/first'>First source</a><p>{}</p><a href='/last'>Unread source</a></main>",
        "完整证据。".repeat(3000)
    );
    let page = extract(
        html.as_bytes(),
        &reqwest::Url::parse("https://example.org/news").unwrap(),
    )
    .unwrap();
    let first = page.result("https://example.org/news", 0);
    assert_eq!(
        first["links"],
        json!([{"reference":1,"url":"https://example.org/first"}])
    );
    assert_eq!(first["links_truncated"], false);
    assert_eq!(first["read_status"], "partial_text");
    assert!(
        !first["text"]
            .as_str()
            .unwrap()
            .contains("https://example.org/first")
    );
    assert!(!first["text"].as_str().unwrap().contains("Unread source"));
    let mut restored = String::new();
    let mut start = 0;
    loop {
        let part = page.result("https://example.org/news", start);
        restored.push_str(part["text"].as_str().unwrap());
        if let Some(next) = part["next_start_char"].as_u64() {
            start = next as usize;
        } else {
            break;
        }
    }
    assert_eq!(restored, page.text);
    assert_eq!(
        page.result("https://example.org/news", usize::MAX)["links"],
        json!([])
    );
}

#[test]
fn references_split_at_page_edges_are_resolved_and_metadata_is_bounded() {
    let text = "abc[123]def\n[123]: https://example.org/source\n";
    for (start, end) in [(0, 5), (5, 10)] {
        assert_eq!(
            page_links(text, start, end).0,
            vec![json!({"reference":123,"url":"https://example.org/source"})]
        );
    }
    assert!(page_links(text, 0, 3).0.is_empty());
    let text = format!(
        "[1] [2]\n[1]: https://example.org/{}\n[2]: https://example.org/short",
        "x".repeat(LINK_BYTES)
    );
    let (links, truncated) = page_links(&text, 0, 7);
    assert!(truncated);
    assert_eq!(
        links,
        vec![json!({"reference":2,"url":"https://example.org/short"})]
    );
}

#[tokio::test]
async fn timeout_covers_redirects_and_body_and_preserves_observed_status() {
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/start", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut first, _) = listener.accept().await.unwrap();
        let _ = first.read(&mut [0u8; 4096]).await.unwrap();
        tokio::time::sleep(Duration::from_millis(650)).await;
        first.write_all(b"HTTP/1.1 302 Found\r\nLocation: /final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await.unwrap();
        drop(first);
        let (mut second, _) = listener.accept().await.unwrap();
        let _ = second.read(&mut [0u8; 4096]).await.unwrap();
        second
            .write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 100\r\n\r\n<p>",
            )
            .await
            .unwrap();
        // Each hop/body would finish within 1s on its own; only a shared budget
        // times out. The advertised 100-byte body includes the earlier <p>.
        tokio::time::sleep(Duration::from_millis(650)).await;
        let _ = second.write_all(&[b'x'; 97]).await;
    });
    let result = fetch(&url, 0, 1, None).await.unwrap();
    server.abort();
    assert_eq!(result["error_code"], "web_fetch_timeout");
    assert_eq!(result["http_status"], 200);
    assert_eq!(result["failure_stage"], "response_body");
    assert_eq!(result["requested_url"], url);
    assert!(result["url"].as_str().unwrap().ends_with("/final"));
    assert_eq!(result["read_status"], "fetch_failed");
    assert!(result.get("text").is_none());
}

#[test]
fn public_rule_excludes_credentials_local_networks_and_query_payloads() {
    for url in [
        "https://example.com/news",
        "https://news.example.com/2026/10/%E6%96%B0%E9%97%BB",
        "https://8.8.8.8/",
    ] {
        assert!(public_url(url), "{url}");
    }
    for url in [
        "file:///tmp/file",
        "http://example.com/",
        "https://u:p@example.com/",
        "https://example.com/?token=secret",
        "https://example.com/#secret",
        "https://example.com:8443/",
        "https://localhost/",
        "https://host.local/",
        "https://host.internal./",
        "https://10.0.0.1/",
        "https://127.1/",
        "https://169.254.169.254/",
        "https://100.64.0.1/",
        "https://192.0.2.1/",
        "https://[::1]/",
        "https://[::ffff:127.0.0.1]/",
        "https://[2001:db8::1]/",
        "https://[3fff::1]/",
    ] {
        assert!(!public_url(url), "{url}");
    }
}

#[test]
fn article_preserves_dates_evidence_links_and_removes_site_noise() {
    let html = format!(
        r#"<html><head><meta property="og:title" content="A finding"><meta property="article:published_time" content="2026-10-10T08:00:00Z"></head><body><nav><a href="/menu">MENU_NOISE</a></nav><main><article><header><h1>A finding</h1><time>10 October</time><p>By Author</p></header><p>{}</p><blockquote>Only a preliminary result.</blockquote><a href="../study">Original study</a><div class="social-share">SHARE_NOISE</div></article><aside>RELATED_NOISE</aside></main><footer class="site-footer">FOOTER_NOISE</footer></body></html>"#,
        "Evidence, with caveats. ".repeat(30)
    );
    let page = extract(
        html.as_bytes(),
        &reqwest::Url::parse("https://example.com/news/item").unwrap(),
    )
    .unwrap();
    assert_eq!(page.extraction, "article");
    assert_eq!(page.title.as_deref(), Some("A finding"));
    assert_eq!(page.published_at.as_deref(), Some("2026-10-10T08:00:00Z"));
    assert!(page.text.contains("By Author") && page.text.contains("preliminary result"));
    assert!(page.text.contains("https://example.com/study"));
    assert!(!page.text.contains("NOISE"));
}

#[test]
fn listing_preserves_multiple_articles_and_unknown_publication_date() {
    let html = format!(
        "<body><main><h1>Latest</h1><article>{}</article><article>{}</article></main></body>",
        "First story ".repeat(30),
        "Second story ".repeat(30)
    );
    let page = extract(
        html.as_bytes(),
        &reqwest::Url::parse("https://example.com").unwrap(),
    )
    .unwrap();
    assert_eq!(page.extraction, "main");
    assert!(page.text.contains("First story") && page.text.contains("Second story"));
    assert!(page.published_at.is_none());
}

#[test]
fn fallback_and_unicode_continuation_preserve_all_text() {
    let html = format!(
        "<body><main></main><h1>Plain page</h1><p>{}</p><a href='/source'>Evidence</a></body>",
        "完整中文证据。".repeat(3000)
    );
    let page = extract(
        html.as_bytes(),
        &reqwest::Url::parse("https://example.com/item").unwrap(),
    )
    .unwrap();
    assert_eq!(page.extraction, "page");
    let mut offset = 0;
    let mut restored = String::new();
    loop {
        let result = page.result("https://example.com/item", offset);
        restored.push_str(result["text"].as_str().unwrap());
        if result["truncated"] == false {
            break;
        }
        let next = result["next_start_char"].as_u64().unwrap() as usize;
        assert!(next > offset);
        offset = next;
    }
    assert_eq!(restored, page.text);
    assert!(restored.contains("https://example.com/source"));
    assert_eq!(page.result("https://example.com", usize::MAX)["text"], "");
}

#[test]
#[ignore = "optional local HTML corpus; no network or model calls"]
fn corpus_extraction() {
    let dir = std::env::var("TEXO_WEB_CORPUS")
        .expect("set TEXO_WEB_CORPUS to diagnostic artifacts directory");
    let trace = std::fs::read_to_string(
        std::path::Path::new(&dir)
            .parent()
            .unwrap()
            .join("trace.jsonl"),
    )
    .unwrap();
    let successful: std::collections::HashMap<String, String> = trace
        .lines()
        .filter_map(|line| {
            let record: Value = serde_json::from_str(line).ok()?;
            if record["kind"] != "web_fetch_response" || record["data"]["status"] != 200 {
                return None;
            }
            Some((
                std::path::Path::new(record["data"]["artifact"].as_str()?)
                    .file_name()?
                    .to_str()?
                    .into(),
                record["data"]["url"].as_str()?.into(),
            ))
        })
        .collect();
    let (mut before, mut after, mut count) = (0, 0, 0);
    let (mut first_before, mut first_after) = (0, 0);
    let mut first_24k = 0;
    let (mut link_count, mut link_bytes, mut truncated_maps) = (0, 0, 0);
    for entry in std::fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        if !path
            .file_name()
            .unwrap()
            .to_string_lossy()
            .starts_with("web-fetch-")
        {
            continue;
        }
        let Some(url) = successful.get(path.file_name().unwrap().to_str().unwrap()) else {
            continue;
        };
        let url = reqwest::Url::parse(url).unwrap();
        let bytes = std::fs::read(&path).unwrap();
        if !String::from_utf8_lossy(&bytes)
            .to_ascii_lowercase()
            .contains("<html")
        {
            continue;
        }
        let old = html2text::config::plain()
            .allow_width_overflow()
            .no_link_wrapping()
            .string_from_read(&bytes[..], 120)
            .unwrap();
        if old.trim().is_empty() {
            continue;
        }
        let page = extract(&bytes, &url).unwrap();
        assert!(!page.text.trim().is_empty(), "{}", path.display());
        first_before += crate::tools::clip(&old).len();
        let mut prior_end = (24 * 1024).min(page.text.len());
        while !page.text.is_char_boundary(prior_end) {
            prior_end -= 1;
        }
        first_24k += prior_end;
        let first = page.result(url.as_str(), 0);
        first_after += first["text"].as_str().unwrap().len();
        let links = first["links"].as_array().unwrap();
        link_count += links.len();
        link_bytes += first["links"].to_string().len();
        truncated_maps += usize::from(first["links_truncated"] == true);
        before += old.len();
        after += page.text.len();
        count += 1;
        println!(
            "{}: {} -> {} bytes ({})",
            path.file_name().unwrap().to_string_lossy(),
            old.len(),
            page.text.len(),
            page.extraction
        );
        println!(
            "  {url}: first-fragment links={}, metadata={} bytes, links_truncated={}",
            links.len(),
            first["links"].to_string().len(),
            first["links_truncated"]
        );
    }
    println!(
        "Corpus: {count} pages, {before} -> {after} bytes; first page text {first_before} -> {first_after} bytes"
    );
    println!("Same extraction, first-page 24 KiB vs 8 KiB: {first_24k} -> {first_after} bytes");
    println!("Link maps: {link_count} links, {link_bytes} bytes, {truncated_maps} truncated maps");
    assert!(count > 0 && after < before);
}

#[tokio::test]
#[ignore = "optional public HTTPS fetch; no credentials or model calls"]
async fn live_public_fetch() {
    let client = match public_client("https://example.com/").await {
        Ok(client) => Some(client),
        Err(error) => {
            println!(
                "Public route unavailable ({error}); exercising the explicitly reviewed fallback route"
            );
            None
        }
    };
    let result = fetch("https://example.com/", 0, DEFAULT_TIMEOUT_SECONDS, client)
        .await
        .unwrap();
    assert_eq!(result["ok"], true);
    println!(
        "Fetched title={}, extraction={}, text prefix={}",
        result["title"],
        result["extraction"],
        result["text"]
            .as_str()
            .unwrap()
            .chars()
            .take(300)
            .collect::<String>()
    );
    assert!(
        result["text"]
            .as_str()
            .unwrap()
            .contains("documentation examples")
    );
    assert_eq!(result["url"], "https://example.com/");
}

#[test]
fn document_title_is_preserved_without_guessing_publication_from_generic_date() {
    let page = extract(b"<html><head><title>Original title</title><meta name='date' content='2026-10-10'></head><body><p>Readable evidence.</p></body></html>", &reqwest::Url::parse("https://example.com/").unwrap()).unwrap();
    assert_eq!(page.title.as_deref(), Some("Original title"));
    assert!(page.published_at.is_none());
}
