use std::{collections::HashSet, error::Error};
use localsend::{
    crypto::cert::generate_self_signed,
    http::{server::{start_with_port, ServerConfigV2, TlsConfig,
        common::save::FileUploadTarget, v2::{PrepareUploadDecisionV2, ServerEventV2}, web::WebConfig},
        state::ClientInfo},
};
use tokio::sync::{mpsc, oneshot};

// Only run against the isolated core copy whose bind addresses the test rewrites.
#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    assert!(localsend::http::server::OMNI_LOOPBACK_ONLY);
    let cert = generate_self_signed()?;
    let fingerprint = cert.fingerprint.clone();
    let (events, mut received) = mpsc::channel(16);
    let (_stop, stop_rx) = oneshot::channel();
    let server = start_with_port(0, Some(TlsConfig { cert: cert.certificate_pem,
        private_key: cert.private_key_pem }), ClientInfo {
        alias: "LocalSend loopback test".into(), version: "2.2".into(),
        device_model: Some("loopback test".into()), device_type: None, token: fingerprint.clone(),
    }, None, Some(ServerConfigV2 { pin: None, verify_checksums: true, event_tx: events }),
        WebConfig::default(), stop_rx).await?;
    println!("READY {} {}", server.port(), fingerprint);
    while let Some(event) = received.recv().await {
        match event {
            ServerEventV2::PrepareUpload { files, decision_tx, .. } => {
                let accepted: HashSet<String> = files.into_iter().filter_map(|(id, file)|
                    (file.file_name == "omni-test-tone.wav" && file.size == 16044).then_some(id)).collect();
                let _ = decision_tx.send(PrepareUploadDecisionV2::Accept(accepted));
            }
            ServerEventV2::FileUpload { target_tx, .. } => {
                let (tx, mut rx) = mpsc::channel(16);
                let (result_tx, result_rx) = oneshot::channel();
                let _ = target_tx.send(FileUploadTarget::Stream { binary_tx: tx, result_rx });
                tokio::spawn(async move {
                    let mut bytes = Vec::new();
                    while let Some(chunk) = rx.recv().await { bytes.extend_from_slice(&chunk); }
                    let valid = bytes.len() == 16044 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WAVE";
                    let _ = result_tx.send(if valid { Ok(()) } else { Err("invalid generated WAV".into()) });
                    if valid { println!("RECEIVED {}", bytes.len()); }
                });
            }
            _ => {}
        }
    }
    Ok(())
}
