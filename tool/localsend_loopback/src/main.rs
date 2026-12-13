use std::{collections::HashMap, env, error::Error};
use bytes::Bytes;
use localsend::{
    crypto::cert::generate_self_signed,
    http::{client::{LsHttpClient, LsHttpClientVersion}, dto::{PrepareUploadRequestDto, RegisterDto}},
    model::{discovery::ProtocolType, transfer::{FileContent, FileDto}},
};
use tokio_util::sync::CancellationToken;

// A one-second, mono 8 kHz PCM test tone; no user file is read.
fn wave() -> Vec<u8> {
    let samples = 8000u32;
    let mut out = Vec::new();
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + samples * 2).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&8000u32.to_le_bytes());
    out.extend_from_slice(&16000u32.to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&(samples * 2).to_le_bytes());
    for i in 0..samples {
        let amplitude: i16 = if i % 20 < 10 { 2000 } else { -2000 };
        out.extend_from_slice(&amplitude.to_le_bytes());
    }
    out
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = env::args().collect();
    if args.len() != 3 { return Err("usage: omnimusic-localsend-loopback PORT CERT_SHA256".into()); }
    let port: u16 = args[1].parse()?;
    let pin = args[2].to_ascii_uppercase();
    if port == 0 || pin.len() != 64 || !pin.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err("invalid loopback port or certificate fingerprint".into());
    }
    let cert = generate_self_signed()?;
    let client = LsHttpClient::new(&cert.private_key_pem, &cert.certificate_pem,
        LsHttpClientVersion::V2, Some(pin), Some(std::time::Duration::from_secs(15)))?;
    let audio = wave();
    let file_id = "generated-tone".to_string();
    let info = RegisterDto { alias: "OmniMusic loopback test".into(), version: "2.0".into(),
        device_model: Some("loopback test".into()), device_type: None,
        token: cert.fingerprint, port: 0, protocol: ProtocolType::Https, has_web_interface: false };
    let file = FileDto { id: file_id.clone(), file_name: "omni-test-tone.wav".into(),
        size: audio.len() as u64, file_type: "audio/wav".into(), sha256: None, preview: None, metadata: None };
    let result = client.prepare_upload(ProtocolType::Https, "127.0.0.1", port, None,
        PrepareUploadRequestDto { info, files: HashMap::from([(file_id.clone(), file)]) },
        None, CancellationToken::new()).await?;
    let response = result.response.ok_or("receiver did not accept the generated test file")?;
    let token = response.files.get(&file_id).ok_or("generated file not accepted")?;
    let (tx, rx) = tokio::sync::mpsc::channel(1);
    tx.send(Bytes::from(audio)).await?;
    drop(tx);
    client.upload(ProtocolType::Https, "127.0.0.1", port, None,
        &response.session_id, &file_id, token, FileContent::Stream(rx), |_| {}, CancellationToken::new()).await?;
    println!("Official LocalSend client sent the generated test tone over loopback.");
    Ok(())
}
