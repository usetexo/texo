use crate::protocol::{Attachment, Message, id};
use anyhow::{Result, bail};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::path::Path;

pub fn prepare(
    dir: &Path,
    text: String,
    images: Vec<Attachment>,
    files: Vec<Attachment>,
) -> Result<(Message, Value)> {
    if images.len() > 8 || files.len() > 16 {
        bail!("Too many attachments");
    }
    let mut message = Message::text("user", text.clone());
    let mut image_refs = vec![];
    let mut file_refs = vec![];
    let mut total = 0;
    // Validate all input before creating attachment files.
    let mut decoded = vec![];
    for (is_image, attachment) in images
        .into_iter()
        .map(|a| (true, a))
        .chain(files.into_iter().map(|a| (false, a)))
    {
        if attachment.name.len() > 256 || attachment.base64.len() > 8 * 1024 * 1024 {
            bail!("Attachment too large");
        }
        let bytes = STANDARD.decode(&attachment.base64)?;
        total += bytes.len();
        if total > 12 * 1024 * 1024 {
            bail!("Attachments exceed 12 MiB");
        }
        if is_image {
            let valid = match attachment.mime.as_str() {
                "image/png" => bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
                "image/jpeg" => bytes.starts_with(b"\xff\xd8\xff"),
                "image/gif" => bytes.starts_with(b"GIF8"),
                "image/webp" => bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP"),
                _ => false,
            };
            if !valid {
                bail!("Unsupported or invalid image (PNG, JPEG, GIF or WebP required)");
            }
        } else if attachment.mime == "application/pdf" {
            if !bytes.starts_with(b"%PDF-") || !bytes.windows(5).any(|v| v == b"%%EOF") {
                bail!("Invalid PDF attachment");
            }
        } else if bytes.len() > 512 * 1024 || std::str::from_utf8(&bytes).is_err() {
            bail!("File attachments must be UTF-8 text up to 512 KiB");
        }
        decoded.push((is_image, attachment, bytes));
    }
    if !decoded.is_empty() {
        std::fs::create_dir_all(dir.join("attachments"))?;
    }
    for (is_image, attachment, bytes) in decoded {
        let key = id("attachment");
        std::fs::write(dir.join("attachments").join(&key), &bytes)?;
        let reference =
            json!({"id":key,"name":attachment.name,"mime":attachment.mime,"size":bytes.len()});
        if is_image {
            image_refs.push(reference);
            message.images.push(attachment);
        } else {
            file_refs.push(reference);
            if attachment.mime == "application/pdf" {
                message.documents.push(attachment);
                continue;
            }
            message.text.push_str(&format!(
                "\n\n<attached_file name={:?}>\n{}\n</attached_file>",
                attachment.name,
                std::str::from_utf8(&bytes)?
            ));
        }
    }
    Ok((
        message,
        json!({"text":text,"images":image_refs,"files":file_refs}),
    ))
}
