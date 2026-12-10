//! Watches the CUPS virtual PDF printer spool directory (`print-spool`) and
//! automatically streams completed print jobs (`FilePurpose::Print`) to the
//! active controlling client.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use nya_proto::pb;
use nya_transport::files::FileLink;
use tokio::sync::watch;

pub fn collect_ready_pdfs(spool_dirs: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for dir in spool_dirs {
        let Ok(rd) = std::fs::read_dir(dir) else { continue };
        for entry in rd.flatten() {
            let p = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') || !name.to_ascii_lowercase().ends_with(".pdf") {
                continue;
            }
            if let Ok(meta) = entry.metadata() {
                if meta.is_file() && meta.len() > 0 {
                    out.push(p);
                }
            }
        }
    }
    out.sort();
    out.dedup();
    out
}

pub async fn send_spooled_pdf(file_link: &Arc<FileLink>, pdf_path: &Path) -> anyhow::Result<()> {
    let meta = tokio::fs::metadata(pdf_path).await?;
    let raw_name = pdf_path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "print.pdf".into());
    // Strip leading `<job_id>-` prefix if present so client sees a clean document title.
    let clean_name = match raw_name.split_once('-') {
        Some((prefix, rest)) if !rest.is_empty() && prefix.chars().all(|c| c.is_ascii_digit()) => {
            rest.to_owned()
        }
        _ => raw_name,
    };
    let hdr = pb::FileHeader {
        transfer_id: rand::random::<u64>(),
        name: clean_name,
        size: meta.len(),
        purpose: pb::FilePurpose::Print as i32,
        index: 0,
        count: 1,
        path: String::new(),
    };
    file_link.send_file(hdr, pdf_path, None, |_| {}).await?;
    let _ = tokio::fs::remove_file(pdf_path).await;
    Ok(())
}

pub fn spawn_spool_watcher<F>(
    data_dir: PathBuf,
    mut shutdown_rx: watch::Receiver<bool>,
    get_operator_link: F,
) where
    F: Fn() -> Option<Arc<FileLink>> + Send + Sync + 'static,
{
    let mut dirs = vec![data_dir.join("print-spool")];
    let sys_spool = PathBuf::from("/Library/Application Support/NyaRemoteControl/print-spool");
    if !dirs.contains(&sys_spool) {
        dirs.push(sys_spool);
    }
    for d in &dirs {
        let _ = std::fs::create_dir_all(d);
    }

    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_millis(850));
        loop {
            tokio::select! {
                _ = shutdown_rx.changed() => break,
                _ = tick.tick() => {
                    let Some(link) = get_operator_link() else { continue };
                    let pdfs = collect_ready_pdfs(&dirs);
                    for pdf in pdfs {
                        if let Err(e) = send_spooled_pdf(&link, &pdf).await {
                            tracing::warn!("failed to send print job {}: {e:#}", pdf.display());
                        } else {
                            tracing::info!("sent remote print PDF {}", pdf.display());
                        }
                    }
                }
            }
        }
    });
}
