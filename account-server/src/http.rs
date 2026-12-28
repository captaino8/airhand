//! Minimal, strict async HTTP/1.1 JSON/HTML server over plain TCP or TLS streams.

use std::collections::HashMap;
use std::io::SeekFrom;
use std::path::PathBuf;
use std::time::Duration;

use anyhow::{Result, bail};
use serde::Serialize;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncSeekExt, AsyncWrite, AsyncWriteExt};

const MAX_HEADER_BYTES: usize = 16 * 1024;
const MAX_BODY_BYTES: usize = 256 * 1024;
const READ_TIMEOUT: Duration = Duration::from_secs(10);
const WRITE_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug)]
pub struct HttpRequest {
    pub method: String,
    pub path: String,
    pub headers: HashMap<String, String>,
    pub body: Vec<u8>,
}

impl HttpRequest {
    pub fn bearer_token(&self) -> Option<&str> {
        let auth = self.headers.get("authorization")?;
        auth.strip_prefix("Bearer ")
            .or_else(|| auth.strip_prefix("bearer "))
            .map(str::trim)
            .filter(|s| !s.is_empty())
    }

    pub fn json<T: serde::de::DeserializeOwned>(&self) -> Result<T> {
        Ok(serde_json::from_slice(&self.body)?)
    }
}

#[derive(Debug)]
pub struct HttpResponse {
    pub status: u16,
    pub reason: &'static str,
    pub content_type: &'static str,
    pub cache_control: Option<&'static str>,
    pub etag: Option<String>,
    pub content_range: Option<String>,
    pub accept_ranges: bool,
    pub body: Vec<u8>,
    pub file_path: Option<PathBuf>,
    pub file_offset: u64,
    pub file_len: Option<u64>,
    pub head_only: bool,
}

impl HttpResponse {
    pub fn json<T: Serialize>(status: u16, value: &T) -> Self {
        let body = serde_json::to_vec(value).unwrap_or_else(|_| b"{}".to_vec());
        Self {
            status,
            reason: status_reason(status),
            content_type: "application/json; charset=utf-8",
            cache_control: None,
            etag: None,
            content_range: None,
            accept_ranges: false,
            body,
            file_path: None,
            file_offset: 0,
            file_len: None,
            head_only: false,
        }
    }

    pub fn html(html: &str) -> Self {
        Self {
            status: 200,
            reason: "OK",
            content_type: "text/html; charset=utf-8",
            cache_control: None,
            etag: None,
            content_range: None,
            accept_ranges: false,
            body: html.as_bytes().to_vec(),
            file_path: None,
            file_offset: 0,
            file_len: None,
            head_only: false,
        }
    }

    pub fn file(
        path: PathBuf,
        len: u64,
        content_type: &'static str,
        cache_control: &'static str,
        etag: Option<String>,
        range: Option<(u64, u64)>,
        head_only: bool,
    ) -> Self {
        match range {
            Some((start, end)) => {
                let slice_len = end.saturating_sub(start) + 1;
                Self {
                    status: 206,
                    reason: "Partial Content",
                    content_type,
                    cache_control: Some(cache_control),
                    etag,
                    content_range: Some(format!("bytes {start}-{end}/{len}")),
                    accept_ranges: true,
                    body: Vec::new(),
                    file_path: Some(path),
                    file_offset: start,
                    file_len: Some(slice_len),
                    head_only,
                }
            }
            None => Self {
                status: 200,
                reason: "OK",
                content_type,
                cache_control: Some(cache_control),
                etag,
                content_range: None,
                accept_ranges: true,
                body: Vec::new(),
                file_path: Some(path),
                file_offset: 0,
                file_len: Some(len),
                head_only,
            },
        }
    }

    pub fn not_modified(cache_control: &'static str, etag: String) -> Self {
        Self {
            status: 304,
            reason: "Not Modified",
            content_type: "text/plain; charset=utf-8",
            cache_control: Some(cache_control),
            etag: Some(etag),
            content_range: None,
            accept_ranges: true,
            body: Vec::new(),
            file_path: None,
            file_offset: 0,
            file_len: Some(0),
            head_only: true,
        }
    }

    pub fn range_not_satisfiable(total_len: u64) -> Self {
        Self {
            status: 416,
            reason: "Range Not Satisfiable",
            content_type: "text/plain; charset=utf-8",
            cache_control: None,
            etag: None,
            content_range: Some(format!("bytes */{total_len}")),
            accept_ranges: true,
            body: Vec::new(),
            file_path: None,
            file_offset: 0,
            file_len: Some(0),
            head_only: true,
        }
    }

    pub fn ok<T: Serialize>(value: &T) -> Self {
        Self::json(200, value)
    }

    pub fn error(status: u16, message: impl Into<String>) -> Self {
        Self::json(
            status,
            &serde_json::json!({ "error": message.into() }),
        )
    }

