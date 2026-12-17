//! Bounded public-page reads with conservative main-content extraction.
use anyhow::{Context, Result, bail};
use html2text::{Element, Handle, RcDom};
use serde_json::{Value, json};
use std::{net::IpAddr, time::Duration};

const PAGE_BYTES: usize = 8 * 1024;
const LINK_BYTES: usize = 16 * 1024;
pub const DEFAULT_TIMEOUT_SECONDS: u64 = 10;

/// Only ordinary public HTTPS reads use the deterministic Auto rule. Queries,
/// credentials, nonstandard ports and local names retain the existing review path.
pub fn public_url(url: &str) -> bool {
    let Ok(url) = reqwest::Url::parse(url) else {
        return false;
    };
    if url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || url.port_or_known_default() != Some(443)
    {
        return false;
    }
    let Some(host) = url.host_str() else {
        return false;
    };
    if let Ok(ip) = host.trim_matches(['[', ']']).parse::<IpAddr>() {
        return public_ip(ip);
    }
    let host = host.trim_end_matches('.');
    host.contains('.')
        && ![
            "localhost",
            "local",
            "internal",
            "home",
            "lan",
            "test",
            "invalid",
        ]
        .iter()
        .any(|suffix| host == *suffix || host.ends_with(&format!(".{suffix}")))
}

/// A configured proxy owns DNS/routing. Keep that user-selected route on the
/// reviewed path instead of silently bypassing it for automatic public reads.
pub fn automatic_url(url: &str) -> bool {
    public_url(url)
        && !["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"]
            .iter()
            .any(|key| std::env::var_os(key).is_some_and(|value| !value.is_empty()))
}

fn public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            let [a, b, _, _] = ip.octets();
            !ip.is_private()
                && !ip.is_loopback()
                && !ip.is_link_local()
                && !ip.is_broadcast()
                && !ip.is_documentation()
                && !ip.is_unspecified()
                && !ip.is_multicast()
                && a != 0
                && a < 240
                && !(a == 100 && (64..=127).contains(&b))
                && !(a == 198 && (18..=19).contains(&b))
                && !(a == 192 && b == 0)
        }
        IpAddr::V6(ip) => {
            // Limit automatic reads to native global unicast; no mapped/NAT64,
            // unique-local, link-local or transition addresses.
            let s = ip.segments();
            (s[0] & 0xe000) == 0x2000
                && s[0] != 0x2002
                && !(s[0] == 0x3fff && s[1] < 0x1000)
                && !(s[0] == 0x2001 && (s[1] < 0x200 || s[1] == 0xdb8))
        }
    }
}

async fn client(url: &reqwest::Url, public_only: bool) -> Result<reqwest::Client> {
    let mut builder = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .user_agent(concat!("texo-agent/", env!("CARGO_PKG_VERSION")))
        .redirect(reqwest::redirect::Policy::none());
    if public_only {
        if !public_url(url.as_str()) {
            bail!("URL requires separate permission review");
        }
        let host = url.host_str().context("Missing host")?;
        let addrs: Vec<_> = tokio::time::timeout(
            Duration::from_secs(10),
            tokio::net::lookup_host((host.trim_matches(['[', ']']), 443)),
        )
        .await??
        .collect();
        if let Some(trace) = crate::trace::current() {
            trace.record(
                "public_web_address_check",
                json!({
                    "host":host,"route":"direct_pinned_dns",
                    "addresses":addrs.iter().map(|a| a.ip().to_string()).collect::<Vec<_>>(),
                    "allowed":!addrs.is_empty() && addrs.iter().all(|a| public_ip(a.ip()))
                }),
            )?;
        }
        if addrs.is_empty() || addrs.iter().any(|a| !public_ip(a.ip())) {
            bail!("Public-web approval does not authorize private or reserved network addresses");
        }
        // Pin the checked DNS result and avoid a proxy resolving the name again.
        builder = builder.no_proxy().resolve_to_addrs(host, &addrs);
    }
    Ok(builder.build()?)
}

pub async fn public_client(url: &str) -> Result<reqwest::Client> {
    client(&reqwest::Url::parse(url)?, true).await
}

pub async fn fetch(
    url: &str,
    start_char: usize,
    timeout_seconds: u64,
    prepared_public_client: Option<reqwest::Client>,
) -> Result<Value> {
    if !(1..=30).contains(&timeout_seconds) {
        bail!("timeout_seconds must be an integer between 1 and 30");
    }
    let mut progress = json!({"url":url,"failure_stage":"validation","http_status":null});
    // One budget across redirects and body reads, starting after authorization.
    let result = tokio::time::timeout(
        Duration::from_secs(timeout_seconds),
        fetch_inner(url, start_char, prepared_public_client, &mut progress),
    )
    .await;
    let timed_out = result.is_err();
    let result = result.unwrap_or_else(|_| Err(anyhow::anyhow!(
        "Page read exceeded {timeout_seconds}s. Use another source; increase timeout_seconds (up to 30) only if this source is essential."
    )));
    let mut value = match result {
        Ok(value) => value,
        Err(error) => json!({"ok":false,"error_code":"web_fetch_failed",
            "error":format!("{error:#}"),"url":progress["url"],
            "failure_stage":progress["failure_stage"],"read_status":"fetch_failed"}),
    };
    value["requested_url"] = url.into();
    value["http_status"] = progress["http_status"].clone();
    value["timeout_seconds"] = timeout_seconds.into();
    if timed_out {
        value["error_code"] = "web_fetch_timeout".into();
    }
    Ok(value)
}

async fn fetch_inner(
    url: &str,
    start_char: usize,
    prepared_public_client: Option<reqwest::Client>,
    progress: &mut Value,
) -> Result<Value> {
    let mut parsed = reqwest::Url::parse(url)?;
    if !matches!(parsed.scheme(), "http" | "https")
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        bail!("Expected HTTP(S) URL without credentials");
    }
    let origin = parsed.origin();
    let public_only = prepared_public_client.is_some();
    progress["failure_stage"] = "client_setup".into();
    let client = match prepared_public_client {
        Some(client) => client,
        None => client(&parsed, false).await?,
    };
    for redirects in 0..=5 {
        progress["url"] = parsed.as_str().into();
        progress["http_status"] = Value::Null;
        progress["failure_stage"] = "request".into();
        let mut response = client.get(parsed.clone()).send().await?;
        let status = response.status();
        progress["http_status"] = status.as_u16().into();
        progress["failure_stage"] = "redirect".into();
        if status.is_redirection() {
            let location = response
                .headers()
                .get("location")
                .context("Redirect has no Location")?
                .to_str()?;
            let next = parsed.join(location)?;
            if redirects == 5 {
                bail!("Too many redirects");
            }
            if next.origin() != origin
                || !next.username().is_empty()
                || next.password().is_some()
                || (public_only && !public_url(next.as_str()))
            {
                bail!(
                    "Page redirects to another origin or approval scope: {next}. Request approval for that URL separately."
                );
            }
            if let Some(trace) = crate::trace::current() {
                trace.record(
                    "web_fetch_redirect",
                    json!({"url":parsed.as_str(),"next":next.as_str(),"status":status.as_u16()}),
                )?;
            }
            parsed = next;
            continue;
        }
        let html = response
            .headers()
            .get("content-type")
            .and_then(|h| h.to_str().ok())
            .is_some_and(|h| h.contains("text/html") || h.contains("application/xhtml"));
        progress["failure_stage"] = "response_body".into();
        let mut bytes = vec![];
        while let Some(chunk) = response.chunk().await? {
            bytes.extend_from_slice(&chunk);
            if bytes.len() > 2 * 1024 * 1024 {
                bail!("Fetch response exceeds 2 MiB");
            }
        }
        if let Some(trace) = crate::trace::current() {
            let path = trace.artifact(
                &format!("{}-response.txt", crate::protocol::id("web-fetch")),
                &bytes,
            )?;
            trace.record(
                "web_fetch_response",
                json!({"url":parsed.as_str(),"status":status.as_u16(),"artifact":path}),
            )?;
        }
        if !status.is_success() {
            progress["failure_stage"] = "http_status".into();
            bail!(
                "Fetch returned HTTP {status}. Try a different source; do not repeatedly retry blocked pages."
            );
        }
        progress["failure_stage"] = "extraction".into();
        let page = if html {
            extract(&bytes, &parsed)?
        } else {
            Page {
                text: std::str::from_utf8(&bytes)
                    .context("Expected UTF-8 response")?
                    .into(),
                title: None,
                published_at: None,
                extraction: "source",
            }
        };
        return Ok(page.result(parsed.as_str(), start_char));
    }
    bail!("Too many redirects")
}