    pub fn no_content() -> Self {
        Self {
            status: 204,
            reason: "No Content",
            content_type: "text/plain; charset=utf-8",
            cache_control: None,
            etag: None,
            content_range: None,
            accept_ranges: false,
            body: Vec::new(),
            file_path: None,
            file_offset: 0,
            file_len: None,
            head_only: false,
        }
    }
}

fn status_reason(code: u16) -> &'static str {
    match code {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        206 => "Partial Content",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Payload Too Large",
        416 => "Range Not Satisfiable",
        _ => "Internal Server Error",
    }
}

pub async fn read_request<S: AsyncRead + Unpin>(stream: &mut S) -> Result<HttpRequest> {
    let mut buf = Vec::with_capacity(2048);
    let mut tmp = [0u8; 2048];
    let header_end = loop {
        let n = tokio::time::timeout(READ_TIMEOUT, stream.read(&mut tmp))
            .await
            .map_err(|_| anyhow::anyhow!("read timeout"))??;
        if n == 0 {
            bail!("connection closed");
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = find_subslice(&buf, b"\r\n\r\n") {
            break pos;
        }
        if buf.len() > MAX_HEADER_BYTES {
            bail!("headers too large");
        }
    };

    let head = std::str::from_utf8(&buf[..header_end])?;
    let mut lines = head.split("\r\n");
    let request_line = lines.next().ok_or_else(|| anyhow::anyhow!("empty request"))?;
    let mut parts = request_line.split_whitespace();
    let method = parts
        .next()
        .ok_or_else(|| anyhow::anyhow!("missing method"))?
        .to_ascii_uppercase();
    let raw_target = parts
        .next()
        .ok_or_else(|| anyhow::anyhow!("missing path"))?;
    let path = raw_target
        .split('?')
        .next()
        .unwrap_or(raw_target)
        .to_owned();

    let mut headers = HashMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_owned());
        }
    }

    let content_len: usize = headers
        .get("content-length")
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    if content_len > MAX_BODY_BYTES {
        bail!("body too large");
    }

    let body_start = header_end + 4;
    let mut body = buf[body_start..].to_vec();
    while body.len() < content_len {
        let n = tokio::time::timeout(READ_TIMEOUT, stream.read(&mut tmp))
            .await
            .map_err(|_| anyhow::anyhow!("body read timeout"))??;
        if n == 0 {
            bail!("unexpected EOF while reading body");
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(content_len);

    Ok(HttpRequest {
        method,
        path,
        headers,
        body,
    })
}

pub async fn write_response<S: AsyncWrite + Unpin>(stream: &mut S, resp: &HttpResponse) -> Result<()> {
    let content_len = resp.file_len.unwrap_or(resp.body.len() as u64);
    let mut extra = String::new();
    if let Some(cc) = resp.cache_control {
        extra.push_str(&format!("Cache-Control: {cc}\r\n"));
    }
    if let Some(ref etag) = resp.etag {
        extra.push_str(&format!("ETag: {etag}\r\n"));
    }
    if resp.accept_ranges {
        extra.push_str("Accept-Ranges: bytes\r\n");
    }
    if let Some(ref cr) = resp.content_range {
        extra.push_str(&format!("Content-Range: {cr}\r\n"));
    }
    let head = format!(
        "HTTP/1.1 {} {}\r\n\
         Content-Type: {}\r\n\
         Content-Length: {}\r\n\
         {}\
         Access-Control-Allow-Origin: *\r\n\
         Access-Control-Allow-Headers: Authorization, Content-Type, Range, If-None-Match\r\n\
         Access-Control-Allow-Methods: GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS\r\n\
         Connection: close\r\n\r\n",
        resp.status,
        resp.reason,
        resp.content_type,
        content_len,
        extra,
    );
    tokio::time::timeout(WRITE_TIMEOUT, stream.write_all(head.as_bytes()))
        .await
        .map_err(|_| anyhow::anyhow!("response header write timeout"))??;
    if !resp.head_only {
        if let Some(ref path) = resp.file_path {
            let mut file = tokio::fs::File::open(path).await?;
            if resp.file_offset > 0 {
                file.seek(SeekFrom::Start(resp.file_offset)).await?;
            }
            let mut remaining = content_len;
            let mut buf = vec![0u8; 64 * 1024];
            while remaining > 0 {
                let want = (remaining as usize).min(buf.len());
                let n = file.read(&mut buf[..want]).await?;
                if n == 0 {
                    break;
                }
                tokio::time::timeout(WRITE_TIMEOUT, stream.write_all(&buf[..n]))
                    .await
                    .map_err(|_| anyhow::anyhow!("file stream write timeout"))??;
                remaining -= n as u64;
            }
        } else if !resp.body.is_empty() {
            tokio::time::timeout(WRITE_TIMEOUT, stream.write_all(&resp.body))
                .await
                .map_err(|_| anyhow::anyhow!("response body write timeout"))??;
        }
    }
    tokio::time::timeout(WRITE_TIMEOUT, stream.flush())
        .await
        .map_err(|_| anyhow::anyhow!("response flush timeout"))??;
    Ok(())
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|w| w == needle)
}