struct Page {
    text: String,
    title: Option<String>,
    published_at: Option<String>,
    extraction: &'static str,
}
impl Page {
    fn result(&self, url: &str, start_char: usize) -> Value {
        let start = self
            .text
            .char_indices()
            .nth(start_char)
            .map(|(i, _)| i)
            .unwrap_or(self.text.len());
        let mut end = (start + PAGE_BYTES).min(self.text.len());
        while !self.text.is_char_boundary(end) {
            end -= 1;
        }
        let text = &self.text[start..end];
        let truncated = end < self.text.len();
        let source_chars = self.text.chars().count();
        let start_char = start_char.min(source_chars);
        let end_char = start_char + text.chars().count();
        use sha2::{Digest, Sha256};
        let content_id = format!("{:x}", Sha256::digest(self.text.as_bytes()));
        let (links, links_truncated) = if self.extraction == "source" {
            (vec![], false)
        } else {
            page_links(&self.text, start, end)
        };
        json!({"ok":true,"url":url,"text":text,"format":if self.extraction == "source" {"source"} else {"text"},"untrusted":true,
            "links":links,"links_truncated":links_truncated,
            "evidence_type":"fetched_page","extraction":self.extraction,"title":self.title,
            "published_at":self.published_at,"retrieved_at_ms":crate::trace::now_ms(),
            "start_char":start_char,"end_char":end_char,"truncated":truncated,
            "source_text_bytes":self.text.len(),"source_chars":source_chars,"content_id":content_id,
            "read_status":if source_chars == 0 {"empty_text"} else if start_char == 0 && !truncated {"complete_extracted_text"} else {"partial_text"},
            "next_start_char":if truncated {Some(end_char)} else {None}})
    }
}

/// html2text puts URL definitions at the end of the document. Resolve references
/// touching this fragment without moving text or inflating its read coverage.
fn page_links(text: &str, start: usize, end: usize) -> (Vec<Value>, bool) {
    use std::collections::{BTreeSet, HashMap};
    if start == end {
        return (vec![], false);
    }
    let definitions: HashMap<usize, &str> = text
        .lines()
        .filter_map(|line| {
            let (reference, url) = line.strip_prefix('[')?.split_once("]: ")?;
            let reference = reference.parse().ok()?;
            let parsed = reqwest::Url::parse(url).ok()?;
            (matches!(parsed.scheme(), "https" | "http") && parsed.host_str().is_some())
                .then_some((reference, url))
        })
        .collect();
    let references: BTreeSet<usize> = text
        .match_indices('[')
        .filter_map(|(offset, _)| {
            if offset >= end {
                return None;
            }
            let digits = text[offset + 1..]
                .bytes()
                .take_while(u8::is_ascii_digit)
                .count();
            let close = offset + 1 + digits;
            if digits == 0 || close < start || text.as_bytes().get(close) != Some(&b']') {
                return None;
            }
            text[offset + 1..close].parse().ok()
        })
        .collect();
    let mut links = vec![];
    let mut bytes = 2; // JSON array brackets, plus commas between entries below.
    let mut truncated = false;
    for reference in references {
        if let Some(url) = definitions.get(&reference) {
            let link = json!({"reference":reference,"url":url});
            let size = link.to_string().len() + usize::from(!links.is_empty());
            if bytes + size > LINK_BYTES {
                truncated = true;
                continue;
            }
            bytes += size;
            links.push(link);
        }
    }
    (links, truncated)
}

fn attribute(node: &Handle, key: &str) -> Option<String> {
    if let Element { attrs, .. } = &node.data {
        attrs
            .borrow()
            .iter()
            .find(|a| a.name.local.as_ref() == key)
            .map(|a| a.value.to_string())
    } else {
        None
    }
}
fn tag(node: &Handle) -> &str {
    if let Element { name, .. } = &node.data {
        name.local.as_ref()
    } else {
        ""
    }
}
fn noise(node: &Handle) -> bool {
    matches!(
        tag(node),
        "nav" | "aside" | "script" | "style" | "svg" | "form" | "button" | "noscript" | "template"
    ) || matches!(
        attribute(node, "role").as_deref(),
        Some("navigation" | "banner" | "contentinfo")
    ) || attribute(node, "aria-hidden").as_deref() == Some("true")
        || attribute(node, "hidden").is_some()
        || ["id", "class"].iter().any(|key| {
            attribute(node, key).is_some_and(|value| {
                value.split_ascii_whitespace().any(|v| {
                    matches!(
                        v,
                        "site-header"
                            | "site-footer"
                            | "related-posts"
                            | "related-articles"
                            | "social-share"
                            | "cookie-banner"
                    )
                })
            })
        })
}
fn render(node: Handle) -> Result<String> {
    let dom = RcDom {
        document: node,
        ..RcDom::default()
    };
    let config = html2text::config::plain()
        .allow_width_overflow()
        .no_link_wrapping();
    let tree = match config.dom_to_render_tree(&dom) {
        Ok(tree) => tree,
        Err(html2text::Error::Fail) => return Ok(String::new()),
        Err(error) => return Err(error.into()),
    };
    Ok(config.render_to_string(tree, 120)?)
}

fn extract(bytes: &[u8], url: &reqwest::Url) -> Result<Page> {
    let dom = html2text::config::plain()
        .parse_html(bytes)
        .context("Cannot parse HTML")?;
    let mut stack = vec![dom.document.clone()];
    let mut articles = vec![];
    let mut mains = vec![];
    let mut bodies = vec![];
    let mut headings = vec![];
    let mut title = None;
    let mut document_title = None;
    let mut published_at = None;
    while let Some(node) = stack.pop() {
        if tag(&node) == "title" && document_title.is_none() {
            let parts: Result<Vec<String>> = node
                .children
                .borrow()
                .iter()
                .map(|child| render(child.clone()))
                .collect();
            let text = parts?.join("");
            if !text.trim().is_empty() {
                document_title = Some(text.trim().to_owned());
            }
        }
        if tag(&node) == "meta" {
            let key = attribute(&node, "property")
                .or_else(|| attribute(&node, "name"))
                .unwrap_or_default()
                .to_ascii_lowercase();
            match key.as_str() {
                "og:title" | "twitter:title" if title.is_none() => {
                    title = attribute(&node, "content")
                }
                "article:published_time" | "datepublished" | "pubdate"
                    if published_at.is_none() =>
                {
                    published_at = attribute(&node, "content")
                }
                _ => {}
            }
        }
        // Resolve retained relative links against the actual fetched page, not an
        // untrusted <base> tag. No linked resource is fetched implicitly.
        if let Element { attrs, .. } = &node.data {
            for attr in attrs.borrow_mut().iter_mut() {
                if attr.name.local.as_ref() == "href"
                    && let Ok(link) = url.join(&attr.value)
                    && matches!(link.scheme(), "http" | "https")
                {
                    attr.value = link.as_str().into();
                }
            }
        }
        match tag(&node) {
            "article" => articles.push(node.clone()),
            "main" => mains.push(node.clone()),
            "body" => bodies.push(node.clone()),
            "h1" => headings.push(node.clone()),
            _ if attribute(&node, "role").as_deref() == Some("main") => mains.push(node.clone()),
            _ => {}
        }
        node.children.borrow_mut().retain(|child| !noise(child));
        stack.extend(node.children.borrow().iter().rev().cloned());
    }
    if title.is_none()
        && let Some(heading) = headings.first()
    {
        title = Some(
            render(heading.clone())?
                .trim()
                .trim_start_matches('#')
                .trim()
                .into(),
        );
    }
    if title.is_none() {
        title = document_title;
    }
    let fallback = bodies.first().unwrap_or(&dom.document).clone();
    let (node, extraction) =
        if articles.len() == 1 && render(articles[0].clone())?.chars().count() >= 200 {
            (articles[0].clone(), "article")
        } else if mains.len() == 1 {
            (mains[0].clone(), "main")
        } else {
            (fallback.clone(), "page")
        };
    let text = render(node)?;
    // Empty semantic wrappers are common in JS shells; keep readable fallback.
    let (text, extraction) = if text.trim().is_empty() {
        (render(fallback)?, "page")
    } else {
        (text, extraction)
    };
    Ok(Page {
        text,
        title: title.filter(|value| value.len() <= 1024),
        published_at: published_at.filter(|value| value.len() <= 128),
        extraction,
    })
}

#[cfg(test)]
mod tests;
